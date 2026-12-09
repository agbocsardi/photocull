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

    /// Whether this library has an Immich target right now, so a finalize
    /// stages its keeper rows for the one uploader of this root
    /// (docs/ARCHITECTURE.md §5). Asked at finalize time, because the owner may
    /// configure or clear the target without rebuilding the client.
    private let immichConfigured: @Sendable () -> Bool
    /// Where a decision that is not an error is reported (an edited keeper whose
    /// render fell back, the undecided photos a Mac finalize honours as keep).
    private let log: @Sendable (String) -> Void
    /// Where a reject goes. Nil is the macOS Trash, which is what every Mac run
    /// does; a headless check passes its own sink (`FinalizeHooks.trash`) so it
    /// never moves a file into the owner's Trash. Instance-local by design:
    /// never selected through config or environment.
    private let trash: (@Sendable (URL) throws -> URL?)?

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
                mode: LibraryMode = LibraryMode.current,
                immichConfigured: @escaping @Sendable () -> Bool = { false },
                log: @escaping @Sendable (String) -> Void = { _ in },
                trash: (@Sendable (URL) throws -> URL?)? = nil) throws {
        // One gate for both folders: `PCConfig.validate` asks the same function,
        // so Settings and this client cannot disagree about which database root
        // a config names or whether this mode may open it.
        let roots = try LibraryMode.requireLibraryRoots(inbox: cfg.paths.inbox, mode: mode)
        self.configuration = cfg
        self.mode = mode
        self.events = events
        self.immichConfigured = immichConfigured
        self.log = log
        self.trash = trash
        self.root = URL(fileURLWithPath: roots.root)
        self.inbox = URL(fileURLWithPath: roots.inbox)
    }

    /// The client for a host that already runs the embedded server: it shares
    /// that server's bus, which is what makes a phone edit an event in the Mac
    /// window (docs/SLICE-3-PLAN.md, Wiring). The bus type stays out of the app
    /// shell, which is the point of taking the host.
    public init(cfg: PCConfig, server: CullServerHost,
                mode: LibraryMode = LibraryMode.current,
                immichConfigured: @escaping @Sendable () -> Bool = { false },
                log: @escaping @Sendable (String) -> Void = { _ in },
                trash: (@Sendable (URL) throws -> URL?)? = nil) throws {
        try self.init(cfg: cfg, events: server.events, mode: mode,
                      immichConfigured: immichConfigured, log: log, trash: trash)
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
            var isDirectory: ObjCBool = false
            return try store.sessions()
                // A `finalizing` session is in flight and a `finalized` one is
                // gone: neither is listed (§2.4). `recovering` is listed so the
                // owner can see what needs repair.
                .filter { $0.status == .open || $0.status == .recovering }
                // A session whose folder the owner removed has no photos left to
                // cull: its row is history (an open row is never auto-deleted,
                // because a vanished folder is not the same as an empty one).
                .filter { record in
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
            guard let asset = Self.asset(for: photo, variant: variant, folder: folder) else {
                throw LibraryClientError.imageUnavailable(sessionID: sessionID, stem: stem,
                                                          variant: variant)
            }
            return asset
        }
    }

    /// Where one photo's bytes are: the verified JPG when there is one, else -
    /// for `.display` - the RAW (ImageIO decodes its embedded JPEG). A stem with
    /// neither is absent, never guessed.
    private static func asset(for photo: PhotoRecord, variant: LibraryImageVariant,
                              folder: URL) -> LibraryImageAsset? {
        if let name = photo.jpgName, photo.jpgState == .complete {
            let url = folder.appendingPathComponent(name)
            return LibraryImageAsset(url: url, etag: etag(photo.jpgSHA256, url))
        }
        guard variant == .display, let name = photo.rawName, photo.rawState == .complete else {
            return nil
        }
        let url = folder.appendingPathComponent(name)
        return LibraryImageAsset(url: url, etag: etag(photo.rawSHA256, url))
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

    /// The Mac's Finalize, on the store (docs/SLICE-3-PLAN.md "Mac Finalize").
    ///
    /// It stays the Mac's Finalize: keeper JPGs go to `dump/` when the owner
    /// asked for exports, rejects go to the macOS Trash, a colliding archive
    /// name is suffixed instead of refused, an edited RAW-backed keeper is
    /// archived as its render, and an undecided photo is a keep. Only the queue
    /// and the session state come from the store, in this order per session:
    ///
    /// 1. `beginFinalize` claims it: from that instant every edit and upload is
    ///    refused, so nothing can arrive between the checks below and the moves.
    /// 2. `FinalizeStorePolicy.stillArriving` - the server's declared-file check,
    ///    shared with `CoreFinalizer` - runs right after the claim.
    /// 3. The undecided count is reported, never a refusal (the Mac keeps them).
    /// 4. The sidecar Finalize reads is built **from the store** and written: it
    ///    is a write-through of the store's state, never a source (the one-time
    ///    legacy import happened at `openInboxFolder`).
    /// 5. `Finalize.run` moves the files with the Mac's default hooks plus
    ///    `beforeMoves` - `FinalizeQueue.stage`, from the archive names that run
    ///    planned - and `allMoved` - `FinalizeQueue.commit`, which marks the
    ///    session `finalized` and its staged rows `pending` in one transaction.
    /// 6. A refusal that moved nothing calls `abandonFinalize`; a failure that
    ///    may have moved files calls `markRecovering`.
    ///
    /// Several sessions run in order and partially: a later one failing keeps
    /// the ones already finalized, which `LibraryFinalizeOutcome.failure`
    /// reports. Only a failure of the first session is thrown.
    public func finalize(_ request: LibraryFinalizeRequest) async throws -> LibraryFinalizeOutcome {
        guard !request.sessionIDs.isEmpty else {
            throw LibraryStoreError.invalidValue("no sessions to finalize")
        }
        // Blocking file and database work for minutes: its own system thread.
        return try await Self.runBlocking { try self.runFinalize(request) }
    }

    public func finalizeSummary(sessionIDs: [String]) async throws -> [LibraryFinalizeSummary] {
        try await Self.runBlocking { try self.runFinalizeSummary(sessionIDs) }
    }

    public func discardSessions(ids: [String]) async throws {
        let discarded = try withStore { store in
            try ids.filter { try store.discardSession(sessionID: $0) }
        }
        // The row is gone, so a listener treats it like a finalized session: no
        // folder, no photos, nothing to show.
        for id in discarded { events.publish(.sessionFinalized(id: id)) }
    }

    private func runFinalizeSummary(_ ids: [String]) throws -> [LibraryFinalizeSummary] {
        try withStore { store in
            try ids.map { id in
                guard let record = try store.session(id: id) else {
                    throw LibraryStoreError.sessionNotFound(id)
                }
                guard record.status != .finalized else {
                    throw LibraryStoreError.sessionFinalized(id)
                }
                let folder = InboxReconcile.inboxFolder(inbox: inbox, folderName: record.folderName)
                let summary = try FinalizeStorePolicy.summary(
                    cfg: configuration, date: record.folderName, store: store,
                    sessionID: id, folder: folder)
                return LibraryFinalizeSummary(session: record, stats: summary.stats,
                                              consent: summary.consent)
            }
        }
    }

    private func runFinalize(_ request: LibraryFinalizeRequest) throws -> LibraryFinalizeOutcome {
        try requireSameRoots()
        let store = try LibraryStore(root: root)
        defer { store.close() }

        // The dump export of a multi-session run lands in one folder named after
        // the run, exactly as `Finalize.runMultiPartial` names it.
        var dumpFolder = URL(fileURLWithPath: PCConfig.expandHome(configuration.paths.dump))
        var total = FinalizeResult(sessions: 0, archived: 0, trashed: 0, dumped: 0, cropped: 0,
                                   dumpFolder: "")
        var finalized: [SessionRecord] = []
        var failure: Error?
        let dates = try request.sessionIDs.map { id -> String in
            guard let record = try store.session(id: id) else {
                throw LibraryStoreError.sessionNotFound(id)
            }
            return record.folderName
        }
        if request.exportJPGs, !dates.isEmpty {
            dumpFolder = dumpFolder.appendingPathComponent(Finalize.dumpFolderName(dates: dates))
        }
        total.dumpFolder = dumpFolder.path

        for (id, date) in zip(request.sessionIDs, dates) {
            do {
                let result = try finalizeOne(store: store, sessionID: id, date: date,
                                             request: request,
                                             dumpOverride: request.exportJPGs ? dumpFolder : nil,
                                             finalized: &finalized)
                total.sessions += result.sessions; total.archived += result.archived
                total.trashed += result.trashed; total.dumped += result.dumped
                total.cropped += result.cropped
                total.retainedFolders += result.retainedFolders
                total.archivedEdits += result.archivedEdits
                total.editFallbacks += result.editFallbacks
                total.archivedNames.merge(result.archivedNames) { _, new in new }
                total.completedDates.append(date)
            } catch {
                failure = error
                break
            }
        }
        // A refusal of the first session (nothing moved) is an error like it has
        // always been; a later one is reported next to what did finalize.
        if finalized.isEmpty, let failure { throw failure }
        return LibraryFinalizeOutcome(result: total, finalized: finalized,
                                      failure: failure?.localizedDescription)
    }

    /// One session of the run above. Throws for a refusal (nothing moved, the
    /// session is writable again) or a failure (possibly moved, held for repair).
    private func finalizeOne(store: LibraryStore, sessionID: String, date: String,
                             request: LibraryFinalizeRequest, dumpOverride: URL?,
                             finalized: inout [SessionRecord]) throws -> FinalizeResult {
        let folder = InboxReconcile.inboxFolder(inbox: inbox, folderName: date)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw LibraryClientError.sessionFolderMissing(sessionID: sessionID)
        }
        // A `recovering` session resumes only once its interrupted moves really
        // are repaired; it is `finalizing` from there on, so it is not claimed
        // twice.
        let resumed = try resumeRepairedSession(store, sessionID: sessionID, date: date)
        if !resumed { try claim(store, sessionID: sessionID) }

        // Nothing can arrive between these checks and the moves: the session is
        // claimed, so every write is refused from here.
        let arriving: Int
        do {
            arriving = try FinalizeStorePolicy.stillArriving(store: store, sessionID: sessionID)
        } catch {
            reopen(store, sessionID: sessionID, resumed: resumed)
            throw LibraryClientError.finalizeRefused(
                sessionID: sessionID,
                reason: "Cannot read session \(date)'s files: \(error.localizedDescription)")
        }
        guard arriving == 0 else {
            reopen(store, sessionID: sessionID, resumed: resumed)
            throw LibraryClientError.finalizeRefused(
                sessionID: sessionID,
                reason: FinalizeStorePolicy.stillArrivingMessage(sessionID: date, count: arriving))
        }
        // The Mac keeps an undecided photo: silence would hide what the owner is
        // about to archive, so the count is said out loud (never a refusal).
        if let counts = try? store.cullCounts(sessionID: sessionID), counts.undecided > 0 {
            log("\(date): \(counts.undecided) undecided photo(s) archived as keep")
        }

        // What Finalize moves is the store's state, written through as the
        // sidecar Finalize reads (never merged back).
        do {
            try ServerFinalize.writeSidecar(
                try FinalizeStorePolicy.sidecar(store: store, sessionID: sessionID, folder: folder),
                cfg: configuration, date: date)
        } catch {
            reopen(store, sessionID: sessionID, resumed: resumed)
            throw LibraryClientError.finalizeRefused(
                sessionID: sessionID,
                reason: "Cannot prepare session \(date): \(error.localizedDescription)")
        }

        // Set once the session lock is held and this run's queue rows are staged:
        // from that point a failure may have moved a file.
        var movesMayHaveStarted = false
        var committed: SessionRecord?
        let expected = request.expectations[date]
        do {
            let result = try Finalize.run(
                cfg: configuration, date: date, dump: request.exportJPGs,
                cropMode: request.cropMode, dumpOverride: dumpOverride,
                hooks: FinalizeHooks(
                    trash: trash,
                    prepare: { preparation in
                        // The owner reviewed a particular set of decisions, files
                        // and edits: refuse instead of archiving something else.
                        guard let expected else { return }
                        guard expected.matches(preparation) else {
                            throw FinalizeSafetyError(
                                "Session \(date) changed since Finalize was opened; "
                                + "please review and confirm again.")
                        }
                    },
                    beforeMoves: { preparation in
                        if immichConfigured() {
                            try FinalizeQueue.stage(store: store, sessionID: sessionID,
                                                    preparation: preparation)
                        }
                        movesMayHaveStarted = true
                    },
                    allMoved: {
                        committed = try FinalizeQueue.commit(store: store, sessionID: sessionID)
                    },
                    log: { message in log("\(date): \(message)") }))
            guard let record = committed else {
                throw LibraryClientError.finalizeRefused(
                    sessionID: sessionID,
                    reason: "Finalize of \(date) moved every photo but was not recorded")
            }
            finalized.append(record)
            // Derived data only: the archive is the keepers' only copy.
            FinalizeQueue.dropDerivedData(cfg: configuration, date: date)
            events.publish(.sessionFinalized(id: record.id))
            if let counts = try? store.immichQueueCounts(), counts.pending > 0 {
                events.publish(.immichUpdated(pending: counts.pending, failed: counts.failed))
            }
            return result
        } catch let error as FinalizeSafetyError where error.lockContention {
            // Another Finalize (or a save) holds the folder: nothing moved.
            reopen(store, sessionID: sessionID, resumed: resumed)
            throw LibraryClientError.finalizeRefused(
                sessionID: sessionID,
                reason: "Another Finalize owns session \(date); try again")
        } catch {
            if !movesMayHaveStarted, !ServerFinalize.interrupted(cfg: configuration, date: date) {
                // Every refusal is decided under the session lock before a
                // destination exists, so the session is writable again.
                reopen(store, sessionID: sessionID, resumed: resumed)
                if error is FinalizeSafetyError {
                    throw LibraryClientError.finalizeRefused(
                        sessionID: sessionID, reason: error.localizedDescription)
                }
                throw LibraryClientError.finalizeRefused(
                    sessionID: sessionID,
                    reason: "Finalize of \(date) failed: \(error.localizedDescription)")
            }
            // It may have stopped between two moves: hold the session for the
            // repair its recovery record describes.
            markRecovering(store, sessionID: sessionID)
            throw LibraryClientError.finalizeFailed(
                sessionID: sessionID,
                reason: "Finalize of \(date) stopped after moving files: \(error.localizedDescription). "
                    + "Inspect \(folder.path)/\(ServerFinalize.recoveryRecordName) and its "
                    + ".photocull-claims-* folder, repair the moves they describe, then finalize again.")
        }
    }

    /// `recovering` -> `finalizing` for a session a crash left behind, or no-op
    /// for any other status. Throws when the repair it asks for is not done:
    /// `Finalize.run` has no resume of its own and would only fail again.
    private func resumeRepairedSession(_ store: LibraryStore, sessionID: String,
                                       date: String) throws -> Bool {
        guard let current = try? store.session(id: sessionID), current.status == .recovering else {
            return false
        }
        guard !ServerFinalize.interrupted(cfg: configuration, date: date) else {
            throw LibraryClientError.finalizeRefused(
                sessionID: sessionID,
                reason: "Session \(date) is recovering from an interrupted finalize. Inspect "
                    + "its \(ServerFinalize.recoveryRecordName) and .photocull-claims-* folder, "
                    + "repair the moves they describe, then finalize again.")
        }
        try store.resumeFinalize(sessionID: sessionID)
        return true
    }

    /// `open` -> `finalizing`.
    private func claim(_ store: LibraryStore, sessionID: String) throws {
        do {
            try store.beginFinalize(sessionID: sessionID)
        } catch let LibraryStoreError.invalidTransition(id, from, _) {
            throw from == .finalized
                ? LibraryStoreError.sessionFinalized(id)
                : LibraryClientError.finalizeRefused(
                    sessionID: sessionID,
                    reason: "Session \(id) is \(from.rawValue); retry when it settles.")
        }
    }

    /// A refusal that moved nothing makes the session writable again. A resumed
    /// one may already have moved files in its interrupted run and its staged
    /// rows describe them: it goes back to `recovering`, never to `open`.
    private func reopen(_ store: LibraryStore, sessionID: String, resumed: Bool) {
        if resumed {
            markRecovering(store, sessionID: sessionID)
            return
        }
        do {
            try store.abandonFinalize(sessionID: sessionID)
        } catch {
            log("finalize: could not reopen \(sessionID) after a refusal: \(error.localizedDescription)")
        }
    }

    private func markRecovering(_ store: LibraryStore, sessionID: String) {
        do {
            try store.markRecovering(sessionID: sessionID)
        } catch {
            log("finalize: could not mark \(sessionID) recovering: \(error.localizedDescription)")
        }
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
        let folder = InboxReconcile.inboxFolder(inbox: inbox, folderName: detail.session.folderName)
        var assets: [String: LibraryImageAsset] = [:]
        for photo in detail.photos {
            assets[photo.stem] = Self.asset(for: photo, variant: .display, folder: folder)
        }
        return LibrarySessionSnapshot(
            session: detail.session,
            photos: detail.photos,
            decisions: detail.decisions,
            counts: try store.cullCounts(sessionID: id),
            upload: try store.uploadProgress(sessionID: id),
            assets: assets.compactMapValues { $0 })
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
