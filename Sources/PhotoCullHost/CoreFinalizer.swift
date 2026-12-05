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

    public init(cfg: PCConfig) {
        self.cfg = cfg
    }

    public func finalize(date: String) async throws -> SessionSummary {
        // Same set of sessions every other route serves; anything else is a 404.
        _ = try knownSessionFolder(cfg: cfg, date: date)
        let result: ServerFinalizeResult
        do {
            result = try ServerFinalize.run(cfg: cfg, date: date)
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

        // The photos are gone from the inbox; record that durably *before*
        // cleaning up, so the Mac's next pass cannot recreate this date (§7).
        do {
            try SyncStore.markFinalized(cfg: cfg, date: date)
        } catch {
            throw CullBackendError.failure("session \(date) was finalized, but the server could not "
                + "record it: \(error). Do not sync this date again.")
        }
        dropDerivedData(date: date)
        return SessionSummary(date: date, total: result.total, keep: result.keep,
                              reject: result.reject, undecided: 0, status: .complete)
    }

    /// Nothing derived survives a finalized date: this date's upload staging
    /// (§7: manifest, partials, receipts) and its preview cache are disposable.
    /// Best effort — a leftover folder is inert, and the host never fails a
    /// finalize that already moved the photos for it.
    private func dropDerivedData(date: String) {
        try? SyncStore.removeIncoming(cfg: cfg, date: date)
        try? PreviewStore.remove(cfg: cfg, date: date)
    }
}
