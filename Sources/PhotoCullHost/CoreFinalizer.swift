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
    /// rendered edits after the finalize, so they must survive the cleanup.
    private let keepsEditsForImmich: Bool
    /// Where a finalize reports a decision that is not an error — today, a
    /// keeper whose stored render is unreadable, stale, or missing for a photo
    /// the session rotates, so its original JPG stays in the archive, and the
    /// opposite case: a keeper archived as its stored render while this host's
    /// session shows no edit at all (§8).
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
        let result: ServerFinalizeResult
        do {
            result = try ServerFinalize.run(cfg: cfg, date: date, log: log)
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
        dropDerivedData(date: date)
        return SessionSummary(date: date, total: result.total, keep: result.keep,
                              reject: result.reject, undecided: 0, status: .complete)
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
