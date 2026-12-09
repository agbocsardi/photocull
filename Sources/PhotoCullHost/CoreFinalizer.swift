import Foundation
import PhotoCullCore
import PhotoCullImmich
import PhotoCullServer

// CoreFinalizer.swift — the `/api/sessions/{id}/finalize` side of a host that
// owns the photos (docs/REMOTE-CULL.md §8). Only photocull-serve installs it;
// the Mac app's embedded API has no finalize route, so it answers 404.
//
// The route is addressed by session id and the store owns the transition
// (docs/ARCHITECTURE.md §2.4): `open` → `finalizing` before any file moves, so
// edits and uploads are refused from that instant, then `finalized` once the
// files are gone. The store is the API's authority for the culling state, while
// Finalize's own machinery still reads `.photocull.json`, and the Mac keeps
// writing that sidecar after the one-time import. So the route merges the two
// per field (last writer wins) before it counts or moves anything: a sidecar
// field stamped after the store's is pushed into the store first, then only
// store-newer fields are written back into the sidecar, and no stamp is ever
// lowered. Nothing either writer recorded is lost, even by a refusal.
//
// A refusal that moved nothing returns the session to `open`; a failure that may
// have moved files marks it `recovering` (the crash-recovery guard), and a
// `recovering` session resumes only once that repair is really done.
//
// When an Immich target is configured (§5) the transaction that marks the
// session `finalized` also writes its keepers into `immich_queue`, so the host's
// one `ImmichUploader` has durable work the moment the finalize is recorded.
// Those rows are built from the store and the session's archive folder
// (`FinalizeCommit`), never from a list held in memory, so a finalize whose moves
// finished but whose commit did not can still be completed: this route finishes
// such a session from that same state instead of answering 404 for it.
//
// Blocking file and database I/O throughout: the server awaits it from its own
// tasks.

public struct CoreFinalizer: SessionFinalizer {
    public let cfg: PCConfig
    /// True when an Immich target is configured (§5): the keepers this finalize
    /// archives are written to `immich_queue` in the same transaction that marks
    /// the session `finalized`. Without a target nothing is queued.
    private let immichConfigured: Bool
    /// Live-sync notifications (§3.1); nil in a host without one.
    private let events: CullEventBus?
    /// Where a skipped queue entry or archive-edit fallback is reported. Renders
    /// are derived data, so a failure is logged and the finalize goes on (§8).
    private let log: @Sendable (String) -> Void
    /// Test seam, run once every file has moved and before the transaction that
    /// records the finalize: throwing here is exactly the state a process death
    /// or a refused commit leaves (the archive is complete, the session is not
    /// finalized), which the startup settlement and a retried finalize must
    /// complete. It runs before the queue rows are built, so a suite can also
    /// take an archived file away to prove they do not depend on reading the
    /// archive. A production host never sets it.
    private let beforeCommit: (@Sendable () throws -> Void)?

    public init(cfg: PCConfig, immichConfigured: Bool = false,
                events: CullEventBus? = nil,
                log: @escaping @Sendable (String) -> Void = { _ in },
                beforeCommit: (@Sendable () throws -> Void)? = nil) {
        self.cfg = cfg
        self.immichConfigured = immichConfigured
        self.events = events
        self.log = log
        self.beforeCommit = beforeCommit
    }

    /// `<parent of inbox>`: the library root that holds `.photocull/state.db`.
    private var libraryRoot: URL {
        URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.inbox)).deletingLastPathComponent()
    }

    /// The configured inbox: where the session folders themselves live.
    private var inbox: URL {
        URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.inbox))
    }

    public func finalize(sessionID: String) async throws -> SessionSummary {
        let store: LibraryStore
        do {
            store = try LibraryStore(root: libraryRoot)
        } catch {
            throw CullBackendError.scrubbedFailure("cannot open the library store: \(error.localizedDescription)",
                                                   cfg: cfg)
        }
        defer { store.close() }

        // Same set of sessions every other route serves; anything else is a 404.
        let record = try sessionRecord(store, sessionID: sessionID)
        // The sidecar/Finalize layout still keys on the folder name, so that is
        // the "date" every step below spells (archive/<folder>, trash/<folder>).
        let date = record.folderName
        let folder = InboxReconcile.inboxFolder(inbox: inbox, folderName: date)

        // Every file moved and only the commit is missing: Finalize removed the
        // session folder after its last move, so a `finalizing` (the process
        // died) or `recovering` (the commit was refused) session with no inbox
        // folder but a real `archive/<folder>/` is finished here from durable
        // state — the store's rows plus that archive — rather than left as a
        // 404 that can never settle (§2.4 step 4). A further call is that 404,
        // like any other session the folder of which is gone.
        if record.status == .finalizing || record.status == .recovering,
           FinalizeCommit.everyFileMoved(cfg: cfg, folderName: date) {
            return try completeMovedFinalize(store, sessionID: sessionID, date: date)
        }
        // A session whose folder went away for any other reason has nothing to
        // move, which is what this route has always answered.
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw CullBackendError.notFound("session \(sessionID) has no inbox folder")
        }

        // A `recovering` session resumes only once its interrupted moves really
        // are repaired (`resumeRepairedSession`); it is `finalizing` from there
        // on, so it must not be claimed a second time.
        let resumed = try resumeRepairedSession(store, sessionID: sessionID, date: date)

        // The Mac may have written `.photocull.json` after the store last heard
        // from it: merge first, so a field the sidecar stamped later is applied
        // to the store under the store's own LWW rules before anything is
        // counted or moved (`mergeSidecar`). A resumed session is already
        // `finalizing` and refuses that push; its newer fields stay in the
        // sidecar, which is what Finalize moves on.
        let merged = try mergeSidecar(store, sessionID: sessionID, folder: folder)

        // §2.4 step 1: claim the session. Only an `open` one can be finalized, so
        // this is also the guard that keeps a second finalize (and every edit or
        // upload) out while the files move.
        if !resumed { try claim(store, sessionID: sessionID) }

        // §2.4/§3.2: every file a v2 upload declared must have landed before
        // the session can be archived. A preview lets a photo be decided while
        // its original is still missing or partial, and the readiness check
        // inside `run` reads the legacy sidecar rather than the store's v2
        // declarations — so finalizing here would archive a subset and leave
        // the upload answered 410 forever: the original would never reach the
        // archive. Runs after the claim and for a resumed session too, before
        // anything moves.
        try refuseStillArriving(store, sessionID: sessionID)

        // §2.4: the store's own undecided count — now the merged one — decides
        // whether there is anything to move. Read after the claim, so no edit
        // can slip in between. The readiness check inside `run` re-checks the
        // sidecar that is written just below, which Finalize reads under its
        // lock, and is the only readiness check a resumed session gets from the
        // sidecar (its store refused the merge, so the sidecar is the merged
        // state); the declared-file check above ran for it as well.
        if merged {
            do {
                if let counts = try store.cullCounts()[sessionID], counts.undecided > 0 {
                    throw CullBackendError.conflict("session \(sessionID) still has \(counts.undecided) "
                        + "undecided photo(s); decide every photo before finalizing")
                }
            } catch let error as CullBackendError {
                reopen(store, sessionID: sessionID)
                throw error
            } catch {
                reopen(store, sessionID: sessionID)
                throw CullBackendError.scrubbedFailure("cannot count session \(sessionID): "
                    + "\(error.localizedDescription)", cfg: cfg)
            }
        }

        // Finalize reads the sidecar, so write the merged state there first
        // (still only fields whose store stamp is at least the sidecar's, so no
        // Mac edit is overwritten and no stamp is lowered), through the same
        // pinned, no-follow folder Finalize will open.
        // The §8 policy runs inside `run`'s `beforeMoves` hook — under the
        // session lock, after every refusal check (locked, undecided,
        // still-arriving, collision) has passed, and before any photo moves.
        // RAW-backed edited keepers are rendered there by Finalize itself.
        //
        // Set by `run`'s `beforeMoves` hook: from that point the session lock is
        // held and every refusal check has passed, so a failure now may have
        // moved a file. An ENOENT before it means the folder (or a source) went
        // away before anything could move.
        var movesMayHaveStarted = false
        let result: ServerFinalizeResult
        do {
            try ServerFinalize.writeSidecar(
                try sidecarFromStore(store, sessionID: sessionID, folder: folder),
                cfg: cfg, date: date)
            result = try ServerFinalize.run(
                cfg: cfg,
                date: date,
                beforeMoves: { _, _ in movesMayHaveStarted = true },
                log: log)
        } catch let error as ServerFinalizeRefusal {
            // Every refusal is decided under the session lock before a
            // destination exists, so nothing moved and the session is writable
            // again.
            reopen(store, sessionID: sessionID)
            switch error {
            case .locked(let message):
                throw CullBackendError.locked(message)
            case .stillArriving(let message), .undecided(let message), .collision(let message):
                throw CullBackendError.conflict(message)
            }
        } catch let error as NSError where !movesMayHaveStarted
            && error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            // Nothing could have moved yet, so the session is writable again. A
            // folder that is gone has nothing to finalize; any other vanished
            // file is a plain failure.
            reopen(store, sessionID: sessionID)
            guard FileManager.default.fileExists(atPath: folder.path) else {
                throw CullBackendError.notFound("unknown session \(sessionID)")
            }
            throw CullBackendError.scrubbedFailure("finalize \(date) failed: \(error.localizedDescription)",
                                                   cfg: cfg)
        } catch {
            // Any other failure — including an ENOENT after the moves started —
            // may have stopped between two moves: the recovery record and claims
            // folder Finalize leaves behind say so. Only then is the session
            // held in `recovering`; a failure that moved nothing reopens it
            // instead of asking for a repair nobody needs.
            if ServerFinalize.interrupted(cfg: cfg, date: date) {
                markRecovering(store, sessionID: sessionID)
            } else {
                reopen(store, sessionID: sessionID)
            }
            if let error = error as? SyncError {
                throw CullBackendError.scrubbedFailure(error.description, cfg: cfg)
            }
            if let error = error as? FinalizeSafetyError {
                throw CullBackendError.scrubbedFailure(error.message, cfg: cfg)
            }
            throw CullBackendError.scrubbedFailure("finalize \(date) failed: \(error.localizedDescription)",
                                                   cfg: cfg)
        }

        // Every file moved: commit the final row before anything derived is
        // dropped, so a failure here leaves a `finalizing` session that still
        // knows its folder rather than one that looks open again.
        //
        // §2.4 step 4: the keeper rows of `immich_queue` are written by this same
        // transaction, built from the store and this session's archive folder;
        // see `FinalizeCommit` for why they are never a list held in memory.
        let finalized: SessionRecord
        do {
            try beforeCommit?()
            let entries = immichConfigured
                ? try FinalizeCommit.keeperEntries(store: store, sessionID: sessionID)
                : []
            finalized = try FinalizeCommit.commit(store: store, sessionID: sessionID,
                                                  entries: entries)
        } catch {
            markRecovering(store, sessionID: sessionID)
            throw CullBackendError.scrubbedFailure(
                "finalize \(date) moved every photo but could not be recorded: "
                + "\(error.localizedDescription)", cfg: cfg)
        }

        // The photos are gone from the inbox and the durable §7 marker is
        // already written: `ServerFinalize` records it as soon as the last photo
        // has moved, before the session folder and its sidecar are removed.
        FinalizeCommit.dropDerivedData(cfg: cfg, date: date)
        // §3.1: the session is out of every list now, and the uploader has fresh
        // rows to drain.
        events?.publish(.sessionFinalized(id: finalized.id))
        if let counts = try? store.immichQueueCounts(), counts.pending > 0 {
            events?.publish(.immichUpdated(pending: counts.pending, failed: counts.failed))
        }
        return SessionSummary(id: finalized.id, date: date,
                              status: finalized.status.rawValue, rev: finalized.rev,
                              total: result.total, keep: result.keep,
                              reject: result.reject, undecided: 0)
    }

    /// Finishes a session whose files all moved but whose commit never ran: the
    /// same commit the normal path makes, from the same durable state (§2.4 step
    /// 4). The counts come from the store, because Finalize's own run is over.
    private func completeMovedFinalize(_ store: LibraryStore, sessionID: String,
                                       date: String) throws -> SessionSummary {
        let finalized: SessionRecord
        do {
            finalized = try FinalizeCommit.commit(store: store, sessionID: sessionID,
                                                  immichConfigured: immichConfigured)
        } catch {
            throw CullBackendError.scrubbedFailure(
                "session \(sessionID) moved every photo but its finalize could not be recorded: "
                + "\(error.localizedDescription)", cfg: cfg)
        }
        FinalizeCommit.dropDerivedData(cfg: cfg, date: date)
        events?.publish(.sessionFinalized(id: finalized.id))
        if let counts = try? store.immichQueueCounts(), counts.pending > 0 {
            events?.publish(.immichUpdated(pending: counts.pending, failed: counts.failed))
        }
        let culled = (try? store.cullCounts()[sessionID])
            ?? SessionCullCounts(total: 0, keep: 0, reject: 0)
        return SessionSummary(id: finalized.id, date: date,
                              status: finalized.status.rawValue, rev: finalized.rev,
                              total: culled.total, keep: culled.keep,
                              reject: culled.reject, undecided: 0)
    }

    /// `recovering` → `finalizing` for a session a crash left behind, or no-op
    /// for any other status. Returns true when it resumed.
    ///
    /// Resume only when `ServerFinalize.interrupted` is false, because `run` has
    /// no resume of its own: it refuses a folder that still holds the recovery
    /// record or a claims folder. Resuming before the repair would only fail
    /// again, so the route says what to repair and leaves the session
    /// `recovering` (writes stay refused, nothing is guessed about files that
    /// may have moved).
    private func resumeRepairedSession(_ store: LibraryStore, sessionID: String,
                                       date: String) throws -> Bool {
        guard let current = try? store.session(id: sessionID), current.status == .recovering else {
            return false
        }
        guard !ServerFinalize.interrupted(cfg: cfg, date: date) else {
            throw CullBackendError.conflict(
                "session \(sessionID) is recovering from an interrupted finalize: Finalize "
                + "cannot resume it by itself. Inspect inbox/\(date)/"
                + "\(ServerFinalize.recoveryRecordName) and its .photocull-claims-* folder, "
                + "repair the moves they describe, then finalize again.")
        }
        do {
            try store.resumeFinalize(sessionID: sessionID)
        } catch let error as LibraryStoreError {
            throw Self.backendError(error, cfg: cfg)
        } catch {
            throw CullBackendError.scrubbedFailure("cannot resume session \(sessionID): "
                + "\(error.localizedDescription)", cfg: cfg)
        }
        return true
    }

    /// `open` → `finalizing`, mapped onto the route's status codes: a session
    /// that is already finalizing is a retryable 409, a finalized one is gone.
    private func claim(_ store: LibraryStore, sessionID: String) throws {
        do {
            try store.beginFinalize(sessionID: sessionID)
        } catch let LibraryStoreError.invalidTransition(id, from, _) {
            throw from == .finalized
                ? CullBackendError.gone("session \(id) is finalized")
                : CullBackendError.locked("session is \(from.rawValue); retry later")
        } catch let error as LibraryStoreError {
            throw Self.backendError(error, cfg: cfg)
        } catch {
            throw CullBackendError.scrubbedFailure("cannot claim session \(sessionID): "
                + "\(error.localizedDescription)", cfg: cfg)
        }
    }

    /// Returns a session whose finalize was refused before it moved anything.
    /// Best effort: the refusal is the answer the caller gets, and a session
    /// left `finalizing` is reported as such by every later request.
    private func reopen(_ store: LibraryStore, sessionID: String) {
        do {
            try store.abandonFinalize(sessionID: sessionID)
        } catch {
            log("finalize: could not reopen \(sessionID) after a refusal: \(error.localizedDescription)")
        }
    }

    /// Refuses a session whose declared files are not all `complete`, the
    /// store's equivalent of the legacy manifest's still-arriving check (§3.2):
    /// a declared slot (`*_name` set) that is `missing` or `partial` is an
    /// upload in flight, and moving the session now would strand it.
    private func refuseStillArriving(_ store: LibraryStore, sessionID: String) throws {
        let rows: [PhotoRecord]
        let rejected: Set<String>
        do {
            rows = try store.photos(sessionID: sessionID)
            rejected = Set(try store.decisions(sessionID: sessionID)
                .filter { $0.decision == .reject }.map(\.stem))
        } catch {
            reopen(store, sessionID: sessionID)
            throw CullBackendError.scrubbedFailure("cannot read session \(sessionID)'s files: "
                + "\(error.localizedDescription)", cfg: cfg)
        }
        // A rejected photo's RAW is never sent (the client skips it, §4.2), so
        // it is not waited for; the legacy readiness check excuses it the same way.
        let arriving = rows.reduce(0) { count, row in
            count + (row.jpgName != nil && row.jpgState != .complete ? 1 : 0)
                + (row.rawName != nil && row.rawState != .complete
                   && !rejected.contains(row.stem) ? 1 : 0)
        }
        guard arriving == 0 else {
            reopen(store, sessionID: sessionID)
            throw CullBackendError.conflict("session \(sessionID) has \(arriving) file(s) "
                + "still arriving; finish the upload before finalizing")
        }
    }

    /// Holds a session whose finalize may have moved files: every write is
    /// refused until the repair completes (docs/ARCHITECTURE.md §2.4 step 3).
    private func markRecovering(_ store: LibraryStore, sessionID: String) {
        do {
            try store.markRecovering(sessionID: sessionID)
        } catch {
            log("finalize: could not mark \(sessionID) recovering: \(error.localizedDescription)")
        }
    }

    /// The store's record and its decision rows, or a 404.
    private func detail(_ store: LibraryStore, sessionID: String) throws -> LibrarySessionDetail {
        do {
            guard let found = try store.detail(sessionID: sessionID) else {
                throw CullBackendError.notFound("unknown session \(sessionID)")
            }
            return found
        } catch let error as CullBackendError {
            throw error
        } catch {
            throw CullBackendError.scrubbedFailure("cannot read session \(sessionID): "
                + "\(error.localizedDescription)", cfg: cfg)
        }
    }

    /// One store stamp per field, 0 when the store never stamped it.
    private static func storeStamp(_ row: DecisionRecord?, _ field: SessionField) -> Int64 {
        guard let row else { return 0 }
        switch field {
        case .decision: return row.decisionAt
        case .rotation: return row.rotationAt
        case .crop: return row.cropAt
        case .tilt: return row.tiltAt
        }
    }

    /// Pushes every sidecar field stamped after the store's into the store, so
    /// the merge is the store's own (`applyChanges`: same LWW rules, clamped
    /// future stamps) and the Mac's later edits are not overwritten by the
    /// finalize. Fields without a sidecar stamp have no age to claim, so the
    /// store's value stands; stems the store does not know are ignored, because
    /// `photos` is truth for which photos a session has (§2.4).
    /// Returns true when the store accepted the merge, and is therefore the
    /// merged state; a session that is not writable (a resumed `recovering` one,
    /// or another finalize's) keeps its newer fields in the sidecar instead.
    private func mergeSidecar(_ store: LibraryStore, sessionID: String, folder: URL) throws -> Bool {
        let stored = try detail(store, sessionID: sessionID)
        guard stored.session.status.acceptsWrites else { return false }
        // An absent or corrupt sidecar offers nothing to merge: the store is the
        // whole state. Only a real I/O error refuses the finalize.
        guard let disk = try? Session.load(folder: folder), !disk.stamps.isEmpty else { return true }
        var rows: [String: DecisionRecord] = [:]
        for row in stored.decisions { rows[row.stem] = row }
        let known = Set(stored.photos.map(\.stem))
        var changes: [PhotoCullCore.SessionChange] = []
        for (stem, fields) in disk.stamps where known.contains(stem) {
            for (field, at) in fields {
                guard at > Self.storeStamp(rows[stem], field) else { continue }
                switch field {
                case .decision:
                    changes.append(.init(stem: stem, field: .decision,
                                         value: .decision(disk.get(stem)), at: at))
                case .rotation:
                    changes.append(.init(stem: stem, field: .rotation,
                                         value: .rotation(disk.quarterTurns(for: stem)), at: at))
                case .crop:
                    changes.append(.init(stem: stem, field: .crop,
                                         value: .crop(Session.normalizedCrop(disk.crop(for: stem))),
                                         at: at))
                case .tilt:
                    changes.append(.init(stem: stem, field: .tilt,
                                         value: .tilt(disk.tilt(for: stem)), at: at))
                }
            }
        }
        guard !changes.isEmpty else { return true }
        do {
            try store.applyChanges(sessionID: sessionID, changes: changes)
        } catch let error as LibraryStoreError {
            throw Self.backendError(error, cfg: cfg)
        } catch {
            throw CullBackendError.scrubbedFailure("cannot merge the sidecar into session \(sessionID): "
                + "\(error.localizedDescription)", cfg: cfg)
        }
        return true
    }

    /// The sidecar Finalize reads: the file on disk with every field the store
    /// stamps at least as recently as the sidecar replaced by the store's value
    /// (a pushed-newer sidecar field was already applied to the store, so an
    /// equal stamp is the store's answer). Fields the store has no newer stamp
    /// for stay exactly as the Mac wrote them — including `last_index` — and
    /// every write carries the winning stamp, so a stamp is never lowered.
    private func sidecarFromStore(_ store: LibraryStore, sessionID: String,
                                  folder: URL) throws -> Session {
        let detail = try detail(store, sessionID: sessionID)
        // Read-only, and a corrupt or absent sidecar is simply no cursor and no
        // fields to keep: only a real I/O error should refuse the finalize.
        let session = (try? Session.load(folder: folder)) ?? Session(version: 1, decisions: [:],
                                                                     lastIndex: 0, crops: [:])
        // Every stem the store knows, field by field. Only fields the store has
        // stamped are written; an unstamped sidecar value is left as it is.
        var rows: [String: DecisionRecord] = [:]
        for row in detail.decisions { rows[row.stem] = row }
        for photo in detail.photos {
            let row = rows[photo.stem]
            for field in SessionField.allCases {
                let storeAt = Self.storeStamp(row, field)
                // The store never stamped this field: it has no value to assert,
                // and an unstamped (legacy) sidecar value it never saw must stand.
                guard storeAt > 0 else { continue }
                // A field the sidecar stamped later is not ours to write: it was
                // pushed into the store above and the sidecar already holds it.
                guard storeAt >= session.stamp(photo.stem, field) else { continue }
                switch field {
                case .decision:
                    session.set(photo.stem, row?.decision ?? .undecided, at: storeAt)
                case .rotation:
                    session.setQuarter(photo.stem, row?.rotation ?? 0, at: storeAt)
                case .crop:
                    session.setCrop(photo.stem, row?.crop, at: storeAt)
                case .tilt:
                    let tilt = row?.tilt ?? 0
                    session.setTilt(photo.stem, abs(tilt) < 0.05 ? nil : tilt, at: storeAt)
                }
            }
        }
        return session
    }

    /// The store's record for `sessionID`, or 404. Whether its inbox folder is
    /// still there is decided by the caller: a gone folder is a 404, unless the
    /// moves had finished, which `everyFileMoved` turns into the commit below.
    private func sessionRecord(_ store: LibraryStore, sessionID: String) throws -> SessionRecord {
        let record: SessionRecord?
        do {
            record = try store.session(id: sessionID)
        } catch {
            throw CullBackendError.scrubbedFailure("cannot read the library store: \(error.localizedDescription)",
                                                   cfg: cfg)
        }
        guard let record else {
            throw CullBackendError.notFound("unknown session \(sessionID)")
        }
        return record
    }

    /// Store failures on the wire, the same mapping every other route uses:
    /// `409` while a finalize or a crash recovery owns the session, `410` once
    /// it is finalized.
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
        case let .schemaTooNew(found, supported):
            return .scrubbedFailure("state.db schema \(found) is newer than this host supports "
                                    + "(\(supported)); update the host", cfg: cfg)
        }
    }
}
