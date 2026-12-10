#if canImport(Darwin)
import Darwin
import Foundation
import PhotoCullCore
import PhotoCullImage
import PhotoCullServer

// RemoteSpoolUploader.swift — the Home Server client's offline SD-card spool
// (docs/ARCHITECTURE.md §4.2): ingest into `spool/<id>/`, the spool's own view
// of a session, and the one background uploader that declares each spool
// session, flushes its offline edits and sends previews → JPGs → non-rejected
// RAWs, evicting what the host verified.
extension RemoteLibraryClient {
    // MARK: - Ingest

    /// Copy an SD card into the spool (docs/ARCHITECTURE.md §4.2, offline-capable
    /// ingest): `Ingest.run` groups the card by EXIF capture date into a fresh
    /// staging folder inside the client root, then each date folder becomes one
    /// spool session `<date>-<8 hex>` with every file's `(size, mtime, sha256)`
    /// recorded. The card can be ejected as soon as this returns.
    ///
    /// `Ingest.run` writes into `cfg.paths.inbox` and applies no mode gate of its
    /// own — `PCConfig.validate` and `LibraryMode.requireLibraryRoots` are what
    /// gate a *library*, and Home Server mode never opens one — so pointing the
    /// copy at `<client root>/spool/.incoming-<uuid>/` needs no allowance and
    /// leaves the REAL/DEV gate exactly as it was.
    public func ingest(source: URL?,
                       progress: @escaping @Sendable (IngestProgress) -> Void) async throws -> IngestResult {
        let incoming = store.spoolURL.appendingPathComponent(".incoming-\(UUID().uuidString)",
                                                            isDirectory: true)
        var staging = configuration
        staging.paths.inbox = incoming.path
        // A card copy blocks for as long as the card is slow: never on a
        // cooperative thread the rest of the app shares.
        let copied: IngestResult
        do {
            copied = try await Task.detached(priority: .userInitiated) {
                try Ingest.run(cfg: staging, source: source, onProgress: progress)
            }.value
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            throw error
        }
        var ids: [String] = []
        do {
            for date in copied.folders {
                let id = Self.newSessionID(date: date)
                let from = incoming.appendingPathComponent(date, isDirectory: true)
                let to = store.spoolURL.appendingPathComponent(id, isDirectory: true)
                try FileManager.default.moveItem(at: from, to: to)
                // Hashed outside the store lock: a card's bytes are read here,
                // never while another thread waits for the database.
                let files = try Self.spoolInputs(sessionID: id, folder: to, cfg: configuration)
                guard !files.isEmpty else {
                    try? FileManager.default.removeItem(at: to)
                    continue
                }
                do {
                    guard try commit({ () throws -> Void in
                        _ = try store.createSpoolSession(id: id, date: date, files: files)
                    }) != nil else { throw RemoteLibraryError.stopped }
                } catch {
                    // No rows means no session: a copy left behind would be an
                    // orphan nothing can list, upload or evict.
                    try? FileManager.default.removeItem(at: to)
                    throw error
                }
                ids.append(id)
            }
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            // Some dates may already be registered: the owner has to hear that
            // the card was partly taken, never that the ingest failed cleanly.
            guard ids.isEmpty else {
                throw LibraryClientError.ingestRegistrationFailed(
                    folders: ids, reason: error.localizedDescription)
            }
            throw error
        }
        try? FileManager.default.removeItem(at: incoming)
        // The host is told about the new sessions in the background: uploads do
        // not hold up the owner's culling.
        kickUploader()
        return IngestResult(copied: copied.copied, skipped: copied.skipped, folders: ids)
    }

    /// The id a date folder becomes on both sides: `<date>-<8 lowercase hex>`.
    /// The host's upload ids are folder names (`WireValidation.plainComponent`:
    /// no dot, no separator, no control byte), which this passes with room to
    /// spare, and the 8 hex digits keep two shoots on one calendar day apart.
    static func newSessionID(date: String) -> String {
        String(format: "%@-%08x", date, UInt32.random(in: UInt32.min...UInt32.max))
    }

    /// Every file of one date folder as a spool row, relative to `spool/`.
    static func spoolInputs(sessionID: String, folder: URL,
                                    cfg: PCConfig) throws -> [RemoteSpoolFileInput] {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        let raw = cfg.rawExtSet
        var inputs: [RemoteSpoolFileInput] = []
        for name in names where !name.hasPrefix(".") {
            let url = folder.appendingPathComponent(name)
            let ext = (name as NSString).pathExtension
            guard !ext.isEmpty else { continue }
            let stem = String(name.dropLast(ext.count + 1))
            let kind: RemoteSpoolFileKind = raw.contains(ext.uppercased()) ? .raw : .jpg
            let stamp = try SyncHash.stamp(fileAt: url.path)
            inputs.append(RemoteSpoolFileInput(stem: stem, kind: kind, name: name,
                                               relPath: "\(sessionID)/\(name)",
                                               size: stamp.size, mtimeNS: stamp.mtimeNs,
                                               sha256: try SyncHash.hex(fileAt: url.path)))
        }
        return inputs
    }

    /// What Settings shows about the spool (Slice 5): one row per session, with
    /// the counts and the reason it stopped, if it did.
    public func spoolStatus() throws -> [RemoteSpoolStatus] {
        try store.spoolSessions().map { session in
            let files = try store.spoolFiles(sessionID: session.id)
            return RemoteSpoolStatus(id: session.id, date: session.date,
                                     registered: session.registered, files: files.count,
                                     uploaded: files.filter { $0.state != .pending }.count,
                                     evicted: files.filter { $0.state == .evicted }.count,
                                     pausedError: session.pausedError)
        }
    }

    /// Clears a session's tamper pause after re-checking every file it still has
    /// to send against its recorded sha256 (not only size and mtime). Throws,
    /// leaving the pause in place, while any such file is missing or differs:
    /// then the card has to be ingested again. Queued decisions are untouched.
    public func resumeSpoolSession(id: String) throws {
        let files = try store.spoolFiles(sessionID: id)
        for file in files where file.state == .pending {
            guard let url = spoolFileURL(relPath: file.relPath),
                  (try? store.requireRealDirectory(url.deletingLastPathComponent())) != nil,
                  (try? SyncHash.hex(fileAt: url.path)) == file.sha256 else {
                throw RemoteLibraryError.invalidComponent(
                    "\(file.name) is missing or changed on the Mac; ingest the card again")
            }
            // Same bytes: adopt the file's current stamp so the size/mtime
            // check stops flagging a file whose timestamp alone changed.
            if let stamp = try? SyncHash.stamp(fileAt: url.path),
               stamp.size != file.size || stamp.mtimeNs != file.mtimeNS {
                guard try commit({ () throws -> Void in
                    try store.updateSpoolFileStamp(sessionID: id, stem: file.stem,
                                                   kind: file.kind, mtimeNS: stamp.mtimeNs)
                }) != nil else { throw RemoteLibraryError.stopped }
            }
        }
        guard try commit({ () throws -> Void in _ = try store.setSpoolError(sessionID: id, error: nil) }) != nil else {
            throw RemoteLibraryError.stopped
        }
        kickUploader()
    }

    /// Tells a previous run's unfinished staging folder apart from a session:
    /// `.incoming-*` is never a session id, so it is reported, not used.
    func sweepLeftoverIngest() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: store.spoolURL.path)) ?? []
        for name in names.sorted() where name.hasPrefix(".incoming-") {
            log("spool: leaving \(name) alone (an earlier ingest did not finish)")
        }
    }

    // MARK: - Spool views

    func spoolSession(id: String) -> RemoteSpoolSession? {
        ((try? store.spoolSessions()) ?? []).first { $0.id == id }
    }

    /// `<spool>/<relPath>`. The row's path is relative to `spool/` and was
    /// validated by the store (not absolute, no `..`), so the join is the
    /// containment check — every byte this client reads, moves or unlinks comes
    /// from a row it wrote, never from the host's data.
    func spoolFileURL(relPath: String) -> URL? {
        guard !relPath.isEmpty, !relPath.hasPrefix("/"),
              !relPath.split(separator: "/").contains("..") else { return nil }
        return store.spoolURL.appendingPathComponent(relPath)
    }

    /// One spool session as the sidebar lists it: its photos are the files the
    /// Mac holds, its decisions are the outbox laid over "all undecided", and its
    /// upload badge counts the files the host has verified.
    func spoolSummaries() throws -> [LibrarySessionSummary] {
        try store.spoolSessions().map { session in
            let snapshot = try spoolSnapshot(session, assets: false)
            return LibrarySessionSummary(session: snapshot.session, counts: snapshot.counts,
                                        upload: snapshot.upload)
        }
    }

    /// A spool session's own view of itself: every file as a complete slot on the
    /// Mac (its bytes are here, whatever the host has of them), the outbox laid
    /// over it, and — for a session opened for culling — where each photo's
    /// display bytes are.
    func spoolSnapshot(_ session: RemoteSpoolSession,
                               assets: Bool = true) throws -> LibrarySessionSnapshot {
        let files = try store.spoolFiles(sessionID: session.id)
        let photos = Self.spoolPhotos(sessionID: session.id, files: files)
        let decisions = photos.map { DecisionRecord(stem: $0.stem) }
        let base = LibrarySessionSnapshot(
            session: SessionRecord(id: session.id, date: session.date, folderName: session.id,
                                   status: .open, rev: 0, createdAt: session.createdAt),
            photos: photos, decisions: decisions,
            counts: Self.counts(photos: photos, decisions: decisions),
            upload: Self.spoolUploadProgress(files))
        var snapshot = overlay(base)
        if assets { snapshot.assets = spoolAssets(sessionID: session.id, files: files) }
        return snapshot
    }

    /// One row per stem, its slots complete: the spool holds the bytes, so the
    /// host's per-file state is not what this view answers.
    static func spoolPhotos(sessionID: String, files: [RemoteSpoolFile]) -> [PhotoRecord] {
        var stems: [String] = []
        for file in files where !stems.contains(file.stem) { stems.append(file.stem) }
        return stems.sorted().map { stem in
            let rows = files.filter { $0.stem == stem }
            let jpg = rows.first { $0.kind == .jpg }
            let raw = rows.first { $0.kind == .raw }
            return PhotoRecord(sessionID: sessionID, stem: stem,
                               jpgName: jpg?.name, jpgSize: jpg?.size, jpgSHA256: jpg?.sha256,
                               jpgMTimeNS: jpg?.mtimeNS,
                               jpgState: jpg == nil ? .missing : .complete,
                               jpgReceived: jpg?.size ?? 0,
                               rawName: raw?.name, rawSize: raw?.size, rawSHA256: raw?.sha256,
                               rawMTimeNS: raw?.mtimeNS,
                               rawState: raw == nil ? .missing : .complete,
                               rawReceived: raw?.size ?? 0)
        }
    }

    /// Verified = the host has the bytes (still in the spool, or evicted after
    /// verification); required = every file the card yielded.
    static func spoolUploadProgress(_ files: [RemoteSpoolFile]) -> SessionUploadProgress {
        SessionUploadProgress(verified: files.filter { $0.state != .pending }.count,
                              required: files.count)
    }

    /// Where a spool photo's display bytes are now: the spool JPG, else its RAW,
    /// else the JPG this client moved into `cache/originals/` after the host
    /// verified it. A stem with none of those gets no asset.
    func spoolAssets(sessionID: String,
                             files: [RemoteSpoolFile]) -> [String: LibraryImageAsset] {
        var assets: [String: LibraryImageAsset] = [:]
        for file in files.sorted(by: { $0.kind.rawValue < $1.kind.rawValue }) {
            guard assets[file.stem] == nil, file.state == .pending,
                  let url = spoolFileURL(relPath: file.relPath),
                  (try? store.requireRealDirectory(url.deletingLastPathComponent())) != nil,
                  (try? SyncHash.stamp(fileAt: url.path)) != nil else { continue }
            assets[file.stem] = LibraryImageAsset(url: url)
        }
        for file in files where assets[file.stem] == nil {
            guard file.kind == .jpg,
                  let cached = cachedAsset(kind: .original, sessionID: sessionID,
                                           stem: file.stem) else { continue }
            assets[file.stem] = cached
        }
        return assets
    }

    /// The sessions this client saw before the host went away, as list rows.
    func rememberedSummaries() -> [LibrarySessionSummary] {
        withStateLock {
            snapshots.values.map {
                LibrarySessionSummary(session: $0.session, counts: $0.counts, upload: $0.upload)
            }
        }
    }

    // MARK: - Uploader

    /// Starts (or nudges) the one background uploader. Kicked by an ingest, by an
    /// SSE connect — the host is obviously reachable — and by the uploader's own
    /// timer while spool sessions remain. A kick wakes a parked uploader at once.
    public func kickUploader() {
        withStateLock { () -> Void in
            guard !stopped else { return }
            uploadSignal.kick()
            guard uploaderTask == nil else { return }
            let signal = uploadSignal
            // The loop holds the client weakly: only for one bounded pass at a
            // time, never while it waits, so a client nobody holds goes away.
            uploaderTask = Task { [weak self] in
                var backoff = Self.initialRetryDelay
                while !Task.isCancelled {
                    signal.consume()
                    guard let wait = await self?.uploadIteration(backoff: &backoff) else { break }
                    if Task.isCancelled { break }
                    await signal.wait(seconds: wait)
                }
                guard let self else { return }
                let restart: Bool = self.withStateLock { () -> Bool in
                    self.uploaderTask = nil
                    // A kick that landed exactly as the task finished.
                    return signal.pending && !self.stopped
                }
                if restart, !Task.isCancelled { self.kickUploader() }
            }
        }
    }

    /// One pass over the spool, and how long to wait before the next: the
    /// normal interval after a pass that reached the host, the growing backoff
    /// (2 s → 60 s) after one that did not. Nil when the spool is empty.
    func uploadIteration(backoff: inout Double) async -> Double? {
        let sessions = (try? store.spoolSessions()) ?? []
        if sessions.isEmpty { return nil }
        if await uploadPass(sessions) {
            backoff = Self.initialRetryDelay
            return Self.uploadInterval
        }
        let wait = backoff
        backoff = min(backoff * 2, Self.maxRetryDelay)
        return wait
    }

    /// How one session's pass ended: carry on, stop this session, or stop the
    /// whole pass because the host could not be reached at all.
    enum UploadStep { case go, stopped, offline }

    /// One pass over the spool; false when the host could not be reached.
    func uploadPass(_ sessions: [RemoteSpoolSession]) async -> Bool {
        // Oldest first: the shoot that has waited longest reaches the host first.
        for session in sessions.reversed() {
            if Task.isCancelled { return true }
            if case .offline = await uploadSession(session) { return false }
        }
        return true
    }

    func uploadSession(_ session: RemoteSpoolSession) async -> UploadStep {
        // 1. A paused session stays paused until the owner re-ingests the card.
        guard session.pausedError == nil else { return .stopped }
        guard let files = try? store.spoolFiles(sessionID: session.id) else { return .stopped }
        // Before anything at all is sent: the `(size, mtime)` on the row is the
        // only claim the host's verified bytes will have. A file that changed or
        // vanished on the Mac pauses the session instead of sending bytes the
        // manifest never declared — including a preview rendered from it, which
        // would otherwise reach the host ahead of the original it belongs to.
        if let damaged = Self.previewSources(files).values
            .first(where: { $0.state == .pending && !spoolFileIntact($0) }) {
            return pause(session, file: damaged)
        }

        // 2. Declare (or re-declare) the manifest. Idempotent on the host, so a
        // resumed uploader costs one small request per pass.
        switch await register(session, files: files) {
        case .offline: return .offline
        case .stopped: return .stopped
        case .go: break
        }

        // 3. Offline edits first: a reject made without a connection has to
        // reach the host before any RAW is sent, or a photo the owner threw away
        // would be uploaded anyway.
        if let rows = try? store.pendingChanges(sessionID: session.id), !rows.isEmpty {
            switch await flush(rows: rows, sessionID: session.id) {
            case let .accepted(detail):
                remember(detail)
            case let .refused(message):
                log("upload: \(session.id): the host refused \(rows.count) queued edit(s): \(message)")
            case .transient:
                log("upload: \(session.id): queued edits could not be sent; retrying later")
                return .offline
            }
        }

        // 4. Previews, so a phone can start culling while the originals come.
        switch await uploadPreviews(session, files: files) {
        case .offline: return .offline
        case .stopped: return .stopped
        case .go: break
        }

        // 5a. JPGs, always before their pair's RAW.
        switch await uploadFiles(session, kind: .jpg) {
        case .offline: return .offline
        case .stopped: return .stopped
        case .go: break
        }

        // 5b. RAWs — but only those the host does not hold as rejected, re-read
        // right before the phase because a decision may have moved meanwhile.
        let pendingRAWs = files.contains { $0.kind == .raw && $0.state == .pending }
        if pendingRAWs {
            switch await uploadFiles(session, kind: .raw) {
            case .offline: return .offline
            case .stopped: return .stopped
            case .go: break
            }
        }
        // 6. Nothing left to send: the rows stay until the host finalizes the
        // session, because its rejected RAWs are the owner's originals.
        return .go
    }

    func register(_ session: RemoteSpoolSession,
                          files: [RemoteSpoolFile]) async -> UploadStep {
        var stems: [String] = []
        for file in files where !stems.contains(file.stem) { stems.append(file.stem) }
        let photos = stems.sorted().map { stem -> UploadPhotoBody in
            let rows = files.filter { $0.stem == stem }
            return UploadPhotoBody(stem: stem,
                                   jpg: rows.first { $0.kind == .jpg }.map(Self.declared),
                                   raw: rows.first { $0.kind == .raw }.map(Self.declared))
        }
        let manifest = UploadManifestBody(id: session.id, date: session.date, photos: photos)
        let body: Data
        do {
            body = try JSONEncoder().encode(manifest)
        } catch {
            log("upload: \(session.id): the manifest could not be encoded: "
                + error.localizedDescription)
            return .stopped
        }
        let reply: HTTPReply
        do {
            reply = try await send("POST", path: "/api/uploads/sessions", body: body)
        } catch {
            log("upload: \(session.id): \(error.localizedDescription)")
            return .offline
        }
        switch reply.status {
        case 200:
            guard commit({ () -> Void in _ = try? store.markSessionRegistered(id: session.id) }) != nil else {
                return .stopped
            }
            return .go
        case 410:
            // The host finalized this session (from the phone, while this Mac
            // was away): its spool copy is no longer owed to anyone.
            sessionGone(session.id)
            return .stopped
        case 400, 409:
            // The host will never accept this manifest (another declaration, an
            // unusable id or name, a session that is gone): retrying cannot
            // help, so the session is paused with the host's own words.
            let message = Self.message(reply)
                ?? "The host refused this session's upload manifest (HTTP \(reply.status))."
            commit { _ = try? store.setSpoolError(sessionID: session.id, error: message) }
            log("upload: \(session.id) paused: \(message)")
            return .stopped
        default:
            log("upload: \(session.id): the manifest answered HTTP \(reply.status); retrying later")
            return .offline
        }
    }

    static func declared(_ file: RemoteSpoolFile) -> UploadFileBody {
        UploadFileBody(name: file.name, size: file.size, sha256: file.sha256, mtimeNS: file.mtimeNS)
    }

    /// The file a stem's preview is rendered from: its JPG, or its RAW when the
    /// stem has no JPG.
    static func previewSources(_ files: [RemoteSpoolFile]) -> [String: RemoteSpoolFile] {
        var sources: [String: RemoteSpoolFile] = [:]
        for file in files {
            if sources[file.stem] == nil || (sources[file.stem]?.kind == .raw && file.kind == .jpg) {
                sources[file.stem] = file
            }
        }
        return sources
    }

    func uploadPreviews(_ session: RemoteSpoolSession,
                                files: [RemoteSpoolFile]) async -> UploadStep {
        for (stem, file) in Self.previewSources(files).sorted(by: { $0.key < $1.key }) {
            if Task.isCancelled { return .stopped }
            guard !file.previewUploaded, file.state == .pending, spoolFileIntact(file),
                  let url = spoolFileURL(relPath: file.relPath) else { continue }
            let jpeg: Data
            do {
                // image-core renders the same 2048 px sRGB JPEG on both sides, so
                // the preview the phone sees is the one this Mac culled from.
                jpeg = try ImageCore.preview(try Data(contentsOf: url),
                                            maxEdge: UInt32(PreviewStore.maxPixel))
            } catch {
                // A source the core cannot render is not a reason to stop the
                // session: the host renders it from the original once that lands.
                log("upload: \(session.id)/\(stem): no preview available "
                    + "(\(error.localizedDescription))")
                continue
            }
            let reply: HTTPReply
            do {
                reply = try await send("PUT", path: "/api/uploads/sessions/"
                    + "\(try Self.component(session.id))/previews/\(try Self.component(stem))",
                    body: jpeg)
            } catch {
                log("upload: \(session.id)/\(stem): the preview could not be sent: "
                    + error.localizedDescription)
                return .offline
            }
            guard reply.status == 204 || reply.status == 200 else {
                log("upload: \(session.id)/\(stem): the preview answered HTTP \(reply.status)")
                continue
            }
            guard commit({ () -> Void in
                _ = try? store.markPreviewUploaded(sessionID: session.id, stem: stem)
                cachePreview(sessionID: session.id, stem: stem, jpeg: jpeg)
            }) != nil else { return .stopped }
        }
        return .go
    }

    /// Keeps the preview this Mac rendered in the same `cache/previews/` file and
    /// `cache_index` row a downloaded one has, so opening the session never
    /// fetches its own bytes back from the host.
    /// Call inside `commit`.
    func cachePreview(sessionID: String, stem: String, jpeg: Data) {
        guard let relPath = try? cacheRelPath(kind: .preview, sessionID: sessionID, stem: stem),
              let destination = try? writeCacheFile(relPath: relPath, bytes: jpeg) else { return }
        _ = try? record(destination, kind: .preview, sessionID: sessionID, stem: stem,
                        relPath: relPath, bytes: jpeg, etag: "")
        evictPreviews(keeping: [relPath])
    }

    /// Uploads one kind of a session's files, one at a time, oldest row first.
    /// A row already `uploaded` is included: its eviction is what a crash between
    /// the host's verification and the local move or unlink may have lost.
    func uploadFiles(_ session: RemoteSpoolSession,
                            kind: RemoteSpoolFileKind) async -> UploadStep {
        guard let all = try? store.spoolFiles(sessionID: session.id) else { return .stopped }
        let todo = all.filter { $0.kind == kind && $0.state != .evicted }
        guard !todo.isEmpty else { return .go }
        // RAWs: the reject set is re-read before the phase and again whenever
        // it is older than `rejectRecheckInterval`, so a photo rejected on the
        // phone (or offline on this Mac) mid-upload stops its RAW being sent.
        var rejected: Set<String> = []
        var rejectsReadAt = Date.distantPast
        let server: [String: UploadFileStatusResponse]
        switch await serverFiles(sessionID: session.id) {
        case let .files(files): server = files
        case .gone: return .stopped
        case .offline: return .offline
        }
        for file in todo {
            if Task.isCancelled { return .stopped }
            // A RAW never goes before its pair's JPG is verified on the host: a
            // landed RAW with no JPG beside it is a pairing the host cannot fix.
            if kind == .raw,
               all.contains(where: { $0.stem == file.stem && $0.kind == .jpg && $0.state == .pending }) {
                continue
            }
            if kind == .raw, file.state == .pending {
                if Date().timeIntervalSince(rejectsReadAt) >= Self.rejectRecheckInterval {
                    switch await currentRejects(sessionID: session.id) {
                    case let .success(set):
                        rejected = set
                        rejectsReadAt = Date()
                    case let .failure(error):
                        log("upload: \(session.id): the host's rejects could not be read: "
                            + error.localizedDescription)
                        return Self.isOffline(error) ? .offline : .stopped
                    }
                }
                if rejected.contains(file.stem) { continue }
            }
            switch await uploadOne(session, file: file, server: server[file.name]) {
            case .offline: return .offline
            case .stopped: return .stopped
            case .go: continue
            }
        }
        return .go
    }

    /// The stems rejected now: the host's decisions with this Mac's unsent
    /// edits laid over them, so an offline reject counts before it is flushed.
    func currentRejects(sessionID: String) async -> Result<Set<String>, any Error> {
        do {
            let detail = try await fetchDetail(id: sessionID)
            remember(detail)
            let snapshot = overlay(Self.snapshot(from: detail))
            return .success(Set(snapshot.decisions.filter { $0.decision == .reject }.map(\.stem)))
        } catch {
            return .failure(error)
        }
    }

    func uploadOne(_ session: RemoteSpoolSession, file: RemoteSpoolFile,
                          server: UploadFileStatusResponse?) async -> UploadStep {
        // The host already verified these bytes: only the local eviction is left,
        // and the spool file may legitimately be gone already.
        if file.state == .uploaded { return finishUploaded(session, file: file) ? .go : .stopped }
        // The row's `(size, mtime)` is the whole claim: a file rewritten since the
        // copy would upload bytes the manifest does not describe.
        guard spoolFileIntact(file) else { return pause(session, file: file) }
        if server?.state != "complete" {
            guard let url = spoolFileURL(relPath: file.relPath) else { return .stopped }
            // §4.2: the bytes about to go must still be the ones whose sha256
            // the manifest declared, not only the same size and mtime.
            guard (try? SyncHash.hex(fileAt: url.path)) == file.sha256 else {
                return pause(session, file: file)
            }
            let offset = server?.received ?? 0
            guard offset >= 0, offset <= file.size,
                  let stream = Self.bodyStream(of: url, from: offset) else {
                return pause(session, file: file)
            }
            guard let id = try? Self.component(session.id),
                  let name = try? Self.component(file.name) else { return .stopped }
            let path = "/api/uploads/sessions/\(id)/files/\(name)?offset=\(offset)"
            let reply: HTTPReply
            do {
                guard let sent = try await sendWatchingRejects(
                    path: path, stream: stream, length: file.size - offset,
                    watch: file.kind == .raw ? (session.id, file.stem) : nil) else {
                    // Rejected while it was on its way: the host keeps the
                    // partial bytes, and nothing more of this RAW is sent.
                    log("upload: \(session.id)/\(file.name): rejected mid-upload; stopped sending it")
                    return .go
                }
                reply = sent
            } catch {
                log("upload: \(session.id)/\(file.name): \(error.localizedDescription)")
                return .offline
            }
            guard reply.status == 200 else {
                // A 409 (an offset that moved, a declaration that changed) is
                // retried next pass from a fresh status, never guessed at.
                log("upload: \(session.id)/\(file.name): the host answered HTTP \(reply.status)")
                return .stopped
            }
            guard let status = try? JSONDecoder().decode(UploadFileStatusResponse.self,
                                                         from: reply.body),
                  status.state == "complete" else {
                log("upload: \(session.id)/\(file.name): the host did not report the file complete")
                return .stopped
            }
        }
        return finishUploaded(session, file: file) ? .go : .stopped
    }

    /// The file PUT. For a RAW (`watch`), the host's reject set is re-read
    /// every `rejectRecheckInterval` while the bytes stream, and the upload is
    /// cancelled the moment its stem is rejected — answered as nil. A recheck
    /// that fails leaves the upload alone.
    func sendWatchingRejects(path: String, stream: InputStream, length: Int64,
                             watch: (sessionID: String, stem: String)?) async throws -> HTTPReply? {
        guard let watch else {
            return try await send("PUT", path: path, bodyStream: stream, length: length,
                                  timeout: Self.fileUploadTimeout)
        }
        return try await withThrowingTaskGroup(of: HTTPReply?.self) { group in
            group.addTask {
                try await self.send("PUT", path: path, bodyStream: stream, length: length,
                                    timeout: Self.fileUploadTimeout)
            }
            group.addTask {
                while true {
                    try await Task.sleep(nanoseconds: UInt64(Self.rejectRecheckInterval
                                                              * 1_000_000_000))
                    if case let .success(rejected) = await self.currentRejects(
                        sessionID: watch.sessionID), rejected.contains(watch.stem) {
                        return nil
                    }
                }
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { return nil }
            return first
        }
    }

    /// One spool file from `offset` to its end, streamed from disk: a RAW is
    /// never held in memory, and the whole-file `URLSession.upload` would
    /// resend what the host already has.
    static func bodyStream(of url: URL, from offset: Int64) -> InputStream? {
        guard let stream = InputStream(url: url) else { return nil }
        if offset > 0,
           !stream.setProperty(NSNumber(value: offset), forKey: .fileCurrentOffsetKey) {
            return nil
        }
        return stream
    }

    enum ServerFiles {
        case files([String: UploadFileStatusResponse])
        /// The host answered, but not with this session's upload state.
        case gone
        case offline
    }

    func serverFiles(sessionID: String) async -> ServerFiles {
        let reply: HTTPReply
        do {
            reply = try await send("GET",
                                   path: "/api/uploads/sessions/\(try Self.component(sessionID))")
        } catch {
            log("upload: \(sessionID): \(error.localizedDescription)")
            return .offline
        }
        guard reply.status == 200 else {
            log("upload: \(sessionID): the upload state answered HTTP \(reply.status)")
            if reply.status == 410 { sessionGone(sessionID) }
            return .gone
        }
        guard let body = try? JSONDecoder().decode(UploadSessionResponse.self, from: reply.body) else {
            log("upload: \(sessionID): the upload state could not be read")
            return .gone
        }
        var files: [String: UploadFileStatusResponse] = [:]
        for photo in body.photos {
            for file in [photo.jpg, photo.raw].compactMap({ $0 }) { files[file.name] = file }
        }
        return .files(files)
    }

    /// The host verified these bytes: record it, then evict the Mac's copy — a
    /// JPG into the bounded `cache/originals/` cache (so 1:1 zoom still needs no
    /// request), a RAW deleted outright (it is never displayed).
    func finishUploaded(_ session: RemoteSpoolSession, file: RemoteSpoolFile) -> Bool {
        // Hashing is slow and stays outside the lifecycle gate; every move,
        // row update and eviction below runs inside it, after re-checking that
        // the client was not stopped meanwhile (the next client then resumes
        // from the host's state, which already has these bytes).
        guard file.kind == .jpg else {
            return commit {
                guard (try? store.markFileUploaded(sessionID: session.id, stem: file.stem,
                                                   kind: .raw)) != nil else { return false }
                if let url = spoolFileURL(relPath: file.relPath),
                   (try? store.requireRealDirectory(url.deletingLastPathComponent())) != nil {
                    try? FileManager.default.removeItem(at: url)
                }
                _ = try? store.markFileEvicted(sessionID: session.id, stem: file.stem, kind: .raw)
                return true
            } ?? false
        }
        guard let relPath = try? cacheRelPath(kind: .original, sessionID: session.id,
                                             stem: file.stem),
              let source = spoolFileURL(relPath: file.relPath),
              let destination = cacheFileURL(relPath: relPath),
              (try? store.requireRealDirectory(source.deletingLastPathComponent())) != nil
        else { return false }
        // The host verified the bytes that were sent; the spool copy must still
        // be those bytes before it becomes the cached original. With no spool
        // copy left, an interrupted move may have put it in the cache already:
        // only bytes that hash to the verified sha256 are adopted. Anything
        // else is dropped and re-fetched from the host on demand.
        let sourceExists = FileManager.default.fileExists(atPath: source.path)
        let sourceMatches = sourceExists && (try? SyncHash.hex(fileAt: source.path)) == file.sha256
        let destinationDirOK = (try? store.requireRealDirectory(
            destination.deletingLastPathComponent())) != nil
        let destinationExists = destinationDirOK
            && FileManager.default.fileExists(atPath: destination.path)
        let destinationMatches = !sourceExists && destinationExists
            && (try? SyncHash.hex(fileAt: destination.path)) == file.sha256

        return commit { () -> Bool in
            guard (try? store.markFileUploaded(sessionID: session.id, stem: file.stem,
                                               kind: .jpg)) != nil else { return false }
            if sourceExists, !sourceMatches {
                log("upload: \(session.id)/\(file.name): the spool copy no longer matches the "
                    + "verified hash; dropping it, the original will be re-fetched")
                try? FileManager.default.removeItem(at: source)
                _ = try? store.markFileEvicted(sessionID: session.id, stem: file.stem, kind: .jpg)
                return true
            }
            if !sourceExists, destinationExists, !destinationMatches {
                log("upload: \(session.id)/\(file.name): the cached copy does not match the "
                    + "verified hash; dropping it, the original will be re-fetched")
                try? FileManager.default.removeItem(at: destination)
                _ = try? store.removeCacheEntry(kind: .original, sessionID: session.id,
                                                stem: file.stem)
                _ = try? store.markFileEvicted(sessionID: session.id, stem: file.stem, kind: .jpg)
                return true
            }
            if sourceExists || !destinationExists {
                do {
                    try store.requireRealDirectory(destination.deletingLastPathComponent(),
                                                   create: true)
                    // The verified bytes are the spool copy's, so a destination
                    // left by an interrupted move is simply replaced.
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: source, to: destination)
                } catch {
                    log("upload: \(session.id)/\(file.name): the verified JPG could not move "
                        + "into the cache: \(error.localizedDescription)")
                    return false
                }
            }
            if let stamp = try? SyncHash.stamp(fileAt: destination.path) {
                try? store.recordCacheEntry(kind: .original, sessionID: session.id, stem: file.stem,
                                            relPath: relPath, size: stamp.size,
                                            mtimeNS: stamp.mtimeNs, sha256: file.sha256,
                                            etag: Self.hashTag(file.sha256))
            }
            _ = try? store.markFileEvicted(sessionID: session.id, stem: file.stem, kind: .jpg)
            evictOriginals(keeping: [relPath])
            // The display bytes of this photo moved from `spool/` into the
            // cache: the UI holds the old path, so it is told to refetch.
            publish(.sessionChanged(id: session.id, rev: Self.assetsMovedRev))
            return true
        } ?? false
    }

    /// The ETag spelling this client records for bytes it uploaded itself: the
    /// same `sha256-<hex>` a download's `normalizedETag` produces, so one cache
    /// row's validator reads the same whichever way its bytes arrived.
    static func hashTag(_ sha256: String) -> String { "sha256-\(sha256)" }

    func spoolFileIntact(_ file: RemoteSpoolFile) -> Bool {
        guard let url = spoolFileURL(relPath: file.relPath),
              (try? store.requireRealDirectory(url.deletingLastPathComponent())) != nil,
              let stamp = try? SyncHash.stamp(fileAt: url.path) else { return false }
        return stamp.size == file.size && stamp.mtimeNs == file.mtimeNS
    }

    func pause(_ session: RemoteSpoolSession, file: RemoteSpoolFile) -> UploadStep {
        let reason = "\(file.name) changed or went missing on the Mac; re-ingest the card."
        commit { _ = try? store.setSpoolError(sessionID: session.id, error: reason) }
        log("upload: \(session.id) paused: \(reason)")
        return .stopped
    }

    /// Drops a finalized session's spool: the rows first (so a failed unlink is
    /// at worst a stray file, never a row whose files are gone), then every file
    /// the rows named and the folder they lived in. Everything comes from a row
    /// this client wrote, never from the host's data.
    func dropSpool(sessionID: String) {
        let files = (try? store.spoolFiles(sessionID: sessionID)) ?? []
        _ = try? store.removeSpoolSession(id: sessionID)
        var folders: [String] = []
        for file in files {
            guard let url = spoolFileURL(relPath: file.relPath),
                  (try? store.requireRealDirectory(url.deletingLastPathComponent())) != nil
            else { continue }
            try? FileManager.default.removeItem(at: url)
            let folder = url.deletingLastPathComponent()
            guard folder.deletingLastPathComponent().standardizedFileURL
                    == store.spoolURL.standardizedFileURL,
                  !folders.contains(folder.lastPathComponent) else { continue }
            folders.append(folder.lastPathComponent)
        }
        for name in folders {
            guard name != ".", name != "..", !name.isEmpty, !name.hasPrefix(".") else { continue }
            let folder = store.spoolURL.appendingPathComponent(name, isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
        }
    }
}
/// The uploader's wake-up: `kick()` sets a flag and resumes a parked
/// `wait`, the timer resumes it after `seconds`, and `stop()` makes every
/// later wait return at once. No polling.
final class UploadSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var kicked = false
    private var stopped = false
    private var waiter: CheckedContinuation<Void, Never>?

    /// Whether a kick arrived since the last `consume()`.
    var pending: Bool { lock.withLock { kicked } }

    func consume() { lock.withLock { kicked = false } }

    func kick() {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
            kicked = true
            return take()
        }
        waiter?.resume()
    }

    func stop() {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
            stopped = true
            return take()
        }
        waiter?.resume()
    }

    /// Parks until a kick, `seconds`, `stop()` or cancellation.
    func wait(seconds: Double) async {
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.wake()
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let now: Bool = lock.withLock {
                    if kicked || stopped || Task.isCancelled { return true }
                    waiter = continuation
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            wake()
        }
    }

    private func wake() {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock { take() }
        waiter?.resume()
    }

    /// Call with the lock held.
    private func take() -> CheckedContinuation<Void, Never>? {
        let taken = waiter
        waiter = nil
        return taken
    }
}
#endif
