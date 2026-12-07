import Foundation
import PhotoCullCore
import PhotoCullServer

// CoreCullBackend.swift — the Mac host side of HTTP API v1 (docs/REMOTE-CULL.md).
//
// Every answer comes from the app's own mode-gated `PCConfig`, so the embedded
// server serves exactly the library the Mac app shows (DEV builds included) and
// a request can never point it at another folder: `date` and `stem` are only
// ever compared against real, enumerated names.
//
// All of this is blocking file I/O, so every method is deliberately
// nonisolated: the server awaits it from its own tasks, never on the main actor.

public struct CoreCullBackend: CullBackend {
    public let cfg: PCConfig
    public let hostName: String
    private let readsUploads: Bool

    public init(cfg: PCConfig, hostName: String, readsUploads: Bool = false) {
        self.cfg = cfg
        self.hostName = hostName
        self.readsUploads = readsUploads
    }

    public var libraryMode: String { Self.modeName(LibraryMode.current) }

    static func modeName(_ mode: LibraryMode) -> String {
        switch mode {
        case .real: return "real"
        case .dev: return "dev"
        case .fixture: return "fixture"
        }
    }

    // MARK: - CullBackend

    public func listSessions() async throws -> [SessionSummary] {
        var summaries: [SessionSummary] = []
        for row in Library.loadSessions(cfg: cfg) {
            guard readsUploads else {
                summaries.append(Self.summary(row))
                continue
            }
            // A synced session lists the photos the uploading Mac declared
            // (including RAW-only stems and photos whose originals are still
            // on their way, §7).
            let manifest: SyncManifest?
            do {
                manifest = try SyncStore.manifest(cfg: cfg, date: row.date)
            } catch {
                throw CullBackendError.scrubbedFailure("\(error)", cfg: cfg)
            }
            let folder = Library.inboxFolder(cfg: cfg, date: row.date)
            guard let scanned = try? FilePairs.scan(folder: folder,
                                                    jpgExts: cfg.jpgExtSet,
                                                    rawExts: cfg.rawExtSet) else {
                summaries.append(Self.summary(row))
                continue
            }
            if manifest == nil && scanned.orphanRAWs.isEmpty {
                summaries.append(Self.summary(row))
                continue
            }
            let photos = SyncStore.sessionPhotos(cfg: cfg, date: row.date,
                                                 presentPairs: scanned.pairs,
                                                 orphanRAWs: scanned.orphanRAWs,
                                                 manifest: manifest)
            let session = (try? Session.load(folder: folder)) ?? Session.fresh()
            let stems = photos.map(\.stem)
            let counts = session.statusCounts(stems: stems)
            summaries.append(Self.summary(SessionRow(date: row.date, total: photos.count,
                                                     keep: counts.keep, reject: counts.reject,
                                                     undecided: counts.undecided,
                                                     status: session.folderStatus(stems: stems),
                                                     cropped: session.crops.count)))
        }
        return summaries
    }

    public func sessionDetail(date: String) async throws -> SessionDetail {
        let folder = try knownSessionFolder(cfg: cfg, date: date)
        let (items, manifestBytes) = try sessionPhotos(in: folder, date: date)
        let (session, sidecarBytes) = try loadSessionWithBytes(folder, date: date)
        return try detail(date: date, session: session, sidecarBytes: sidecarBytes,
                          items: items, manifestBytes: manifestBytes)
    }

    public func preview(date: String, stem: String) async throws -> PreviewAsset {
        let item = try validatedPhoto(date: date, stem: stem)
        guard let source = item.previewSourceURL else {
            throw CullBackendError.notFound("no preview source for \(stem) in session \(date)")
        }
        do {
            // RAW-only stems too: image-core renders the JPEG the RAW embeds
            // (a container it cannot open stays `generationUnavailable` → 404).
            let preview = try PreviewStore.previewData(cfg: cfg, date: date, stem: item.stem,
                                                       source: source, declared: item.declaredPreviewSource)
            return PreviewAsset(data: preview.data, etag: preview.etag)
        } catch let error as PreviewError {
            switch error {
            case .invalidComponent: throw CullBackendError.notFound(error.description)
            case .sourceUnreadable, .decodeFailed, .unsafePath:
                throw CullBackendError.scrubbedFailure(error.description, cfg: cfg)
            // No preview can be made here yet (the JPG has not arrived, or the
            // RAW embeds no usable JPEG): the listing already says `-pending`.
            case .generationUnavailable: throw CullBackendError.notFound(error.description)
            }
        } catch {
            throw CullBackendError.scrubbedFailure("preview failed: \(error.localizedDescription)", cfg: cfg)
        }
    }

    public func applyChanges(date: String,
                             changes: [PhotoCullServer.SessionChange]) async throws -> SessionDetail {
        do {
            try SyncStore.refuseFinalized(cfg: cfg, date: date)
        } catch SyncError.finalized(let message) {
            throw CullBackendError.finalized(message)
        } catch {
            // Non-finalized or non-ISO embedded folder name; fall through to folder lookup.
        }
        let folder = try knownSessionFolder(cfg: cfg, date: date)
        let (items, manifestBytes) = try sessionPhotos(in: folder, date: date)
        let known = Set(items.map(\.stem))

        // Validate the whole batch before writing anything: a queue that names
        // an unknown photo is a client bug, not a partial apply.
        var incoming: [PhotoCullCore.SessionChange] = []
        incoming.reserveCapacity(changes.count)
        for change in changes {
            let stem = change.stem.uppercased()
            guard known.contains(stem) else {
                throw CullBackendError.notFound("unknown photo \(change.stem) in session \(date)")
            }
            switch change.value {
            case .decision(let value):
                incoming.append(.init(stem: stem, field: .decision,
                                      value: .decision(Self.decision(value)), at: change.at))
            case .rotation(let turns):
                incoming.append(.init(stem: stem, field: .rotation,
                                      value: .rotation(turns), at: change.at))
            case .crop(let rect):
                incoming.append(.init(stem: stem, field: .crop,
                                      value: .crop(rect.map {
                                          PhotoCullCore.CropRect(x: $0.x, y: $0.y, w: $0.w, h: $0.h)
                                      }),
                                      at: change.at))
            case .tilt(let degrees):
                incoming.append(.init(stem: stem, field: .tilt,
                                      value: .tilt(degrees), at: change.at))
            }
        }

        // Nothing to do: do not rewrite the sidecar (and churn `rev`) for a no-op.
        if incoming.isEmpty {
            let (session, sidecarBytes) = try loadSessionWithBytes(folder, date: date)
            return try detail(date: date, session: session, sidecarBytes: sidecarBytes,
                              items: items, manifestBytes: manifestBytes)
        }

        let applied: (session: Session, bytes: Data, changed: Bool)
        do {
            applied = try SessionStore.applyWithBytes(incoming, folder: folder)
        } catch is SessionLockedError {
            throw CullBackendError.locked("session \(date) is locked by another writer; retry")
        } catch let error as Session.SidecarError {
            throw CullBackendError.scrubbedFailure(error.localizedDescription, cfg: cfg)
        } catch {
            throw CullBackendError.scrubbedFailure("could not save session \(date): \(error.localizedDescription)", cfg: cfg)
        }

        // Lets the Mac's sidebar catch up on a session it does not have open;
        // the open session is merged by its own ~1 s sidecar poll. A batch that
        // lost every field to an equal or larger stamp wrote nothing to merge.
        if applied.changed {
            NotificationCenter.default.post(name: RemoteSessionNotice.applied, object: nil,
                                            userInfo: [RemoteSessionNotice.dateKey: date])
        }
        return try detail(date: date, session: applied.session, sidecarBytes: applied.bytes,
                          items: items, manifestBytes: manifestBytes)
    }

    // MARK: - Validation

    /// The photos on disk, plus — on a host receiving uploads — orphan RAWs
    /// and the photos declared in the manifest.
    private func sessionPhotos(in folder: URL, date: String) throws
        -> (items: [SyncSessionPhoto], manifestBytes: Data?) {
        let scanned: (pairs: [FilePair], orphanRAWs: [URL])
        do {
            scanned = try FilePairs.scan(folder: folder, jpgExts: cfg.jpgExtSet, rawExts: cfg.rawExtSet)
        } catch {
            throw CullBackendError.scrubbedFailure("cannot read session \(date): \(error.localizedDescription)", cfg: cfg)
        }
        guard readsUploads else {
            return (scanned.pairs.map { SyncSessionPhoto(stem: $0.stem, jpg: $0.jpg, raw: $0.raw) }, nil)
        }
        let stored: (manifest: SyncManifest, bytes: Data)?
        do {
            stored = try SyncStore.manifestWithBytes(cfg: cfg, date: date)
        } catch {
            throw CullBackendError.scrubbedFailure("\(error)", cfg: cfg)
        }
        let items = SyncStore.sessionPhotos(cfg: cfg, date: date,
                                            presentPairs: scanned.pairs,
                                            orphanRAWs: scanned.orphanRAWs,
                                            manifest: stored?.manifest)
        return (items, stored?.bytes)
    }

    /// `stem` must be one of the session's actual (uppercased) stems.
    private func validatedPhoto(date: String, stem: String) throws -> SyncSessionPhoto {
        let folder = try knownSessionFolder(cfg: cfg, date: date)
        let (all, _) = try sessionPhotos(in: folder, date: date)
        let wanted = stem.uppercased()
        guard let item = all.first(where: { $0.stem == wanted }) else {
            throw CullBackendError.notFound("unknown photo \(stem) in session \(date)")
        }
        return item
    }

    private func loadSessionWithBytes(_ folder: URL, date: String) throws -> (session: Session, bytes: Data?) {
        do {
            // Strict: a corrupt or unsafe sidecar is reported rather than
            // shown (and later written back) as an empty session.
            return try Session.loadWithBytes(folder: folder, strict: true)
        } catch let error as Session.SidecarError {
            throw CullBackendError.scrubbedFailure(error.localizedDescription, cfg: cfg)
        } catch {
            throw CullBackendError.scrubbedFailure("cannot read session \(date): \(error.localizedDescription)", cfg: cfg)
        }
    }

    // MARK: - Wire mapping

    private func detail(date: String, session: Session, sidecarBytes: Data?,
                        items: [SyncSessionPhoto], manifestBytes: Data?) throws -> SessionDetail {
        let photos = try items.map { item -> SessionPhoto in
            let crop = session.crop(for: item.stem).map {
                PhotoCullServer.CropRect(x: $0.x, y: $0.y, w: $0.w, h: $0.h)
            }
            let etag = try previewETag(date: date, item: item)
            return SessionPhoto(stem: item.stem,
                                hasRaw: item.hasRAW,
                                decision: Self.decision(session.get(item.stem)),
                                rotation: session.quarterTurns(for: item.stem),
                                tilt: session.tilt(for: item.stem),
                                crop: crop,
                                preview: previewPath(date: date, stem: item.stem, etag: etag),
                                // The four fields a client may write (§3):
                                // the uploading Mac compares these with its
                                // own sidecar's stamps instead of guessing
                                // which side changed a field last (§7).
                                stamps: PhotoCullServer.SessionStamps(
                                    decision: session.stamp(item.stem, .decision),
                                    rotation: session.stamp(item.stem, .rotation),
                                    crop: session.stamp(item.stem, .crop),
                                    tilt: session.stamp(item.stem, .tilt)))
        }
        let rev = Self.revision(sidecarBytes: sidecarBytes,
                                manifestBytes: manifestBytes, photos: photos)
        return SessionDetail(date: date, rev: rev, lastIndex: session.lastIndex, photos: photos)
    }

    /// `/api/sessions/<date>/photos/<stem>/preview?v=<etag>`, each path
    /// component percent-escaped (stems may carry spaces or punctuation).
    private func previewPath(date: String, stem: String, etag: String) -> String {
        "/api/sessions/\(Self.pathComponent(date))/photos/\(Self.pathComponent(stem))/preview?v=\(etag)"
    }

    /// Source- and content-derived, matching what the preview route serves once
    /// available, and carrying `-pending` while no preview can be served yet so
    /// the PWA's poll re-fetches once a preview arrives or is replaced.
    private func previewETag(date: String, item: SyncSessionPhoto) throws -> String {
        guard let source = item.previewSourceURL else {
            return "v\(PreviewStore.versionTag)-pending"
        }
        do {
            return try PreviewStore.previewStatus(cfg: cfg, date: date, stem: item.stem,
                                                  source: source, declared: item.declaredPreviewSource).etag
        } catch let error as PreviewError {
            switch error {
            case .unsafePath:
                throw CullBackendError.scrubbedFailure(error.description, cfg: cfg)
            case .invalidComponent, .sourceUnreadable, .decodeFailed, .generationUnavailable:
                return "v\(PreviewStore.versionTag)-pending"
            }
        }
    }

    private static func pathComponent(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func decision(_ value: Decision) -> DecisionValue {
        switch value {
        case .keep: return .keep
        case .reject: return .reject
        case .undecided: return .undecided
        }
    }

    private static func decision(_ value: DecisionValue) -> Decision {
        switch value {
        case .keep: return .keep
        case .reject: return .reject
        case .undecided: return .undecided
        }
    }

    private static func summary(_ row: SessionRow) -> SessionSummary {
        let status: SessionStatus
        switch row.status {
        case .empty: status = .empty
        case .unstarted: status = .unstarted
        case .inProgress: status = .inProgress
        case .complete: status = .complete
        }
        return SessionSummary(date: row.date, total: row.total, keep: row.keep,
                              reject: row.reject, undecided: row.undecided, status: status)
    }

    /// Opaque `rev`: hashes the exact sidecar bytes decoded for this response,
    /// any stored manifest, and every photo's preview URL (including
    /// availability and content hash), so open PWA clients never see mismatched
    /// decisions + `rev` and pick up arriving or replaced previews on both
    /// embedded and home-server hosts.
    private static func revision(sidecarBytes: Data?,
                                 manifestBytes: Data?, photos: [SessionPhoto]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325   // FNV-1a
        if let sidecarBytes { mix(&hash, bytes: sidecarBytes) }
        mixByte(&hash, 0x00)
        if let manifestBytes { mix(&hash, bytes: manifestBytes) }
        mixByte(&hash, 0x00)
        for photo in photos {
            mix(&hash, utf8: photo.stem)
            mixByte(&hash, 0x1F)
            mixByte(&hash, photo.hasRaw ? 1 : 0)
            mixByte(&hash, 0x1F)
            mix(&hash, utf8: photo.preview)
            mixByte(&hash, 0x1E)
        }
        return String(hash, radix: 16)
    }

    private static func mix(_ hash: inout UInt64, bytes: Data) {
        for byte in bytes {
            mixByte(&hash, byte)
        }
    }

    private static func mix(_ hash: inout UInt64, utf8: String) {
        for byte in utf8.utf8 {
            mixByte(&hash, byte)
        }
    }

    @inline(__always)
    private static func mixByte(_ hash: inout UInt64, _ byte: UInt8) {
        hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
    }
}

/// The inbox's own child folder named `date`, or 404. This is the same set
/// `GET /api/sessions` lists (it skips only folders it cannot read), and the URL
/// comes from the directory entry, never from the request string. Shared with
/// `CoreFinalizer` so every route agrees on what a session is.
func knownSessionFolder(cfg: PCConfig, date: String) throws -> URL {
    guard date.utf8.first != UInt8(ascii: ".") else {
        throw CullBackendError.notFound("unknown session \(date)")
    }
    let inbox = URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.inbox))
    let children = (try? FileManager.default.contentsOfDirectory(
        at: inbox, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
    for child in children where child.lastPathComponent == date {
        let isDirectory = (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        if isDirectory { return child }
    }
    throw CullBackendError.notFound("unknown session \(date)")
}
