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
        // crops and tilts arrive through §3/§7), so the edited keepers are
        // rendered here — from the inbox JPG, before the originals move.
        let renders = keepsEditsForImmich ? renderEdits(date: date) : []
        let result: ServerFinalizeResult
        do {
            result = try ServerFinalize.run(cfg: cfg, date: date)
        } catch let error as ServerFinalizeRefusal {
            discardRenders(date: date)
            switch error {
            case .locked(let message):
                throw CullBackendError.locked(message)
            case .stillArriving(let message), .undecided(let message), .collision(let message):
                throw CullBackendError.conflict(message)
            }
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            // The folder went away between the check above and the lock.
            discardRenders(date: date)
            throw CullBackendError.notFound("unknown session \(date)")
        } catch let error as SyncError {
            discardRenders(date: date)
            throw CullBackendError.failure(error.description)
        } catch let error as FinalizeSafetyError {
            discardRenders(date: date)
            throw CullBackendError.failure(error.message)
        } catch {
            discardRenders(date: date)
            throw CullBackendError.failure("finalize \(date) failed: \(error.localizedDescription)")
        }

        // The photos are gone from the inbox and the durable §7 marker is
        // already written: `ServerFinalize` records it as soon as the last photo
        // has moved, before the session folder and its sidecar are removed.
        // Only now is the server's render set final: key it on the archive
        // names Finalize gave each source.
        if keepsEditsForImmich {
            finishEdits(renders, date: date, archivedNames: result.archivedNames)
        }
        dropDerivedData(date: date)
        return SessionSummary(date: date, total: result.total, keep: result.keep,
                              reject: result.reject, undecided: 0, status: .complete)
    }

    // MARK: - Edited keepers (§7/§8/§9)

    /// Renders every edited keeper this date finalizes, straight into the folder
    /// the §9 hand-off uploads from, so nothing has to be copied there later.
    /// A failed render is reported and skipped: the original still uploads.
    private func renderEdits(date: String) -> [ImmichEdits.Job] {
        guard SyncStore.validDate(date) else {
            log("immich edits: \(date): not a dated session folder; no edited keepers rendered")
            return []
        }
        do {
            // A previous attempt or a Mac upload may have left renders here; the
            // server's own set is rebuilt whole, so a keeper whose edit was
            // cleared cannot survive as a stale file.
            try? SyncStore.removeEdits(cfg: cfg, date: date)
            let folder = try SyncStore.prepareEditsDirectory(cfg: cfg, date: date)
            let jobs = try ImmichEdits.plan(cfg: cfg, date: date, destinationFolder: folder)
            var rendered: [ImmichEdits.Job] = []
            for job in jobs {
                do {
                    try ImmichEdits.render(job)
                    rendered.append(job)
                } catch {
                    log("immich edits: \(date): could not render \(job.stem): "
                        + "\(error.localizedDescription) — its original uploads without an edit")
                }
            }
            return rendered
        } catch {
            log("immich edits: \(date): could not prepare the renders: \(error.localizedDescription)")
            return []
        }
    }

    /// After a successful finalize: drop any render the server did not make,
    /// then key the ones it did on the archive names Finalize reported. A render
    /// whose source was not archived is removed by `rekey` — an edit is never
    /// attached to another photo's group.
    private func finishEdits(_ rendered: [ImmichEdits.Job], date: String,
                             archivedNames: [String: String]) {
        let folder: URL
        do {
            folder = try SyncStore.prepareEditsDirectory(cfg: cfg, date: date)
        } catch {
            log("immich edits: \(date): could not reopen the renders: \(error.localizedDescription)")
            return
        }
        let ours = Set(rendered.map { $0.destination.lastPathComponent })
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in entries where !ours.contains(name) {
            _ = try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
        do {
            try ImmichEdits.rekey(rendered, archivedNames: archivedNames)
        } catch {
            log("immich edits: \(date): \(error.localizedDescription)")
        }
    }

    /// A finalize that moved nothing keeps none of its renders (they are derived
    /// data for a date that is still in the inbox, and the next attempt renders
    /// them again). Runs on every refusal, including an empty prepared folder.
    private func discardRenders(date: String) {
        try? SyncStore.removeEdits(cfg: cfg, date: date)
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
