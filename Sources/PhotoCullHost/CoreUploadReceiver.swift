import Foundation
import PhotoCullCore
import PhotoCullServer

// CoreUploadReceiver.swift — the v2 upload side of a host that accepts a
// client's library (docs/ARCHITECTURE.md §3.2). Only `photocull-serve` installs
// it; the Mac app's embedded API has no upload routes.
//
// It is a thin wire adapter over `LibraryUploads` (PhotoCullCore), which owns the
// whole protocol: declaration immutability, staging progress, the per-file lock,
// the verified move into `inbox/<session-folder>/`, and the store transaction
// that records a file complete. Nothing here re-implements or relaxes any of
// that; it converts between the wire DTOs and the core types, resolves the
// configured inbox/root, and maps failures onto the contract's status codes.
//
// Blocking file and database I/O throughout, like the other host backends: the
// server awaits it from its own tasks.

public struct CoreUploadReceiver: UploadReceiver {
    public let cfg: PCConfig
    /// Live-sync notifications (§3.1); nil in a host without one.
    private let events: CullEventBus?

    public init(cfg: PCConfig, events: CullEventBus? = nil) {
        self.cfg = cfg
        self.events = events
    }

    public var maxFileBytes: Int64 { WireValidation.maxFileBytes }
    public var maxPreviewBytes: Int { WireValidation.maxPreviewBytes }
    public var maxManifestBytes: Int { WireValidation.maxManifestBytes }

    /// `<parent of inbox>`: the library root that holds `.photocull/state.db`,
    /// `.photocull/staging/` and `inbox/<session-folder>`.
    private var rootURL: URL {
        URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.inbox)).deletingLastPathComponent()
    }

    private var inboxURL: URL {
        URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.inbox))
    }

    // MARK: - UploadReceiver

    public func declare(_ manifest: UploadManifestBody) async throws -> UploadSessionResponse {
        let store = try openStore()
        defer { store.close() }
        return try mapped {
            let status = try LibraryUploads.declare(Self.core(manifest), in: store, config: cfg)
            return try wire(status, store: store)
        }
    }

    public func uploadStatus(sessionID: String) async throws -> UploadSessionResponse {
        let store = try openStore()
        defer { store.close() }
        let status = try mapped { try LibraryUploads.status(sessionID: sessionID, in: store) }
        // A finalized session's rows are history: its folder and photos are
        // gone, so a client still resuming it must be told the upload is over
        // rather than sent offsets it can never write (docs/ARCHITECTURE.md §3.2).
        guard status.session.status != .finalized else {
            throw CullBackendError.gone("session \(status.session.id) is finalized")
        }
        return try wire(status, store: store)
    }

    public func storePreview(sessionID: String, stem: String, jpeg: Data) async throws {
        let store = try openStore()
        defer { store.close() }
        try mapped {
            // Previews are part of an in-flight upload: a `finalizing` or
            // `recovering` session refuses them (409) and a `finalized` one is
            // gone (410), like every other write.
            let record = try store.requireWritable(sessionID: sessionID)
            let wanted = stem.uppercased()
            guard let photo = try store.photos(sessionID: sessionID)
                .first(where: { $0.stem == wanted }) else {
                throw UploadError.unknownFile(stem)
            }
            // The preview is stamped against the manifest's source file (JPG
            // when declared, otherwise RAW), so it stays valid once the original
            // lands with the declared mtime. `PreviewStore` keys the cache by the
            // session's folder name, which is what the preview route reads.
            guard let source = UploadPreview.source(record: record, photo: photo, inbox: inboxURL) else {
                throw UploadError.unknownFile(stem)
            }
            guard WireValidation.isValidPreviewJPEG(jpeg, maxPixel: PreviewStore.maxPixel) else {
                throw CullBackendError.badRequest(
                    "preview must be a valid JPEG with dimensions 1…\(PreviewStore.maxPixel) px")
            }
            try PreviewStore.store(cfg: cfg, date: record.folderName, stem: photo.stem,
                                   jpeg: jpeg, source: source.stamp)
        }
    }

    public func beginUpload(sessionID: String, name: String,
                            offset: Int64) async throws -> any UploadSink {
        let store = try openStore()
        do {
            let writer = try mapped {
                try LibraryUploads.beginWrite(sessionID: sessionID, name: name,
                                              offset: offset, in: store)
            }
            return Sink(writer: writer, sessionID: sessionID, cfg: cfg, rootURL: rootURL,
                        events: events)
        } catch {
            // The writer is what keeps the store alive for the rest of the
            // request; with no writer there is nothing to hold it.
            store.close()
            throw error
        }
    }

    // MARK: - Store

    private func openStore() throws -> LibraryStore {
        do {
            return try LibraryStore(root: rootURL)
        } catch {
            throw CullBackendError.scrubbedFailure(
                "cannot open the library store: \(error.localizedDescription)", cfg: cfg)
        }
    }

    private func mapped<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch {
            throw UploadMapping.error(error, cfg: cfg)
        }
    }

    // MARK: - Wire mapping

    /// The core status plus the stems whose preview the host would serve right
    /// now: the preview is current for the source file on disk, or — while that
    /// file is still being uploaded — for the declaration a preview uploaded
    /// ahead of it was stamped with.
    private func wire(_ status: UploadSessionStatus,
                      store: LibraryStore) throws -> UploadSessionResponse {
        let rows = try store.photos(sessionID: status.session.id)
        let byStem = Dictionary(rows.map { ($0.stem, $0) }, uniquingKeysWith: { first, _ in first })
        var previews: [String] = []
        for photo in status.photos {
            guard let row = byStem[photo.stem],
                  let source = UploadPreview.source(record: status.session, photo: row,
                                                    inbox: inboxURL) else { continue }
            // A cache that cannot be inspected simply has no preview to report;
            // the preview route answers the same way it always does.
            if (try? PreviewStore.isCurrent(cfg: cfg, date: status.session.folderName,
                                            stem: photo.stem, source: source.url,
                                            declared: source.declaration)) == true {
                previews.append(photo.stem)
            }
        }
        return UploadSessionResponse(
            id: status.session.id,
            date: status.session.date,
            status: status.session.status.rawValue,
            rev: status.session.rev,
            photos: status.photos.map { photo in
                UploadPhotoStatusResponse(
                    stem: photo.stem,
                    jpg: photo.jpg.map(Self.fileStatus),
                    raw: photo.raw.map(Self.fileStatus))
            },
            previews: previews.sorted())
    }

    static func fileStatus(_ file: UploadFileStatus) -> UploadFileStatusResponse {
        UploadFileStatusResponse(slot: file.slot.rawValue, name: file.name, size: file.size,
                                 state: file.state.rawValue, received: file.received)
    }

    private static func core(_ file: UploadFileBody) -> UploadFile {
        UploadFile(name: file.name, size: file.size, sha256: file.sha256, mtimeNS: file.mtimeNS)
    }

    private static func core(_ manifest: UploadManifestBody) -> UploadManifest {
        UploadManifest(id: manifest.id, date: manifest.date,
                       photos: manifest.photos.map { photo in
                           UploadPhoto(stem: photo.stem,
                                       jpg: photo.jpg.map(core),
                                       raw: photo.raw.map(core))
                       })
    }

    // MARK: - Sink

    /// One request appending to one declared file. `UploadWriter` owns the
    /// per-file lock, the staged bytes and the verified move, and holds the
    /// store open for as long as this sink lives.
    private final class Sink: UploadSink {
        private let writer: UploadWriter
        private let sessionID: String
        private let cfg: PCConfig
        /// `<parent of inbox>`: opened only to count the session's progress.
        private let rootURL: URL
        private let events: CullEventBus?

        init(writer: UploadWriter, sessionID: String, cfg: PCConfig, rootURL: URL,
             events: CullEventBus?) {
            self.writer = writer
            self.sessionID = sessionID
            self.cfg = cfg
            self.rootURL = rootURL
            self.events = events
        }

        func write(_ bytes: UnsafeRawBufferPointer) throws {
            try mapped { try writer.write(bytes) }
        }

        func finish() throws -> UploadFileStatusResponse {
            let status = try mapped { try writer.finish() }
            publishProgress()
            return CoreUploadReceiver.fileStatus(status)
        }

        /// §3.1: `upload_progress` with how many of the session's declared files
        /// are verified. Best effort — a progress notification that cannot be
        /// counted costs a notification, never the file that just landed.
        private func publishProgress() {
            guard let events, let store = try? LibraryStore(root: rootURL) else { return }
            defer { store.close() }
            guard let progress = try? LibraryUploads.status(sessionID: sessionID, in: store) else { return }
            var verified = 0, required = 0
            for photo in progress.photos {
                for file in [photo.jpg, photo.raw].compactMap({ $0 }) {
                    required += 1
                    if file.state == .complete { verified += 1 }
                }
            }
            events.publish(.uploadProgress(id: sessionID, verified: verified, required: required))
        }

        private func mapped<T>(_ body: () throws -> T) throws -> T {
            do {
                return try body()
            } catch {
                throw UploadMapping.error(error, cfg: cfg)
            }
        }
    }
}

/// Where one stem's preview comes from (docs/ARCHITECTURE.md §3.2).
struct UploadPreview {
    /// The URL the source file has, or will have once the upload lands. Only its
    /// `(size, mtime)` is used as the preview's cache key.
    var url: URL
    /// The stamp a preview for it is stored with: the declaration while the file
    /// is still arriving, and the landed file's `(size, mtime)` afterwards, which
    /// `finish()` applied from that same declaration.
    var stamp: UploadFile
    /// True once the slot is `complete`. The file's own stamp is then the truth,
    /// so no declaration needs to stand in for it.
    var landed: Bool

    /// The declaration `PreviewStore` should fall back to while `url` is absent:
    /// exactly the stamp a preview uploaded ahead of the original carries.
    var declaration: UploadFile? { landed ? nil : stamp }

    /// The first source of a stem: its complete JPG, else its complete RAW (the
    /// embedded JPEG image-core renders), and only then the declaration of a
    /// file that has not landed — the same choice `PreviewStore`'s callers make
    /// everywhere else (`jpg ?? raw`).
    ///
    /// A declared slot is a stamp, not a source: with no bytes on disk it can
    /// only serve the preview uploaded ahead of that original, which is exactly
    /// what `PreviewStore` matches it against. It must never shadow a slot that
    /// *has* landed, or a stem whose RAW arrived first answers 404 for a preview
    /// the RAW could render.
    static func source(record: SessionRecord, photo: PhotoRecord, inbox: URL) -> UploadPreview? {
        let folder = InboxReconcile.inboxFolder(inbox: inbox, folderName: record.folderName)
        let slots: [(name: String?, state: PhotoFileState, size: Int64?, mtime: Int64?, sha: String?)] = [
            (photo.jpgName, photo.jpgState, photo.jpgSize, photo.jpgMTimeNS, photo.jpgSHA256),
            (photo.rawName, photo.rawState, photo.rawSize, photo.rawMTimeNS, photo.rawSHA256),
        ]
        for (name, state, size, mtime, sha) in slots where state == .complete {
            guard let name else { continue }
            let url = folder.appendingPathComponent(name)
            // A complete slot's recorded stamp is what the landed file carries;
            // a file found by a scan has both values from disk.
            if let size, let mtime {
                return UploadPreview(url: url,
                                     stamp: UploadFile(name: name, size: size,
                                                       sha256: sha ?? "", mtimeNS: mtime),
                                     landed: true)
            }
            if let stamp = try? SyncHash.stamp(fileAt: url.path) {
                return UploadPreview(url: url,
                                     stamp: UploadFile(name: name, size: stamp.size,
                                                       sha256: sha ?? "", mtimeNS: stamp.mtimeNs),
                                     landed: true)
            }
            return nil
        }
        for (name, _, size, mtime, sha) in slots {
            guard let name else { continue }
            // A declared slot always carries all three; a slot without them has
            // no source to stamp a preview against yet.
            guard let size, let mtime, let sha else { return nil }
            return UploadPreview(url: folder.appendingPathComponent(name),
                                 stamp: UploadFile(name: name, size: size, sha256: sha,
                                                   mtimeNS: mtime),
                                 landed: false)
        }
        return nil
    }
}

// MARK: - Error mapping

enum UploadMapping {
    /// The upload core's and the store's refusals mapped onto the contract's
    /// status codes: `invalidDeclaration` → 400, `conflict`/`offsetMismatch`/
    /// session-not-writable → 409, `unknownSession`/`unknownFile` → 404,
    /// `exceedsDeclaredSize` → 413, `hashMismatch` → 422 and `storage` → 500
    /// with the host's folder layout scrubbed out.
    static func error(_ error: any Error, cfg: PCConfig) -> any Error {
        if let error = error as? UploadError { return mapped(error, cfg: cfg) }
        if let error = error as? LibraryStoreError { return mapped(error, cfg: cfg) }
        // Errors raised beside the upload core (a rejected preview body, say)
        // already carry the contract's own status.
        if error is CullBackendError || error is UploadReceiverError { return error }
        // Anything else (a POSIX step outside the upload core's own wrapping)
        // is a host failure: 500, and never the raw description.
        return CullBackendError.scrubbedFailure("upload failed: \(error)", cfg: cfg)
    }

    private static func mapped(_ error: UploadError, cfg: PCConfig) -> any Error {
        switch error {
        case let .invalidDeclaration(message):
            return CullBackendError.badRequest(message)
        case let .conflict(message):
            return CullBackendError.conflict(message)
        case let .unknownFile(name):
            return CullBackendError.notFound("unknown file \(name)")
        case let .offsetMismatch(name, expected, held):
            return CullBackendError.locked(
                "\(name): offset \(expected) does not match the \(held) staged bytes; resume at \(held)")
        case let .exceedsDeclaredSize(name, declared, attempted):
            return UploadReceiverError.tooLarge(
                "\(name): \(attempted) bytes would exceed the declared \(declared)")
        case let .hashMismatch(name, expected, actual):
            return UploadReceiverError.hashMismatch(
                "\(name): SHA-256 \(actual) does not match the declared \(expected)")
        case let .storage(message):
            return CullBackendError.scrubbedFailure(message, cfg: cfg)
        }
    }

    /// Only an `open` session takes writes; the state machine's refusals carry
    /// their own codes.
    private static func mapped(_ error: LibraryStoreError, cfg: PCConfig) -> any Error {
        switch error {
        case let .sessionNotFound(id):
            return CullBackendError.notFound("unknown session \(id)")
        case let .sessionNotWritable(id, status):
            return CullBackendError.locked(
                "session \(id) is \(status.rawValue); uploads are refused until it settles")
        case let .sessionFinalized(id):
            return CullBackendError.gone("session \(id) is finalized")
        case let .invalidValue(message):
            return CullBackendError.badRequest(message)
        case let .invalidTransition(id, from, to):
            return CullBackendError.conflict(
                "session \(id) cannot go from \(from.rawValue) to \(to.rawValue)")
        case let .revisionChanged(id, _, _):
            return CullBackendError.conflict("session \(id) changed since it was reviewed; review it again")
        case let .schemaTooNew(found, supported):
            return CullBackendError.scrubbedFailure(
                "library database schema \(found) is newer than this build (\(supported))", cfg: cfg)
        }
    }
}
