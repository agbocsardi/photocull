import Foundation
import PhotoCullCore
import PhotoCullServer

// CoreFinalizer.swift — the `/api/sessions/{date}/finalize` side of a host that
// owns the photos (docs/REMOTE-CULL.md §8). Only photocull-serve installs it;
// the Mac app's embedded API has no finalize route, so it answers 404.
//
// Blocking file I/O throughout, like CoreCullBackend: the server awaits it from
// its own tasks.

public struct CoreFinalizer: SessionFinalizer {
    public let cfg: PCConfig
    /// True when a §9 Immich hand-off is configured: it uploads this date's
    /// rendered edits after the finalize, so the server renders them itself
    /// (from the authoritative sidecar) and they must survive the cleanup.
    private let keepsEditsForImmich: Bool
    /// Where a skipped render is reported. Renders are derived data, so a
    /// failure is logged and the finalize goes on (§8).
    private let log: @Sendable (String) -> Void

    public init(cfg: PCConfig, keepsEditsForImmich: Bool = false,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.cfg = cfg
        self.keepsEditsForImmich = keepsEditsForImmich
        self.log = log
    }

    public func finalize(date: String) async throws -> SessionSummary {
        // Same set of sessions every other route serves; anything else is a 404.
        _ = try knownSessionFolder(cfg: cfg, date: date)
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
                } : nil)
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
            throw CullBackendError.failure(error.description)
        } catch let error as FinalizeSafetyError {
            throw CullBackendError.failure(error.message)
        } catch {
            throw CullBackendError.failure("finalize \(date) failed: \(error.localizedDescription)")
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
        return SessionSummary(date: date, total: result.total, keep: result.keep,
                              reject: result.reject, undecided: 0, status: .complete)
    }

    // MARK: - Edited keepers (§7/§8/§9)

    private struct EditRenderPlan {
        /// Renders present on disk to key on `archivedNames`: everything this
        /// finalize rendered plus any pre-existing Mac upload preserved when
        /// the server's own render failed.
        var rekeyJobs: [ImmichEdits.Job]
        /// Filenames expected for edited keepers in `.photocull-edits/<date>/`.
        /// Any other file (cleared edit, rejected photo) is pruned once the
        /// moves finish.
        var keepingNames: Set<String>
    }

    /// Renders every edited keeper this date finalizes, straight into the folder
    /// the §9 hand-off uploads from, so nothing has to be copied there later.
    /// Runs under the session lock from the locked sidecar snapshot. A failed
    /// render is reported and skipped: if the Mac already uploaded a valid
    /// render for that stem it stays untouched; otherwise the original uploads
    /// without an edit.
    private func renderEdits(session: Session, jpgPairs: [(stem: String, jpg: URL)], date: String) -> EditRenderPlan? {
        guard SyncStore.validDate(date) else {
            log("immich edits: \(date): not a dated session folder; no edited keepers rendered")
            return nil
        }
        do {
            // Check whether anything needs a render before creating the folder.
            let probeJobs = ImmichEdits.plan(session: session, jpgPairs: jpgPairs, date: date,
                                             destinationFolder: URL(fileURLWithPath: "/"))
            guard !probeJobs.isEmpty else {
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
                keepingNames.insert(fileName)
                do {
                    try ImmichEdits.render(job)
                    rekeyJobs.append(job)
                } catch {
                    if SyncStore.hasEditFile(cfg: cfg, date: date, name: fileName) {
                        log("immich edits: \(date): could not render \(job.stem): "
                            + "\(error.localizedDescription) — keeping existing uploaded edit")
                        rekeyJobs.append(job)
                    } else {
                        log("immich edits: \(date): could not render \(job.stem): "
                            + "\(error.localizedDescription) — its original uploads without an edit")
                    }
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
