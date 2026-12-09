import Foundation
import PhotoCullCore
import PhotoCullServer

// CoreFinalizer.swift — the `/api/sessions/{id}/finalize` side of a host that
// owns the photos (docs/REMOTE-CULL.md §8). Only photocull-serve installs it;
// the Mac app's embedded API has no finalize route, so it answers 404.
//
// Slice 2a boundary: the route is addressed by session id and the id is resolved
// through `LibraryStore`, but the file movement itself still runs on the legacy
// sidecar/date layout — Finalize reads `.photocull.json`, moves `inbox/<folder>`
// and keys `archive/<date>` and `trash/<date>` on the folder name. The store is
// not transitioned to `finalized` here either, so a finalized session keeps its
// rows (with its folder gone, reconciliation reports it absent). Completing
// that hand-over is part of the finalize slice.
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

    public func finalize(sessionID: String) async throws -> SessionSummary {
        // Same set of sessions every other route serves; anything else is a 404.
        let record = try sessionRecord(sessionID)
        // The sidecar/Finalize layout still keys on the folder name, so that is
        // the "date" every step below spells (archive/<folder>, trash/<folder>).
        let date = record.folderName
        // §8: the server's sidecar is authoritative at Finalize time (phone
        // crops and tilts arrive through §3/§7). Rendering runs inside
        // `ServerFinalize.run`'s `beforeMoves` hook — under the session lock,
        // after every refusal check (locked, undecided, still-arriving,
        // collision) has passed, from the exact locked sidecar and scanned
        // pairs, and before any photo moves. A refused finalize renders nothing
        // and never touches `.photocull-edits/<date>/`.
        var rendered: EditRenderPlan?
        let result: ServerFinalizeResult
        do {
            result = try ServerFinalize.run(
                cfg: cfg,
                date: date,
                beforeMoves: keepsEditsForImmich ? { session, jpgPairs in
                    rendered = renderEdits(session: session, jpgPairs: jpgPairs, date: date)
                } : nil,
                log: log)
        } catch let error as ServerFinalizeRefusal {
            switch error {
            case .locked(let message):
                throw CullBackendError.locked(message)
            case .stillArriving(let message), .undecided(let message), .collision(let message):
                throw CullBackendError.conflict(message)
            }
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            // The folder went away between the check above and the lock.
            throw CullBackendError.notFound("unknown session \(date)")
        } catch let error as SyncError {
            throw CullBackendError.scrubbedFailure(error.description, cfg: cfg)
        } catch let error as FinalizeSafetyError {
            throw CullBackendError.scrubbedFailure(error.message, cfg: cfg)
        } catch {
            throw CullBackendError.scrubbedFailure("finalize \(date) failed: \(error.localizedDescription)", cfg: cfg)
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
        return SessionSummary(id: record.id, date: date,
                              status: LibrarySessionStatus.finalized.rawValue, rev: record.rev,
                              total: result.total, keep: result.keep,
                              reject: result.reject, undecided: 0)
    }

    /// The store's record for `sessionID`, or 404. Also refuses a session whose
    /// inbox folder is gone, the same way the date lookup used to.
    private func sessionRecord(_ sessionID: String) throws -> SessionRecord {
        let store: LibraryStore
        do {
            store = try LibraryStore(root: libraryRoot)
        } catch {
            throw CullBackendError.scrubbedFailure("cannot open the library store: \(error.localizedDescription)",
                                                   cfg: cfg)
        }
        defer { store.close() }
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
        let folder = InboxReconcile.inboxFolder(store: store, folderName: record.folderName)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw CullBackendError.notFound("session \(sessionID) has no inbox folder")
        }
        return record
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
