import Foundation
import PhotoCullCore
import PhotoCullServer

// CoreFinalizer.swift — the `/api/sessions/{id}/finalize` side of a host that
// owns the photos (docs/REMOTE-CULL.md §8). Only photocull-serve installs it;
// the Mac app's embedded API has no finalize route, so it answers 404.
//
// The route is addressed by session id and the store owns the transition
// (docs/ARCHITECTURE.md §2.4): `open` → `finalizing` before any file moves, so
// edits and uploads are refused from that instant, then `finalized` once the
// files are gone. The store is also authoritative for the culling state, while
// Finalize's own machinery still reads `.photocull.json`, so the route writes
// the store's decisions/rotation/crop/tilt (with their stamps) into the sidecar
// first: the moves act on exactly what the phone sees. A refusal that moved
// nothing returns the session to `open`; a failure that may have moved files
// marks it `recovering` (the crash-recovery guard).
//
// Blocking file and database I/O throughout: the server awaits it from its own
// tasks.

public struct CoreFinalizer: SessionFinalizer {
    public let cfg: PCConfig
    /// True when a §9 Immich hand-off is configured: it uploads this date's
    /// rendered edits after the finalize, so the server renders them itself
    /// (from the authoritative sidecar) and they must survive the cleanup.
    private let keepsEditsForImmich: Bool
    /// Where a skipped render or archive-edit fallback is reported. Renders are
    /// derived data, so a failure is logged and the finalize goes on (§8).
    private let log: @Sendable (String) -> Void

    public init(cfg: PCConfig, keepsEditsForImmich: Bool = false,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.cfg = cfg
        self.keepsEditsForImmich = keepsEditsForImmich
        self.log = log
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

        // §2.4 step 1: claim the session. Only an `open` one can be finalized, so
        // this is also the guard that keeps a second finalize (and every edit or
        // upload) out while the files move.
        try claim(store, sessionID: sessionID)

        // §2.4: the store's own undecided count decides whether there is
        // anything to move — read after the claim, so no edit can slip in
        // between. The readiness check inside `run` re-checks the sidecar that
        // is written just below, which Finalize reads under its lock.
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

        // The store is authoritative for the culling state; Finalize reads the
        // sidecar, so write the store's values (with the store's stamps) there
        // first, through the same pinned, no-follow folder Finalize will open.
        // Rendering runs inside `run`'s `beforeMoves` hook — under the session
        // lock, after every refusal check (locked, undecided, still-arriving,
        // collision) has passed, from the exact locked sidecar and scanned
        // pairs, and before any photo moves.
        var rendered: EditRenderPlan?
        let result: ServerFinalizeResult
        do {
            try ServerFinalize.writeSidecar(try storeSidecar(store, sessionID: sessionID),
                                            cfg: cfg, date: date)
            result = try ServerFinalize.run(
                cfg: cfg,
                date: date,
                beforeMoves: keepsEditsForImmich ? { session, jpgPairs in
                    rendered = renderEdits(session: session, jpgPairs: jpgPairs, date: date)
                } : nil,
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
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            // The folder went away before the lock: nothing is finalizable here.
            reopen(store, sessionID: sessionID)
            throw CullBackendError.notFound("unknown session \(sessionID)")
        } catch {
            // A failure may have stopped between two moves: the recovery record
            // and claims folder Finalize leaves behind say so. Only then is the
            // session held in `recovering`; a failure that moved nothing reopens
            // it instead of asking for a repair nobody needs.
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
        let finalized: SessionRecord
        do {
            // The §9 Immich queue switch is a later slice: the file-based
            // hand-off keeps enqueueing the date after this returns, so the
            // store's own queue rows are left empty.
            finalized = try store.finalize(sessionID: sessionID, immich: [])
        } catch {
            markRecovering(store, sessionID: sessionID)
            throw CullBackendError.scrubbedFailure(
                "finalize \(date) moved every photo but could not be recorded: "
                + "\(error.localizedDescription)", cfg: cfg)
        }

        // The photos are gone from the inbox and the durable §7 marker is
        // already written: `ServerFinalize` records it as soon as the last photo
        // has moved, before the session folder and its sidecar are removed.
        // Only now is the server's render set final: prune stems that no longer
        // carry an edit and key the surviving renders on the archive names
        // Finalize gave each source.
        if keepsEditsForImmich, let rendered {
            finishEdits(rendered, date: date, archivedNames: result.archivedNames)
        }
        dropDerivedData(date: date)
        return SessionSummary(id: finalized.id, date: date,
                              status: finalized.status.rawValue, rev: finalized.rev,
                              total: result.total, keep: result.keep,
                              reject: result.reject, undecided: 0)
    }

    /// `open` → `finalizing`, mapped onto the route's status codes: a session
    /// that is already finalizing/recovering is a retryable 409, a finalized one
    /// is gone.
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

    /// Holds a session whose finalize may have moved files: every write is
    /// refused until the repair completes (docs/ARCHITECTURE.md §2.4 step 3).
    private func markRecovering(_ store: LibraryStore, sessionID: String) {
        do {
            try store.markRecovering(sessionID: sessionID)
        } catch {
            log("finalize: could not mark \(sessionID) recovering: \(error.localizedDescription)")
        }
    }

    /// The store's decisions as a sidecar session: every field with the stamp
    /// the store recorded, so Finalize reads exactly the state the API serves.
    /// `last_index` is the legacy sidecar's cursor and is preserved when the
    /// folder still has one.
    private func storeSidecar(_ store: LibraryStore, sessionID: String) throws -> Session {
        let detail: LibrarySessionDetail
        do {
            guard let found = try store.detail(sessionID: sessionID) else {
                throw CullBackendError.notFound("unknown session \(sessionID)")
            }
            detail = found
        } catch let error as CullBackendError {
            throw error
        } catch {
            throw CullBackendError.scrubbedFailure("cannot read session \(sessionID): "
                + "\(error.localizedDescription)", cfg: cfg)
        }

        let folder = InboxReconcile.inboxFolder(inbox: inbox, folderName: detail.session.folderName)
        // Read-only, and a corrupt or absent sidecar is simply no cursor: only a
        // real I/O error should refuse the finalize.
        let lastIndex = (try? Session.load(folder: folder))?.lastIndex ?? 0
        let session = Session(version: 1, decisions: [:], lastIndex: lastIndex, crops: [:])
        // Store every stem the store knows, including one whose decision row does
        // not exist yet: the store means `undecided`/0/no crop for it, and a
        // leftover sidecar value from an older writer must not survive.
        for photo in detail.photos {
            session.set(photo.stem, .undecided, at: 0)
        }
        for row in detail.decisions {
            if row.decision != .undecided { session.set(row.stem, row.decision, at: row.decisionAt) }
            if row.rotation != 0 { session.setQuarter(row.stem, row.rotation, at: row.rotationAt) }
            if let crop = row.crop { session.setCrop(row.stem, crop, at: row.cropAt) }
            if row.tilt != 0 { session.setTilt(row.stem, row.tilt, at: row.tiltAt) }
        }
        return session
    }

    /// The store's record for `sessionID`, or 404. Also refuses a session whose
    /// inbox folder is gone, the same way the date lookup used to.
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
        let folder = InboxReconcile.inboxFolder(inbox: inbox, folderName: record.folderName)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw CullBackendError.notFound("session \(sessionID) has no inbox folder")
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

    // MARK: - Edited keepers (§8/§9)

    private struct EditRenderPlan {
        /// Renders present on disk to key on `archivedNames`: everything this
        /// finalize rendered.
        var rekeyJobs: [ImmichEdits.Job]
        /// Filenames expected for edited keepers in `.photocull-edits/<date>/`.
        /// Any other file (cleared edit, rejected photo) is pruned once the
        /// moves finish.
        var keepingNames: Set<String>
    }

    /// Renders every edited keeper this date finalizes, straight into the folder
    /// the §9 hand-off uploads from, so nothing has to be copied there later.
    /// Runs under the session lock from the locked sidecar snapshot. A failed
    /// render is reported and skipped: that keeper's original uploads without
    /// an edit.
    private func renderEdits(session: Session, jpgPairs: [(stem: String, jpg: URL)], date: String) -> EditRenderPlan? {
        guard SyncStore.validDate(date) else {
            log("immich edits: \(date): not a dated session folder; no edited keepers rendered")
            return nil
        }
        do {
            // Check whether anything needs a render before creating the folder.
            guard jpgPairs.contains(where: { ImmichEdits.isEdited(session: session, stem: $0.stem) }) else {
                return EditRenderPlan(rekeyJobs: [], keepingNames: [])
            }
            let folder = try SyncStore.prepareEditsDirectory(cfg: cfg, date: date)
            let jobs = ImmichEdits.plan(session: session, jpgPairs: jpgPairs, date: date,
                                        destinationFolder: folder)
            var rekeyJobs: [ImmichEdits.Job] = []
            var keepingNames = Set<String>()
            for job in jobs {
                let fileName = job.destination.lastPathComponent
                guard fileName.utf8.count <= 255 else {
                    log("immich edits: \(date): skipping \(job.stem): render name exceeds 255 bytes")
                    continue
                }
                do {
                    try ImmichEdits.render(job)
                    // Only a fresh render is kept: a failed one must not leave
                    // an older `-edit.jpg` for the Immich queue to upload.
                    keepingNames.insert(fileName)
                    rekeyJobs.append(job)
                } catch {
                    log("immich edits: \(date): could not render \(job.stem): "
                        + "\(error.localizedDescription) — its original uploads without an edit")
                }
            }
            return EditRenderPlan(rekeyJobs: rekeyJobs, keepingNames: keepingNames)
        } catch {
            log("immich edits: \(date): could not prepare the renders: \(error.localizedDescription)")
            return nil
        }
    }

    /// After a successful finalize: drop renders for stems that no longer carry
    /// an edit (using pinned descriptors, never path-based recursive removal),
    /// then key the surviving renders on the archive names Finalize reported. A
    /// render whose source was not archived is removed by `rekey` — an edit is
    /// never attached to another photo's group.
    private func finishEdits(_ plan: EditRenderPlan, date: String,
                             archivedNames: [String: String]) {
        do {
            try SyncStore.pruneEdits(cfg: cfg, date: date, keeping: plan.keepingNames)
        } catch {
            log("immich edits: \(date): could not prune stale renders: \(error.localizedDescription)")
        }
        guard !plan.rekeyJobs.isEmpty else { return }
        do {
            try ImmichEdits.rekey(plan.rekeyJobs, archivedNames: archivedNames)
        } catch {
            log("immich edits: \(date): \(error.localizedDescription)")
        }
    }

    /// Nothing derived survives a finalized date: this date's upload staging
    /// (§7: manifest, partials, receipts) and its preview cache are disposable.
    /// The rendered edited keepers are the exception while a §9 hand-off is
    /// configured — it uploads them with the archived originals, then deletes
    /// them — so a host without a hand-off deletes them here. Best effort: a
    /// leftover folder is inert, and the host never fails a finalize that
    /// already moved the photos for it.
    private func dropDerivedData(date: String) {
        try? SyncStore.removeIncoming(cfg: cfg, date: date)
        try? PreviewStore.remove(cfg: cfg, date: date)
        if !keepsEditsForImmich { try? SyncStore.removeEdits(cfg: cfg, date: date) }
    }
}
