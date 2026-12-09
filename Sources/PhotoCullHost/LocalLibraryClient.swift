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
    ///   the inbox *or* the database root beside it (`<parent of inbox>`), each
    ///   judged after symlinks are resolved. Checked before the store is opened,
    ///   so a refused library never gets a `.photocull/` directory.
    public init(cfg: PCConfig, events: CullEventBus = CullEventBus(),
                mode: LibraryMode = LibraryMode.current) throws {
        // One gate for both folders: `PCConfig.validate` asks the same function,
        // so Settings and this client cannot disagree about which database root
        // a config names or whether this mode may open it.
        let roots = try LibraryMode.requireLibraryRoots(inbox: cfg.paths.inbox, mode: mode)
        self.configuration = cfg
        self.mode = mode
        self.events = events
        self.root = URL(fileURLWithPath: roots.root)
        self.inbox = URL(fileURLWithPath: roots.inbox)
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
        // Ingest writes into the inbox before any store is opened: re-run the
        // gate first, like every store call does.
        try requireSameRoots()
        // Copying a card is minutes of blocking I/O: it gets its own thread, not
        // a cooperative one.
        let result = try await Self.runBlocking {
            try Ingest.run(cfg: configuration, source: source, onProgress: progress)
        }
        // The folders ingest created are sessions from this moment on: register
        // them (one-time sidecar import included) and reconcile what landed, so
        // the store — and every UI listening to the bus — has them without a
        // rescan of the whole inbox by the caller. A folder that does not become
        // a session is collected, not swallowed: the copy already happened, so
        // the caller must hear that the ingest was not clean.
        var opened: [SessionRecord] = []
        var failed: [(folder: String, reason: String)] = []
        try withStore { store in
            for folder in result.folders {
                do {
                    let session = try store.openInboxFolder(folder, inbox: inbox)
                    do {
                        let reconciled = try InboxReconcile.reconcile(
                            store: store, sessionID: session.session.id,
                            config: configuration, inbox: inbox)
                        opened.append(reconciled.session)
                    } catch let error as LibraryStoreError {
                        // A session that stopped being writable under us is still
                        // registered; its photos are reconciled on the next open.
                        switch error {
                        case .sessionNotWritable, .sessionFinalized: opened.append(session.session)
                        default: throw error
                        }
                    }
                } catch {
                    failed.append((folder, "\(error)"))
                }
            }
        }
        for record in opened {
            // A listener that does not know this id yet refetches the list: the
            // stream has no separate "the session set changed" case.
            events.publish(.sessionUpdated(id: record.id, rev: record.rev))
        }
        if let first = failed.first {
            throw LibraryClientError.ingestRegistrationFailed(
                folders: failed.map(\.folder), reason: first.reason)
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
    /// than refusing, and its Immich queue is drained by the Mac's own
    /// `ImmichUploader`. Those belong to AppState's context, not to a
    /// mode-agnostic library client.
    ///
    /// The order is fixed by docs/SLICE-3-PLAN.md ("Mac Finalize"): claim the
    /// session (`beginFinalize`) → `refuseStillArriving` (shared with the
    /// server) → the Mac's undecided policy → build the sidecar **from the
    /// store** and write it → `Finalize.runMultiPartial` with the Mac's default
    /// hooks plus `beforeMoves` (`FinalizeQueue.stage`, from the archive names
    /// that run planned) and `allMoved` (`FinalizeQueue.commit`). No sidecar →
    /// store merge: the Mac no longer writes sidecars, and the one-time import
    /// already happened at `openInboxFolder`.
    public func finalize(_ request: LibraryFinalizeRequest) async throws -> LibraryFinalizeOutcome {
        guard let first = request.sessionIDs.first else {
            throw LibraryStoreError.invalidValue("no sessions to finalize")
        }
        throw LibraryClientError.finalizePendingAppState(sessionID: first)
    }

    // MARK: - Live changes

    /// How many changes the stream holds for a consumer that is behind. Past
    /// this, replaying them is pointless — the consumer refetches everything
    /// anyway — so the backlog becomes one `.resync`.
    public static let changeBufferLimit = 256

    public func changes() -> AsyncStream<LibraryChange> {
        // The relay is the only buffer, and it is bounded: the bus calls it
        // synchronously on the publishing thread, so nothing queues upstream of
        // it, and past the limit the backlog collapses to one `.resync`.
        let relay = ChangeRelay(limit: Self.changeBufferLimit)
        let bus = events
        let token = bus.observe { event in relay.push(Self.change(from: event)) }
        return AsyncStream(unfolding: { await relay.next() }, onCancel: {
            bus.removeObserver(token)
            relay.finish()
        })
    }

    // MARK: - Store plumbing

    /// One store connection, closed again on the way out (a `LibraryStore` is not
    /// Sendable, so one call is one connection).
    private func withStore<T>(_ body: (LibraryStore) throws -> T) throws -> T {
        try requireSameRoots()
        let store = try LibraryStore(root: root)
        defer { store.close() }
        return try body(store)
    }

    /// The gate, re-run on every use: a folder that was missing at init (judged
    /// by its deepest existing ancestor) or was replaced since may now resolve
    /// somewhere this mode must not open.
    private func requireSameRoots() throws {
        let roots = try LibraryMode.requireLibraryRoots(inbox: configuration.paths.inbox, mode: mode)
        guard roots.root == root.path, roots.inbox == inbox.path else {
            throw LibraryClientError.refusedRoot(
                path: roots.inbox, reason: "the library folders changed since this client was opened")
        }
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

/// The bounded queue behind `LocalLibraryClient.changes()`.
///
/// The bus pushes and this relay holds at most `limit` changes for a consumer
/// that has not asked for them yet. A consumer further behind than that would
/// refetch everything anyway, so the whole backlog collapses to a single
/// `.resync`: an overflow is reported, never silent. Changes published after it
/// are queued normally — they postdate the refetch the consumer is about to do,
/// and `rev` makes a stale one harmless.
///
/// `AsyncStream(unfolding:)` pulls one element at a time, so only one `next()`
/// is ever suspended; `push`/`finish` resume it directly or queue behind it.
private final class ChangeRelay: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var pending: [LibraryChange] = []
    private var waiter: CheckedContinuation<LibraryChange?, Never>?
    private var finished = false

    init(limit: Int) { self.limit = limit }

    func push(_ change: LibraryChange) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: change)
            return
        }
        pending.append(change)
        if pending.count > limit { pending = [.resync] }
        lock.unlock()
    }

    func finish() {
        lock.lock()
        finished = true
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: nil)
    }

    func next() async -> LibraryChange? {
        if let ready = drain() { return ready }
        if isFinished() { return nil }
        return await withCheckedContinuation { continuation in
            // Locked again here (a synchronous closure): a push between the two
            // checks above and this point must not be lost.
            lock.lock()
            if !pending.isEmpty {
                let change = pending.removeFirst()
                lock.unlock()
                continuation.resume(returning: change)
                return
            }
            if finished {
                lock.unlock()
                continuation.resume(returning: nil)
                return
            }
            waiter = continuation
            lock.unlock()
        }
    }

    /// One queued change, or nil. Synchronous, so the lock never spans an `await`.
    private func drain() -> LibraryChange? {
        lock.lock()
        defer { lock.unlock() }
        return pending.isEmpty ? nil : pending.removeFirst()
    }

    private func isFinished() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }
}
