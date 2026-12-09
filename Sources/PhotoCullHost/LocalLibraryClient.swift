import Foundation
import Dispatch
import PhotoCullCore
import PhotoCullServer

// LocalLibraryClient.swift — the Mac's own library behind `LibraryClient`
// (docs/ARCHITECTURE.md §4.1).
//
// Backed by the same `LibraryStore` (SQLite WAL at `<root>/.photocull/state.db`)
// the embedded `CullServer` serves, so "Local mode", "Mac as server" and the
// phone are one authority, not two libraries reconciling sidecars. A
// `LibraryStore` is not Sendable — one connection, one thread at a time — so
// every call opens its own and closes it again, the pattern
// `LibraryCullBackend` already uses: WAL and `busy_timeout` make that safe
// between calls and against any other writer (the embedded server's requests,
// `photocull-serve` on the same root), and opening one is a `user_version` read.
//
// Two things are shared in-process rather than inferred from files:
//
//   * The `CullEventBus`, which the caller hands to its `CullServerHost` too.
//     This client publishes every change it makes and subscribes to the same
//     bus, so a decision made on the phone lands in the Mac UI as an event
//     (no 1 s sidecar poll), and a decision made on the Mac is visible to the
//     phone's `GET /api/events`.
//   * `openInboxFolder` + `InboxReconcile`, which is the one-time
//     `.photocull.json` import and disk reconciliation of §2.4: an inbox folder
//     the store has never seen becomes a session, and plain files stay truth for
//     which photos exist.
//
// What is deliberately *not* here: decoding (ImageIO stays on the Mac and reads
// the file this client points it at), Finalize (the store-authoritative flow
// needs the Mac's dump exports, macOS Trash and Immich render pass — Slice 3b
// wires it through `finalize(_:)`), Finder/Preview actions and the UI.

public struct LocalLibraryClient: LibraryClient {
    public let configuration: PCConfig
    public let mode: LibraryMode
    /// The bus this client shares with the embedded server; nil-free by design,
    /// so publishing never has to be optional.
    public let events: CullEventBus

    /// `<parent of inbox>`: the library root that holds `.photocull/state.db`.
    private let root: URL
    /// The configured inbox itself (`PCConfig.paths.inbox`). It is not assumed
    /// to be named `inbox` — the owner sets that path.
    private let inbox: URL

    /// - Parameters:
    ///   - cfg: the mode-gated configuration whose `inbox` names the library.
    ///   - events: the host's bus — the same one its `CullServerHost` serves.
    ///   - mode: the process's measured mode, so the root gate is decided on
    ///     what the process actually is (`LibraryMode.current` by default).
    /// - Throws: `LibraryClientError.refusedRoot` when the mode does not permit
    ///   the root. Checked before the store is opened, so a refused root never
    ///   gets a `.photocull/` directory.
    public init(cfg: PCConfig, events: CullEventBus = CullEventBus(),
                mode: LibraryMode = LibraryMode.current) throws {
        let inbox = URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.inbox))
        let root = inbox.deletingLastPathComponent()
        try LibraryMode.requireLibraryRoot(root.path, mode: mode)
        self.configuration = cfg
        self.mode = mode
        self.events = events
        self.root = root
        self.inbox = inbox
    }

    // MARK: - Sessions

    public func sessions() async throws -> [LibrarySessionSummary] {
        try withStore { store in
            // Every inbox folder gets its session (and its one-time
            // `.photocull.json` import) and one reconcile pass; a folder that
            // cannot be scanned fails the list instead of being served as truth.
            try InboxReconcile.syncInbox(store: store, config: configuration, inbox: inbox)
            let counts = try store.cullCounts()
            let progress = try store.uploadProgress()
            return try store.sessions()
                // A `finalizing` session is in flight and a `finalized` one is
                // gone: neither is listed (§2.4). `recovering` is listed so the
                // owner can see what needs repair.
                .filter { $0.status == .open || $0.status == .recovering }
                .map { record in
                    LibrarySessionSummary(
                        session: record,
                        counts: counts[record.id] ?? SessionCullCounts(total: 0, keep: 0, reject: 0),
                        upload: progress[record.id] ?? SessionUploadProgress(verified: 0, required: 0))
                }
        }
    }

    public func session(id: String) async throws -> LibrarySessionSnapshot {
        try withStore { store in
            guard let record = try store.session(id: id) else {
                throw LibraryStoreError.sessionNotFound(id)
            }
            // A finalized session's folder and photos are gone: its leftover rows
            // are history, not a session to cull.
            guard record.status != .finalized else {
                throw LibraryStoreError.sessionFinalized(id)
            }
            if record.status == .open {
                // Disk is truth for which photos exist (§2.4). A folder that
                // cannot be scanned leaves the last known rows in place; the
                // next call retries.
                _ = try? InboxReconcile.reconcile(store: store, sessionID: id,
                                                  config: configuration, inbox: inbox)
            }
            return try self.snapshot(store, id: id)
        }
    }

    public func apply(changes: [PhotoCullCore.SessionChange],
                      sessionID: String) async throws -> LibrarySessionSnapshot {
        let snapshot = try withStore { store in
            guard let record = try store.session(id: sessionID) else {
                throw LibraryStoreError.sessionNotFound(sessionID)
            }
            guard record.status.acceptsWrites else { throw notWritable(record) }
            // Validate the batch before writing anything: a change that names an
            // unknown photo is a caller bug, not a partial apply. `photos` is
            // truth for which stems the session has.
            let known = Set(try store.photos(sessionID: sessionID).map(\.stem))
            for change in changes {
                let stem = change.stem.uppercased()
                guard !stem.isEmpty else {
                    throw LibraryStoreError.invalidValue("change needs a stem")
                }
                guard known.contains(stem) else {
                    throw LibraryClientError.unknownPhoto(sessionID: sessionID, stem: change.stem)
                }
            }
            // One `BEGIN IMMEDIATE` transaction: the per-field LWW merge, the
            // single `rev` bump, and the refusal of a session that stopped being
            // writable between the read above and the write.
            let updated = try store.applyChanges(sessionID: sessionID, changes: changes)
            return try self.snapshot(store, id: updated.id)
        }
        // Committed: tell every listener (this Mac's UI, the phone's SSE stream)
        // the session's new revision. Nothing is published before the write, so
        // a listener never refetches state that was rolled back.
        events.publish(.sessionUpdated(id: snapshot.session.id, rev: snapshot.session.rev))
        return snapshot
    }

    // MARK: - Images

    public func image(sessionID: String, stem: String,
                      variant: LibraryImageVariant) async throws -> LibraryImageAsset {
        try withStore { store in
            guard let detail = try store.detail(sessionID: sessionID) else {
                throw LibraryStoreError.sessionNotFound(sessionID)
            }
            // A finalized session's folder is gone: its rows describe files that
            // no longer exist, so it is refused like every other read.
            guard detail.session.status != .finalized else {
                throw LibraryStoreError.sessionFinalized(sessionID)
            }
            let wanted = stem.uppercased()
            guard let photo = detail.photos.first(where: { $0.stem == wanted }) else {
                throw LibraryClientError.unknownPhoto(sessionID: sessionID, stem: stem)
            }
            let folder = InboxReconcile.inboxFolder(inbox: inbox,
                                                    folderName: detail.session.folderName)
            switch variant {
            case .original:
                guard let name = photo.jpgName, photo.jpgState == .complete else {
                    throw LibraryClientError.imageUnavailable(sessionID: sessionID, stem: stem,
                                                              variant: variant)
                }
                let url = folder.appendingPathComponent(name)
                return LibraryImageAsset(url: url, etag: Self.etag(photo.jpgSHA256, url))
            case .display:
                // The JPG the Mac would have got from `FilePairs`, or the RAW of a
                // stem whose JPG is gone (ImageIO decodes its embedded JPEG).
                if let name = photo.jpgName, photo.jpgState == .complete {
                    let url = folder.appendingPathComponent(name)
                    return LibraryImageAsset(url: url, etag: Self.etag(photo.jpgSHA256, url))
                }
                guard let name = photo.rawName, photo.rawState == .complete else {
                    throw LibraryClientError.imageUnavailable(sessionID: sessionID, stem: stem,
                                                              variant: variant)
                }
                let url = folder.appendingPathComponent(name)
                return LibraryImageAsset(url: url, etag: Self.etag(photo.rawSHA256, url))
            }
        }
    }

    // MARK: - Ingest

    public func ingest(source: URL?,
                       progress: @escaping @Sendable (IngestProgress) -> Void) async throws -> IngestResult {
        // Copying a card is minutes of blocking I/O: it gets its own thread, not
        // a cooperative one.
        let result = try await Self.runBlocking {
            try Ingest.run(cfg: configuration, source: source, onProgress: progress)
        }
        // The folders ingest created are sessions from this moment on: register
        // them (one-time sidecar import included) and reconcile what landed, so
        // the store — and every UI listening to the bus — has them without a
        // rescan of the whole inbox by the caller.
        let opened = try withStore { store in
            try result.folders.compactMap { folder -> SessionRecord? in
                guard let session = try? store.openInboxFolder(folder, inbox: inbox) else {
                    return nil
                }
                do {
                    return try InboxReconcile.reconcile(store: store, sessionID: session.session.id,
                                                        config: configuration, inbox: inbox).session
                } catch let error as LibraryStoreError {
                    switch error {
                    case .sessionNotWritable, .sessionFinalized: return session.session
                    default: throw error
                    }
                }
            }
        }
        for record in opened {
            // A listener that does not know this id yet refetches the list: the
            // stream has no separate "the session set changed" case.
            events.publish(.sessionUpdated(id: record.id, rev: record.rev))
        }
        return result
    }

    // MARK: - Finalize

    /// TODO(3b): the Mac's Finalize through the client.
    ///
    /// It is not implemented here because the Mac's finalize is not the server's:
    /// it writes `dump/` exports (`cfg.finalize.exportJPGs`), moves rejects to
    /// the macOS Trash instead of `trash/<folder>/`, suffixes a colliding archive
    /// name instead of refusing it, treats an undecided photo as keep rather
    /// than refusing, and its Immich copy pass (`ImmichUploads.prepareEdits` /
    /// `attachEdits`) reports progress through AppState's toast and modal. Those
    /// belong to AppState's context, not to a mode-agnostic library client.
    ///
    /// The shape of the implementation is already fixed by the store (see
    /// docs/SLICE-3-PLAN.md, "Mac Finalize"): claim the session
    /// (`beginFinalize`) → merge sidecar↔store while `open` → write the merged
    /// sidecar from the store → `Finalize.runMultiPartial` with the Mac's default
    /// hooks plus `beforeMoves` (`FinalizeQueue.stage`) and `allMoved`
    /// (`FinalizeQueue.commit`), reusing `CoreFinalizer`'s sidecar merge rather
    /// than a second copy of it.
    public func finalize(_ request: LibraryFinalizeRequest) async throws -> LibraryFinalizeOutcome {
        guard let first = request.sessionIDs.first else {
            throw LibraryStoreError.invalidValue("no sessions to finalize")
        }
        throw LibraryClientError.finalizePendingAppState(sessionID: first)
    }

    // MARK: - Live changes

    public func changes() -> AsyncStream<LibraryChange> {
        let upstream = events.subscribe()
        return AsyncStream(bufferingPolicy: .bufferingNewest(256)) { continuation in
            // The bus's own buffer already holds what was published before this
            // subscription starts consuming, so a change published while the
            // caller is still installing its `for await` is not lost.
            let task = Task {
                for await event in upstream { continuation.yield(Self.change(from: event)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Store plumbing

    /// One store connection, closed again on the way out (a `LibraryStore` is not
    /// Sendable, so one call is one connection).
    private func withStore<T>(_ body: (LibraryStore) throws -> T) throws -> T {
        let store = try LibraryStore(root: root)
        defer { store.close() }
        return try body(store)
    }

    /// Every inbox folder gets its session and one reconcile pass.
    private func snapshot(_ store: LibraryStore, id: String) throws -> LibrarySessionSnapshot {
        guard let detail = try store.detail(sessionID: id) else {
            throw LibraryStoreError.sessionNotFound(id)
        }
        return LibrarySessionSnapshot(
            session: detail.session,
            photos: detail.photos,
            decisions: detail.decisions,
            counts: try store.cullCounts(sessionID: id),
            upload: try store.uploadProgress(sessionID: id))
    }

    private func notWritable(_ record: SessionRecord) -> LibraryStoreError {
        record.status == .finalized
            ? .sessionFinalized(record.id)
            : .sessionNotWritable(id: record.id, status: record.status)
    }

    /// The bytes' version token: the store's recorded hash when it has one, else
    /// the file's live `(size, mtime)` stamp, else nil so the caller revalidates.
    private static func etag(_ hash: String?, _ url: URL) -> String? {
        if let hash, !hash.isEmpty { return "sha256-\(hash)" }
        return try? PreviewStore.etag(forSource: url)
    }

    private static func change(from event: CullEvent) -> LibraryChange {
        switch event {
        case let .sessionUpdated(id, rev): return .sessionChanged(id: id, rev: rev)
        case let .sessionFinalized(id): return .sessionFinalized(id: id)
        case let .uploadProgress(id, verified, required):
            return .uploadProgress(id: id, verified: verified, required: required)
        case let .immichUpdated(pending, failed):
            return .immichChanged(pending: pending, failed: failed)
        }
    }

    /// Runs blocking work on a system thread (the pattern the app's own bulk
    /// operations use), so a multi-minute ingest never ties up a cooperative one.
    private static func runBlocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do { continuation.resume(returning: try body()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
}
