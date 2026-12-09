import Foundation
import PhotoCullCore

// TestLibraryClient.swift — the app checks' stand-in for `LocalLibraryClient`
// (docs/SLICE-3-PLAN.md, Slice 3b).
//
// The app checks compile every `Sources/PhotoCullApp` source against
// **PhotoCullCore only** (`scripts/lib/check-build.sh`: APP_SOURCES, no Host,
// no HTTP), so they cannot link the real client. This one is store-backed on
// purpose: the checks assert what AppState *sends* (the store's decision rows)
// and what it *receives* (the change stream), which a purely in-memory fake
// could not show.
//
// What it deliberately leaves to the real thing, with the suite that covers it:
//
//   * the mode-gated root gate (a refused library root), the shared
//     `CullEventBus`, `Ingest`'s registration reporting and the Immich queue
//     ownership — `PhotoCullTests --suite LocalLibraryClient`;
//   * the store-authoritative finalize order (claim, still-arriving, staging,
//     commit, recovering) — `PhotoCullTests --suite MacFinalize`.
//
// Here `finalize` runs Core's own `Finalize.runMultiPartial` with the checks'
// hooks and records the result in the store, which is what AppState's
// bookkeeping needs (the consolidation sheet, the ordering and the reload). A
// run that stops after some sessions were finalized reports them next to the
// error, exactly as the real client does — the window's partial-failure path is
// only reachable through that shape.
//
// `TestWriteControl` is the write timing knob: a check that wants to look at the
// window while a batch is in flight holds every `apply` at a known point, and
// can refuse one on demand. Nothing here waits on a timer to make a race happen.

/// An in-process change feed: one `AsyncStream` per subscriber, every published
/// change delivered to all of them. The app checks use it to prove a write that
/// did not come from this window reaches the UI.
final class TestChangeFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [UUID: AsyncStream<LibraryChange>.Continuation] = [:]

    func stream() -> AsyncStream<LibraryChange> {
        let id = UUID()
        return AsyncStream { continuation in
            lock.lock()
            subscribers[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.subscribers.removeValue(forKey: id)
                self.lock.unlock()
            }
        }
    }

    func publish(_ change: LibraryChange) {
        lock.lock()
        let open = Array(subscribers.values)
        lock.unlock()
        for continuation in open { continuation.yield(change) }
    }
}

/// Holds Core's finalize seams. `FinalizeHooks` is a struct of non-`Sendable`
/// closures and `LibraryClient` is `Sendable`; the checks hand it over once and
/// never mutate it while a finalize runs.
final class TestFinalizeHooks: @unchecked Sendable {
    var hooks: FinalizeHooks
    init(_ hooks: FinalizeHooks = FinalizeHooks()) { self.hooks = hooks }
}

/// Deterministic write timing for the race checks: hold every `apply` that
/// arrives until released, and refuse one on demand. Writes are a promise in
/// the app; a check that wants to look at the window while one is in flight
/// needs the client to hold it at a known point rather than guess at timing.
final class TestWriteControl: @unchecked Sendable {
    private let lock = NSLock()
    private var holding = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var refusals = 0
    private var entries = 0

    /// How many writes have reached the client, refused ones included.
    var entered: Int { lock.lock(); defer { lock.unlock() }; return entries }

    /// Hold every write from now on, until `release()`.
    func hold() { lock.lock(); holding = true; lock.unlock() }

    /// Refuse the next write with an error the window shows like any other.
    func refuseNext() { lock.lock(); refusals += 1; lock.unlock() }

    /// Answer every held write, in the order they arrived.
    func release() {
        lock.lock()
        holding = false
        let open = waiting
        waiting = []
        lock.unlock()
        for continuation in open { continuation.resume() }
    }

    /// The client's first act of a write: count it, refuse it when the check
    /// asked for that, else wait while the check holds writes.
    func enter() async throws {
        if takeRefusal() {
            throw NSError(domain: "TestWriteControl", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "the store refused this batch (check)"])
        }
        await withCheckedContinuation { self.park($0) }
    }

    /// Count the write and take the check's one refusal, if it asked for one.
    private func takeRefusal() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        entries += 1
        guard refusals > 0 else { return false }
        refusals -= 1
        return true
    }

    private func park(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        guard holding else { lock.unlock(); continuation.resume(); return }
        waiting.append(continuation)
        lock.unlock()
    }
}

struct TestLibraryClient: LibraryClient {
    let configuration: PCConfig
    let mode: LibraryMode = .real
    /// Core's own finalize seams (`boundary`, `trash`), so a check can hold the
    /// native work at a known point and never touch the owner's macOS Trash.
    let hookBox: TestFinalizeHooks
    /// Holds/refuses writes on request, so the write races are deterministic.
    let control: TestWriteControl
    init(configuration: PCConfig, hooks: FinalizeHooks = FinalizeHooks(),
         control: TestWriteControl = TestWriteControl()) {
        self.configuration = configuration
        self.hookBox = TestFinalizeHooks(hooks)
        self.control = control
    }
    init(configuration: PCConfig, hookBox: TestFinalizeHooks,
         control: TestWriteControl = TestWriteControl()) {
        self.configuration = configuration
        self.hookBox = hookBox
        self.control = control
    }
    /// What a finalize must still match, exactly as the real client refuses a
    /// session that changed while the sheet was open.
    let feed = TestChangeFeed()

    private var root: URL { LibraryMode.uploaderRoot(forInbox: configuration.paths.inbox) }
    private var inbox: URL {
        URL(fileURLWithPath: PCConfig.expandHome(configuration.paths.inbox))
    }

    // MARK: - Sessions

    func sessions() async throws -> [LibrarySessionSummary] {
        try withStore { store in
            try InboxReconcile.syncInbox(store: store, config: configuration, inbox: inbox)
            let counts = try store.cullCounts()
            let progress = try store.uploadProgress()
            var isDirectory: ObjCBool = false
            return try store.sessions()
                .filter { $0.status == .open || $0.status == .recovering }
                .filter { record in
                    // A folder the owner removed is not a session to show.
                    let folder = InboxReconcile.inboxFolder(inbox: inbox,
                                                            folderName: record.folderName)
                    return FileManager.default.fileExists(atPath: folder.path,
                                                          isDirectory: &isDirectory)
                        && isDirectory.boolValue
                }
                .map { record in
                    LibrarySessionSummary(
                        session: record,
                        counts: counts[record.id] ?? SessionCullCounts(total: 0, keep: 0, reject: 0),
                        upload: progress[record.id] ?? SessionUploadProgress(verified: 0, required: 0))
                }
        }
    }

    func session(id: String) async throws -> LibrarySessionSnapshot {
        try withStore { store in
            guard let record = try store.session(id: id) else {
                throw LibraryStoreError.sessionNotFound(id)
            }
            guard record.status != .finalized else {
                throw LibraryStoreError.sessionFinalized(id)
            }
            if record.status == .open {
                _ = try? InboxReconcile.reconcile(store: store, sessionID: id,
                                                  config: configuration, inbox: inbox)
            }
            return try snapshot(store, id: id)
        }
    }

    func apply(changes: [PhotoCullCore.SessionChange],
               sessionID: String) async throws -> LibrarySessionSnapshot {
        try await control.enter()
        let snapshot = try withStore { store in
            guard let record = try store.session(id: sessionID) else {
                throw LibraryStoreError.sessionNotFound(sessionID)
            }
            guard record.status.acceptsWrites else { throw LibraryStoreError.sessionNotWritable(
                id: record.id, status: record.status) }
            let updated = try store.applyChanges(sessionID: sessionID, changes: changes)
            return try self.snapshot(store, id: updated.id)
        }
        feed.publish(.sessionChanged(id: snapshot.session.id, rev: snapshot.session.rev))
        return snapshot
    }

    func image(sessionID: String, stem: String,
               variant: LibraryImageVariant) async throws -> LibraryImageAsset {
        try withStore { store in
            guard let detail = try store.detail(sessionID: sessionID) else {
                throw LibraryStoreError.sessionNotFound(sessionID)
            }
            let folder = InboxReconcile.inboxFolder(inbox: inbox,
                                                    folderName: detail.session.folderName)
            guard let photo = detail.photos.first(where: { $0.stem == stem.uppercased() }) else {
                throw LibraryClientError.unknownPhoto(sessionID: sessionID, stem: stem)
            }
            if let asset = Self.asset(photo, variant: variant, folder: folder) { return asset }
            throw LibraryClientError.imageUnavailable(sessionID: sessionID, stem: stem,
                                                      variant: variant)
        }
    }

    func ingest(source: URL?,
                progress: @escaping @Sendable (IngestProgress) -> Void) async throws -> IngestResult {
        let result = try Ingest.run(cfg: configuration, source: source, onProgress: progress)
        let opened = try withStore { store -> [SessionRecord] in
            var opened: [SessionRecord] = []
            for folder in result.folders {
                guard let session = try? store.openInboxFolder(folder, inbox: inbox) else { continue }
                _ = try? InboxReconcile.reconcile(store: store, sessionID: session.session.id,
                                                  config: configuration, inbox: inbox)
                opened.append(session.session)
            }
            return opened
        }
        for record in opened { feed.publish(.sessionChanged(id: record.id, rev: record.rev)) }
        return result
    }

    // MARK: - Finalize

    func finalizeSummary(sessionIDs: [String]) async throws -> [LibraryFinalizeSummary] {
        try withStore { store in
            try sessionIDs.map { id in
                guard let record = try store.session(id: id) else {
                    throw LibraryStoreError.sessionNotFound(id)
                }
                let folder = InboxReconcile.inboxFolder(inbox: inbox,
                                                        folderName: record.folderName)
                let summary = try FinalizeStorePolicy.summary(
                    cfg: configuration, date: record.folderName, store: store,
                    sessionID: id, folder: folder)
                return LibraryFinalizeSummary(session: record, stats: summary.stats,
                                              consent: summary.consent)
            }
        }
    }

    func finalize(_ request: LibraryFinalizeRequest) async throws -> LibraryFinalizeOutcome {
        guard !request.sessionIDs.isEmpty else {
            throw LibraryStoreError.invalidValue("no sessions to finalize")
        }
        let dates = try withStore { store in
            try request.sessionIDs.map { id -> String in
                guard let record = try store.session(id: id) else {
                    throw LibraryStoreError.sessionNotFound(id)
                }
                return record.folderName
            }
        }
        var runHooks = hookBox.hooks
        let existing = runHooks.prepare
        let expectations = request.expectations
        runHooks.prepare = { preparation in
            if let expected = expectations[preparation.date], !expected.matches(preparation) {
                throw FinalizeSafetyError("Session \(preparation.date) changed since Finalize "
                    + "was opened; please review and confirm again.")
            }
            try existing?(preparation)
        }
        // What the real client does first: claim each session, then write the
        // sidecar Finalize reads **from the store**, so the moves act on the
        // window's decisions rather than on a stale file.
        for (id, date) in zip(request.sessionIDs, dates) {
            _ = try? withStore { store in try store.beginFinalize(sessionID: id) }
            do {
                try withStore { store in
                    let folder = InboxReconcile.inboxFolder(inbox: inbox, folderName: date)
                    try ServerFinalize.writeSidecar(
                        try FinalizeStorePolicy.sidecar(store: store, sessionID: id, folder: folder),
                        cfg: configuration, date: date)
                }
            } catch {
                reopen([id])
                throw LibraryClientError.finalizeRefused(sessionID: id,
                                                        reason: "\(error.localizedDescription)")
            }
        }
        do {
            let (result, error) = try Finalize.runMultiPartial(
                cfg: configuration, dates: dates, dump: request.exportJPGs,
                cropMode: request.cropMode, hooks: runHooks)
            if let error {
                // What the real client does: a run that stopped after some
                // sessions were already finalized reports them next to the
                // error, because their moves happened. Only a first-session
                // failure (nothing moved) is thrown like a plain refusal.
                let completed = Set(result.completedDates)
                if completed.isEmpty {
                    // A failure that may have moved files holds the session for
                    // the repair its recovery record describes, exactly as the
                    // real client's `markRecovering` does: the window then shows
                    // the partial folder instead of pretending nothing happened.
                    for (id, date) in zip(request.sessionIDs, dates) {
                        let held = try? withStore { store in
                            try store.markRecovering(sessionID: id)
                        }
                        if let held {
                            feed.publish(.sessionChanged(id: held.id, rev: held.rev))
                        }
                        logFinalizeFailure(date)
                    }
                    throw LibraryClientError.finalizeFailed(sessionID: request.sessionIDs[0],
                                                           reason: "\(error)")
                }
                var finalized: [SessionRecord] = []
                for (id, date) in zip(request.sessionIDs, dates) where completed.contains(date) {
                    if let record = try? withStore({ store -> SessionRecord in
                        _ = try? store.beginFinalize(sessionID: id)
                        return try store.finalize(sessionID: id)
                    }) {
                        finalized.append(record)
                    }
                }
                for (id, date) in zip(request.sessionIDs, dates) where !completed.contains(date) {
                    let held = try? withStore { store in try store.markRecovering(sessionID: id) }
                    if let held { feed.publish(.sessionChanged(id: held.id, rev: held.rev)) }
                    logFinalizeFailure(date)
                }
                for record in finalized { feed.publish(.sessionFinalized(id: record.id)) }
                return LibraryFinalizeOutcome(result: result, finalized: finalized,
                                              failure: "\(error)")
            }
            let records = try withStore { store -> [SessionRecord] in
                try request.sessionIDs.map { id in
                    _ = try? store.beginFinalize(sessionID: id)
                    return try store.finalize(sessionID: id)
                }
            }
            for record in records { feed.publish(.sessionFinalized(id: record.id)) }
            return LibraryFinalizeOutcome(result: result, finalized: records)
        } catch let error as FinalizeSafetyError where error.lockContention {
            throw LibraryClientError.finalizeRefused(sessionID: request.sessionIDs[0],
                                                    reason: "another Finalize owns the session")
        } catch let error as LibraryClientError {
            throw error
        } catch {
            // A refusal before anything moved: leave the sessions writable.
            reopen(request.sessionIDs)
            throw LibraryClientError.finalizeRefused(sessionID: request.sessionIDs[0],
                                                    reason: "\(error)")
        }
    }

    private func logFinalizeFailure(_ date: String) {}

    func discardSessions(ids: [String]) async throws {
        let discarded = try withStore { store in
            try ids.filter { try store.discardSession(sessionID: $0) }
        }
        for id in discarded { feed.publish(.sessionFinalized(id: id)) }
    }

    func changes() -> AsyncStream<LibraryChange> { feed.stream() }

    // MARK: - Store plumbing

    private func reopen(_ ids: [String]) {
        _ = try? withStore { store in
            for id in ids { _ = try? store.abandonFinalize(sessionID: id) }
        }
    }

    private func withStore<T>(_ body: (LibraryStore) throws -> T) throws -> T {
        let store = try LibraryStore(root: root)
        defer { store.close() }
        return try body(store)
    }

    private func snapshot(_ store: LibraryStore, id: String) throws -> LibrarySessionSnapshot {
        guard let detail = try store.detail(sessionID: id) else {
            throw LibraryStoreError.sessionNotFound(id)
        }
        let folder = InboxReconcile.inboxFolder(inbox: inbox,
                                                folderName: detail.session.folderName)
        var assets: [String: LibraryImageAsset] = [:]
        for photo in detail.photos {
            assets[photo.stem] = Self.asset(photo, variant: .display, folder: folder)
        }
        return LibrarySessionSnapshot(
            session: detail.session,
            photos: detail.photos,
            decisions: detail.decisions,
            counts: try store.cullCounts(sessionID: id),
            upload: try store.uploadProgress(sessionID: id),
            assets: assets.compactMapValues { $0 })
    }

    private static func asset(_ photo: PhotoRecord, variant: LibraryImageVariant,
                              folder: URL) -> LibraryImageAsset? {
        if let name = photo.jpgName, photo.jpgState == .complete {
            return LibraryImageAsset(url: folder.appendingPathComponent(name))
        }
        guard variant == .display, let name = photo.rawName, photo.rawState == .complete else {
            return nil
        }
        return LibraryImageAsset(url: folder.appendingPathComponent(name))
    }
}

extension TestLibraryClient {
    /// The client factory the app checks hand to `AppState`, carrying the hooks
    /// of the check that builds the app.
    static func factory(_ hooks: FinalizeHooks = FinalizeHooks())
        -> (PCConfig) throws -> LibraryClient {
        let box = TestFinalizeHooks(hooks)
        return { cfg in TestLibraryClient(configuration: cfg, hookBox: box) }
    }
}
