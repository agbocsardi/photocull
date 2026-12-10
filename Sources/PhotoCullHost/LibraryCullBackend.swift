import Foundation
import PhotoCullCore
import PhotoCullServer

// LibraryCullBackend.swift — the unified host side of HTTP API v2
// (docs/ARCHITECTURE.md §3.1).
//
// Every answer comes from the `LibraryStore` at the library root, addressed by
// the opaque session `id`: the `id` and `stem` a request carries are only ever
// compared against the store's own rows, so no request string ever becomes a
// path component of the library.
//
// The list and the detail make sure the inbox and the store agree first: every
// inbox folder gets its session (a one-time `.photocull.json` import the first
// time) and is reconciled against `photos`. A pass writes nothing when disk and
// database already agree, so this is cheap on every request.
//
// A `LibraryStore` is not Sendable — one connection, one thread at a time — so
// each request opens its own. WAL plus `busy_timeout` make that safe between
// requests and against any other writer (the Mac app in Local mode); opening one
// is a `user_version` read.
//
// All of this is blocking file and database I/O, so every method is deliberately
// nonisolated: the server awaits it from its own tasks, never on the main actor.

public struct LibraryCullBackend: CullBackend {
    /// Sessions a crash left `finalizing` are hidden from every list and refuse
    /// every write, so nothing would ever resolve them. Called once where the
    /// host is created (docs/ARCHITECTURE.md §2.4 step 3): a finalize that may
    /// have moved files keeps its recovery record or claims folder, so it is held
    /// `recovering` until the owner repairs it (read-only, resumable from the
    /// finalize route once it is), and one that moved nothing is `open` again.
    ///
    /// Nothing here decides anything about the files: whether every photo of a
    /// session happens to be archived is not a fact the store keeps, so it is
    /// never inferred from a folder on disk. A finalize that moved every file but
    /// could not record it left its recovery record behind, which is a repair.
    ///
    /// Idempotent: a settled row is never `finalizing` again, and the same folder
    /// keeps answering the same way until it is repaired. A store that cannot be
    /// opened or a row that cannot be updated is logged and skipped — startup is
    /// not the place to fail hard for one session.
    @discardableResult
    public static func recoverInterruptedFinalizes(
        cfg: PCConfig,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) -> (recovering: [String], reopened: [String]) {
        let root = URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.inbox)).deletingLastPathComponent()
        // No store means no sessions: opening one here would create
        // `.photocull/state.db` for a library nothing has opened yet.
        guard FileManager.default.fileExists(atPath: LibraryStore.databasePath(root: root).path) else {
            return ([], [])
        }
        let store: LibraryStore
        do {
            store = try LibraryStore(root: root)
        } catch {
            log("could not open the library store to settle interrupted finalizes: "
                + "\(error.localizedDescription)")
            return ([], [])
        }
        defer { store.close() }

        let pending: [SessionRecord]
        do {
            pending = try store.sessions().filter { $0.status == .finalizing }
        } catch {
            log("could not read sessions to settle interrupted finalizes: \(error.localizedDescription)")
            return ([], [])
        }

        var recovering: [String] = []
        var reopened: [String] = []
        for record in pending {
            // A live finalize (in this process or another) takes the session
            // folder's lock before it claims the row and holds it until the row
            // is settled, so a held lock means the session is in flight: leave
            // it alone. Otherwise keep the lock while the row is re-read, the
            // folder inspected and the row settled, so no finalize can claim or
            // move anything in between. A folder that is gone cannot be locked;
            // no finalize can own it either, because one locks it before it
            // claims and removes it only after its commit.
            let lock: FinalizeSessionLock?
            do {
                lock = try FinalizeSessionLock(cfg: cfg, date: record.folderName)
            } catch let error as FinalizeSafetyError where error.lockContention {
                log("session \(record.id) (\(record.folderName)): a finalize is running; left as is")
                continue
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain
                && error.code == Int(ENOENT) {
                lock = nil
            } catch {
                log("session \(record.id) (\(record.folderName)): cannot lock its folder to settle an "
                    + "interrupted finalize: \(error.localizedDescription)")
                continue
            }
            defer { lock?.release() }
            // The list above was read before the lock: a finalize may have
            // settled the row since.
            guard (try? store.session(id: record.id))?.status == .finalizing else { continue }
            let interrupted = ServerFinalize.interrupted(cfg: cfg, date: record.folderName)
            do {
                if interrupted {
                    try store.markRecovering(sessionID: record.id)
                    recovering.append(record.id)
                    log("session \(record.id) (\(record.folderName)): a finalize was interrupted; "
                        + "held recovering until its \(ServerFinalize.recoveryRecordName)/claims "
                        + "folder is repaired")
                } else {
                    try store.abandonFinalize(sessionID: record.id)
                    reopened.append(record.id)
                    log("session \(record.id) (\(record.folderName)): an interrupted finalize moved "
                        + "nothing; reopened")
                }
            } catch {
                log("session \(record.id) (\(record.folderName)): could not settle an interrupted "
                    + "finalize: \(error.localizedDescription)")
            }
        }
        return (recovering, reopened)
    }

    public let hostName: String
    public let cfg: PCConfig
    /// `<parent of inbox>`: the library root that holds `.photocull/state.db`.
    public let rootURL: URL
    /// The configured inbox itself (`PCConfig.paths.inbox`): what is scanned, and
    /// where sessions' folders live. It is not assumed to be named `inbox` — the
    /// owner sets that path, so the host reads the folders PhotoCull itself reads.
    public let inboxURL: URL
    /// Live-sync notifications (§3.1); nil in a host without one.
    private let events: CullEventBus?

    /// - Parameters:
    ///   - hostName: shown by `GET /api/health`.
    ///   - cfg: the mode-gated configuration whose `inbox` names the library.
    ///   - events: the host's bus, notified after a write commits so a connected
    ///     client sees the new `rev` instead of polling for it.
    public init(cfg: PCConfig, hostName: String, events: CullEventBus? = nil) {
        self.cfg = cfg
        self.hostName = hostName
        self.events = events
        let inbox = URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.inbox))
        self.inboxURL = inbox
        self.rootURL = inbox.deletingLastPathComponent()
    }

    public var libraryMode: String {
        switch LibraryMode.current {
        case .real: return "real"
        case .dev: return "dev"
        case .fixture: return "fixture"
        }
    }

    // MARK: - CullBackend

    /// Open and recovering sessions, newest first (docs/ARCHITECTURE.md §3.1).
    /// A `finalizing` session is in flight and a `finalized` one is gone, so
    /// neither is listed.
    public func listSessions() async throws -> [SessionSummary] {
        let store = try openStore()
        defer { store.close() }
        try syncInbox(store)
        let counts = try store.cullCounts()
        let progress = try store.uploadProgress()
        return try store.sessions()
            .filter { $0.status == .open || $0.status == .recovering }
            .map { record -> SessionSummary in
                let row = counts[record.id] ?? SessionCullCounts(total: 0, keep: 0, reject: 0)
                let upload = progress[record.id]
                return SessionSummary(id: record.id, date: record.date,
                                      status: record.status.rawValue, rev: record.rev,
                                      total: row.total, keep: row.keep, reject: row.reject,
                                      undecided: row.undecided,
                                      verified: upload?.verified ?? 0,
                                      required: upload?.required ?? 0,
                                      // The sidebar keys by folder name, and `date`
                                      // is not unique (two shoots, one day).
                                      folder: record.folderName)
            }
    }

    public func sessionDetail(id: String) async throws -> SessionDetail {
        let store = try openStore()
        defer { store.close() }
        let record = try requireSession(store, id: id)
        // A finalized session's folder and photos are gone: its leftover rows are
        // history, not a session to cull, so it answers `410` like every other
        // route (§3.1) instead of inviting edits that cannot land.
        guard record.status != .finalized else {
            throw CullBackendError.gone("session \(id) is finalized")
        }
        if record.status == .open {
            // Disk is truth for which photos exist (§2.4). A folder that cannot
            // be scanned (an I/O error, a volume that went away) leaves the last
            // known rows in place: the session is still shown, and the next
            // request retries the scan.
            _ = try? InboxReconcile.reconcile(store: store, sessionID: id, config: cfg,
                                              inbox: inboxURL)
        }
        return try wireDetail(store, id: id)
    }

    public func preview(id: String, stem: String) async throws -> PreviewAsset {
        let store = try openStore()
        defer { store.close() }
        let (record, photo) = try photo(store, id: id, stem: stem)
        guard let source = previewSource(record: record, photo: photo) else {
            throw CullBackendError.notFound("no preview source for \(stem) in session \(id)")
        }
        do {
            // RAW-only stems too: image-core renders the JPEG the RAW embeds (a
            // container it cannot open stays `generationUnavailable` → 404).
            // `declared` is what lets a preview uploaded ahead of its original
            // be served while the original is still arriving (§3.2).
            let data = try PreviewStore.previewData(cfg: cfg, date: record.folderName,
                                                    stem: photo.stem, source: source.url,
                                                    declared: source.declaration)
            // §3.1: the preview is the one place a stem's source bytes are read,
            // so the EXIF summary is derived here, once. A failure is not fatal:
            // the column stays NULL and the next preview retries.
            fillExifIfNeeded(store, photo: photo, source: source)
            return PreviewAsset(data: data.data, etag: data.etag)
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

    /// The full-res JPG, only when the store holds a complete one: a `partial`
    /// or `missing` slot has no verified bytes to serve.
    ///
    /// The ETag is the store's recorded `jpg_sha256` when there is one: that
    /// names immutable bytes, so the answer may be cached `immutable`. With no
    /// recorded hash nothing durable describes the file, so the asset carries no
    /// etag and the server stamps the descriptor it reads, revalidating.
    public func original(id: String, stem: String) async throws -> PreviewAsset {
        let store = try openStore()
        defer { store.close() }
        let (record, photo) = try photo(store, id: id, stem: stem)
        // The name is the store's own (`InboxReconcile` wrote it from a scan, an
        // upload route from a verified name): one path component by
        // construction, read without following links.
        guard let url = originalURL(record: record, photo: photo),
              liveStamp(url) != nil else {
            throw CullBackendError.notFound("no complete JPG for \(stem) in session \(id)")
        }
        if let hash = photo.jpgSHA256, !hash.isEmpty {
            return PreviewAsset(fileURL: url, etag: "sha256-\(hash)")
        }
        return PreviewAsset(liveFile: url)
    }

    public func applyChanges(id: String,
                             changes: [PhotoCullServer.SessionChange]) async throws -> SessionDetail {
        let store = try openStore()
        defer { store.close() }
        var record = try requireSession(store, id: id)
        guard record.status.acceptsWrites else {
            throw Self.backendError(Self.notWritable(record), cfg: cfg)
        }
        let known = Set(try store.photos(sessionID: id).map(\.stem))

        // Validate the whole batch before writing anything: a queue that names
        // an unknown photo is a client bug, not a partial apply.
        var incoming: [PhotoCullCore.SessionChange] = []
        incoming.reserveCapacity(changes.count)
        for change in changes {
            let stem = change.stem.uppercased()
            guard known.contains(stem) else {
                throw CullBackendError.notFound("unknown photo \(change.stem) in session \(id)")
            }
            switch change.value {
            case .decision(let value):
                incoming.append(.init(stem: stem, field: .decision,
                                      value: .decision(Self.storeDecision(value)), at: change.at))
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

        do {
            // One `BEGIN IMMEDIATE` transaction: the per-field merge, the
            // single `rev` bump, and the refusal of a session that stopped being
            // writable between the read above and here.
            record = try store.applyChanges(sessionID: id, changes: incoming)
        } catch let error as LibraryStoreError {
            throw Self.backendError(error, cfg: cfg)
        } catch {
            throw CullBackendError.scrubbedFailure("could not save session \(id): \(error.localizedDescription)",
                                                   cfg: cfg)
        }
        // §3.1: the write is committed, so tell connected clients the session's
        // new revision. A listener compares it with what it holds and refetches
        // only when it is behind.
        events?.publish(.sessionUpdated(id: record.id, rev: record.rev))
        return try wireDetail(store, id: record.id)
    }

    // MARK: - Store

    private func openStore() throws -> LibraryStore {
        do {
            return try LibraryStore(root: rootURL)
        } catch {
            throw CullBackendError.scrubbedFailure("cannot open the library store: \(error.localizedDescription)",
                                                   cfg: cfg)
        }
    }

    private func requireSession(_ store: LibraryStore, id: String) throws -> SessionRecord {
        guard let record = try store.session(id: id) else {
            throw CullBackendError.notFound("unknown session \(id)")
        }
        return record
    }

    private func photo(_ store: LibraryStore, id: String,
                       stem: String) throws -> (SessionRecord, PhotoRecord) {
        guard let detail = try store.detail(sessionID: id) else {
            throw CullBackendError.notFound("unknown session \(id)")
        }
        let wanted = stem.uppercased()
        guard let photo = detail.photos.first(where: { $0.stem == wanted }) else {
            throw CullBackendError.notFound("unknown photo \(stem) in session \(id)")
        }
        return (detail.session, photo)
    }

    // MARK: - Inbox ↔ store

    /// Every inbox folder gets its session (and its one-time
    /// `.photocull.json` import) and is then reconciled against `photos`.
    /// A `finalizing` or `recovering` session is left alone: a finalize owns the
    /// files, and its rows must not be rewritten under it.
    private func syncInbox(_ store: LibraryStore) throws {
        try InboxReconcile.syncInbox(store: store, config: cfg, inbox: inboxURL)
    }

    /// `<configured inbox>/<folderName>`.
    private func inboxFolder(_ folderName: String) -> URL {
        InboxReconcile.inboxFolder(inbox: inboxURL, folderName: folderName)
    }

    // MARK: - Wire mapping

    private func wireDetail(_ store: LibraryStore, id: String) throws -> SessionDetail {
        guard let detail = try store.detail(sessionID: id) else {
            throw CullBackendError.notFound("unknown session \(id)")
        }
        let record = detail.session
        var decisions: [String: DecisionRecord] = [:]
        for row in detail.decisions { decisions[row.stem] = row }

        let photos = try detail.photos.map { photo -> SessionPhoto in
            let decision = decisions[photo.stem]
            let hasJPG = photo.jpgState == .complete && photo.jpgName != nil
            let original = hasJPG ? originalURL(record: record, photo: photo) : nil
            let previewVersion = try previewETag(record: record, photo: photo)
            return SessionPhoto(
                stem: photo.stem,
                hasRaw: photo.rawState == .complete,
                decision: Self.decisionValue(decision?.decision ?? Decision.undecided),
                rotation: decision?.rotation ?? 0,
                tilt: decision?.tilt ?? 0,
                crop: decision?.crop.map {
                    PhotoCullServer.CropRect(x: $0.x, y: $0.y, w: $0.w, h: $0.h)
                },
                preview: mediaPath(id: record.id, stem: photo.stem, kind: "preview",
                                   version: previewVersion),
                original: original.map { url in
                    mediaPath(id: record.id, stem: photo.stem, kind: "original",
                              version: originalVersion(photo: photo, url: url))
                },
                // The four fields a client may write (§3), so a peer compares
                // stamps instead of guessing which side changed a field last.
                stamps: PhotoCullServer.SessionStamps(
                    decision: decision?.decisionAt ?? 0,
                    rotation: decision?.rotationAt ?? 0,
                    crop: decision?.cropAt ?? 0,
                    tilt: decision?.tiltAt ?? 0),
                // §3.1: per-file upload state, absent for a slot the stem does
                // not declare, and the cached EXIF summary once derived.
                jpgState: photo.jpgName == nil ? nil : photo.jpgState.rawValue,
                rawState: photo.rawName == nil ? nil : photo.rawState.rawValue,
                exif: PhotoExifSummary.decode(photo.exifJSON),
                jpgName: photo.jpgName, rawName: photo.rawName)
        }
        // `last_index` was the legacy sidecar's cursor; `state.db` has no
        // equivalent, so a client opens on the first photo.
        return SessionDetail(id: record.id, date: record.date, status: record.status.rawValue,
                             rev: record.rev, lastIndex: 0, photos: photos,
                             folder: record.folderName)
    }

    /// `/api/sessions/<id>/photos/<stem>/<kind>?v=<etag>`, each path component
    /// percent-escaped (stems may carry spaces or punctuation).
    private func mediaPath(id: String, stem: String, kind: String, version: String) -> String {
        "/api/sessions/\(Self.pathComponent(id))/photos/\(Self.pathComponent(stem))/\(kind)?v=\(version)"
    }

    /// Where a preview for this stem comes from: the complete JPG, or the RAW's
    /// embedded JPEG when the stem has no JPG — and, for a stem an upload has
    /// declared but not finished sending, the declaration that stamps a preview
    /// uploaded ahead of it (§3.2).
    private func previewSource(record: SessionRecord, photo: PhotoRecord) -> UploadPreview? {
        UploadPreview.source(record: record, photo: photo, inbox: inboxURL)
    }

    /// Fills `photos.exif_json` from the source the preview was just served from
    /// (§3.1). Only a landed file has bytes to read; a declared-but-arriving one
    /// leaves the column NULL. This is a derived cache, so every failure — an
    /// unreadable source or bytes image-core cannot parse — is ignored. A fill
    /// bumps `rev`, so connected clients hear of it like any other change.
    private func fillExifIfNeeded(_ store: LibraryStore, photo: PhotoRecord,
                                  source: UploadPreview) {
        guard photo.exifJSON == nil, source.landed,
              let json = PhotoExifCache.json(fileAt: source.url),
              let record = try? store.setPhotoExif(sessionID: photo.sessionID, stem: photo.stem,
                                                   json: json, source: photo) else { return }
        events?.publish(.sessionUpdated(id: record.id, rev: record.rev))
    }

    /// The complete JPG's URL, or nil when the store has none for this stem.
    private func originalURL(record: SessionRecord, photo: PhotoRecord) -> URL? {
        guard photo.jpgState == .complete, let name = photo.jpgName else { return nil }
        return inboxFolder(record.folderName).appendingPathComponent(name)
    }

    /// The `?v=` cache-buster of an original: the store's recorded hash when it
    /// has one (the same token the route's ETag uses), otherwise the file's live
    /// `(size, mtime)` stamp.
    private func originalVersion(photo: PhotoRecord, url: URL) -> String {
        if let hash = photo.jpgSHA256, !hash.isEmpty { return "sha256-\(hash)" }
        return liveStamp(url) ?? "pending"
    }

    /// The source's current `(size, mtime)` token, or nil when the file is gone
    /// or unreadable. Read live rather than from the row: it is a cache-buster
    /// for a file served from disk (ingest is write-once, so it stays stable in
    /// normal use), and the original route validates the bytes it reads instead
    /// of trusting this token.
    private func liveStamp(_ url: URL) -> String? {
        try? PreviewStore.etag(forSource: url)
    }

    /// Source- and content-derived, matching what the preview route serves once
    /// available, and carrying `-pending` while nothing can be served yet so a
    /// polling client re-fetches once a preview arrives or is replaced.
    ///
    /// The preview cache is bucketed by the session's folder name (a live
    /// session owns its folder exclusively), which is also what Finalize cleans
    /// up and what the Mac app's own previews use.
    private func previewETag(record: SessionRecord, photo: PhotoRecord) throws -> String {
        guard let source = previewSource(record: record, photo: photo) else {
            return "v\(PreviewStore.versionTag)-pending"
        }
        do {
            return try PreviewStore.previewStatus(cfg: cfg, date: record.folderName,
                                                  stem: photo.stem, source: source.url,
                                                  declared: source.declaration).etag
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

    private static func decisionValue(_ value: Decision) -> DecisionValue {
        switch value {
        case .keep: return .keep
        case .reject: return .reject
        case .undecided: return .undecided
        }
    }

    private static func storeDecision(_ value: DecisionValue) -> Decision {
        switch value {
        case .keep: return .keep
        case .reject: return .reject
        case .undecided: return .undecided
        }
    }

    private static func notWritable(_ record: SessionRecord) -> LibraryStoreError {
        record.status == .finalized
            ? .sessionFinalized(record.id)
            : .sessionNotWritable(id: record.id, status: record.status)
    }

    /// Store failures on the wire: `409` while a finalize or a crash recovery
    /// owns the session, `410` once it is finalized (§3.1).
    private static func backendError(_ error: LibraryStoreError,
                                     cfg: PCConfig) -> CullBackendError {
        switch error {
        case let .sessionNotFound(id):
            return .notFound("unknown session \(id)")
        case let .sessionNotWritable(_, status):
            return .locked("session is \(status.rawValue); retry later")
        case let .sessionFinalized(id):
            return .gone("session \(id) is finalized")
        case let .invalidValue(message):
            return .badRequest(message)
        case let .invalidTransition(id, _, to):
            return .conflict("session \(id) cannot become \(to.rawValue)")
        case let .revisionChanged(id, _, _):
            return .conflict("session \(id) changed since it was reviewed; review it again")
        case let .schemaTooNew(found, supported):
            return .scrubbedFailure("state.db schema \(found) is newer than this host supports "
                                    + "(\(supported)); update the host", cfg: cfg)
        }
    }
}
