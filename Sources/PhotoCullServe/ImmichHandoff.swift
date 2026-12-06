import Foundation
import PhotoCullCore
import PhotoCullHost
import PhotoCullImmich
import PhotoCullServer

// ImmichHandoff.swift — the server's post-Finalize Immich uploads
// (docs/REMOTE-CULL.md §9).
//
// One background worker owns every upload. A successful server-side Finalize
// only queues the date (`ImmichQueue`, a tiny durable record) and returns; the
// worker then reads that date's `archive/<date>/` originals and sends them one
// at a time through one shared client. Rejects in `trash/` are never read, and
// nothing deletes the archive copy.
//
// Pending dates survive a restart. A date that can never succeed — a missing or
// unreadable archive folder, or a permanent Immich rejection — moves to the
// queue's `failed/` folder with its reason and the pass continues; transport
// and transient failures keep it pending and back off. Never logs the key.

/// The `SessionFinalizer` a configured host hands to the API: the normal §8
/// finalize, then a queue record — never the upload itself, so the HTTP
/// response returns before any byte reaches Immich.
struct ImmichFinalizer: SessionFinalizer {
    let base: CoreFinalizer
    let handoff: ImmichHandoff

    func finalize(date: String) async throws -> SessionSummary {
        let summary = try await base.finalize(date: date)
        handoff.enqueue(date)
        return summary
    }

    func immichHealth() async -> ImmichHealth? { handoff.health() }
}

final class ImmichHandoff: @unchecked Sendable {
    /// First retry delay; doubles per failed pass up to `retryCeiling`.
    static let retryBase: TimeInterval = 60
    static let retryCeiling: TimeInterval = 30 * 60

    private let cfg: PCConfig
    private let client: ImmichClient
    private let stream: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation
    private let log: (String) -> Void
    private var task: Task<Void, Never>?

    init(cfg: PCConfig, target: ServeGate.ImmichTarget, log: @escaping (String) -> Void) throws {
        self.cfg = cfg
        self.log = log
        // A disk-backed spool under the data root: the container's TMPDIR is
        // tmpfs, and a RAW must not be written into RAM.
        let spool = try ImmichQueue.prepareSpool(cfg: cfg, log: log)
        self.client = ImmichClient(baseURL: target.origin, apiKey: target.apiKey,
                                   spoolDirectory: spool)
        let pair = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        self.stream = pair.stream
        self.signal = pair.continuation
    }

    /// Starts the worker and resumes every date the last run left pending.
    func start() {
        guard task == nil else { return }
        signal.yield()
        task = Task { [weak self] in await self?.run() }
    }

    /// Stops uploading: the pass and any in-flight transfer are cancelled, and
    /// a half-content spool folder is left for the next startup's sweep.
    func stop() {
        task?.cancel()
        task = nil
        signal.finish()
    }

    /// Called from the finalize route after the photos have moved. Blocking
    /// file I/O of one tiny record; the upload runs in the worker.
    func enqueue(_ date: String) {
        do {
            try ImmichQueue.enqueue(cfg: cfg, date: date)
        } catch {
            log("immich: could not queue \(date): \(Self.describe(error))")
            return
        }
        log("immich: queued \(date)")
        signal.yield()
    }

    func health() -> ImmichHealth {
        let counts = ImmichQueue.counts(cfg: cfg)
        return ImmichHealth(pending: counts.pending, failed: counts.failed)
    }

    // MARK: - Worker

    private enum PassOutcome {
        /// Every pending date was handled (uploaded, dropped, or nothing to do).
        case idle
        /// A date failed in a way worth retrying; the pass stopped before the
        /// dates after it, like the Mac hand-off (§10).
        case retry
    }

    private enum UploadOutcome {
        case done
        case retry
        case cancelled
    }

    private func run() async {
        var backoff = Self.retryBase
        while !Task.isCancelled {
            switch await pass() {
            case .idle:
                backoff = Self.retryBase
                // Coalesced enqueue signals: a date queued during the pass is
                // buffered here, so the worker never sleeps through it.
                var events = stream.makeAsyncIterator()
                _ = await events.next()
            case .retry:
                log("immich: retrying in \(Int(backoff))s")
                do {
                    try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
                } catch {
                    return
                }
                backoff = min(backoff * 2, Self.retryCeiling)
            }
        }
    }

    private func pass() async -> PassOutcome {
        let dates: [String]
        do {
            dates = try ImmichQueue.pendingDates(cfg: cfg)
        } catch {
            log("immich: cannot read the queue: \(Self.describe(error))")
            return .retry
        }
        for date in dates {
            if Task.isCancelled { return .idle }
            switch await upload(date) {
            case .done:
                continue
            case .retry:
                return .retry
            case .cancelled:
                return .idle
            }
        }
        return .idle
    }

    /// One date, one file at a time. Stops at the first retryable failure and
    /// leaves the record pending; Immich's checksum dedupe makes re-sending the
    /// files that already arrived a cheap `duplicate`.
    private func upload(_ date: String) async -> UploadOutcome {
        let files: [URL]
        do {
            files = try ImmichQueue.originals(cfg: cfg, date: date)
        } catch {
            return drop(date, reason: "cannot read archive/\(date): \(Self.describe(error))",
                        sent: 0)
        }
        guard !files.isEmpty else {
            do { try ImmichQueue.complete(cfg: cfg, date: date) } catch {
                log("immich: \(date): cannot clear the queue record: \(Self.describe(error))")
                return .retry
            }
            log("immich: \(date): no archived originals to upload")
            return .done
        }
        var sent = 0
        for file in files {
            if Task.isCancelled { return .cancelled }
            let modified: Date
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                modified = (attributes[.modificationDate] as? Date) ?? Date()
            } catch {
                return drop(date, reason: "cannot read archive/\(date)/\(file.lastPathComponent): "
                    + error.localizedDescription, sent: sent)
            }
            do {
                // No EXIF reader on this host: the modification time is both
                // timestamps (§9).
                try await client.upload(fileAt: file, deviceAssetId: Self.stem(of: file),
                                        fileCreatedAt: modified, fileModifiedAt: modified)
                sent += 1
            } catch is CancellationError {
                return .cancelled
            } catch {
                let reason = Self.describe(error)
                if Self.isTerminal(error) {
                    return drop(date, reason: reason, sent: sent)
                }
                log("immich: \(date): stopping after \(sent)/\(files.count) file(s): \(reason)")
                return .retry
            }
        }
        do {
            try ImmichQueue.complete(cfg: cfg, date: date)
        } catch {
            log("immich: \(date): uploaded \(sent) file(s), but cannot clear the queue record: "
                + Self.describe(error))
            return .done
        }
        log("immich: \(date): uploaded \(sent) file(s)")
        return .done
    }

    /// A date that cannot succeed by retrying: record it as failed, keep the
    /// archive copy, and let the pass continue with the next date.
    private func drop(_ date: String, reason: String, sent: Int) -> UploadOutcome {
        let note = sent > 0 ? "\(reason) (after \(sent) file(s))" : reason
        do {
            try ImmichQueue.fail(cfg: cfg, date: date, reason: note)
        } catch {
            log("immich: \(date): cannot record the failure: \(Self.describe(error))")
        }
        log("immich: \(date): skipped: \(note)")
        return .done
    }

    // MARK: - Failures

    /// Whether a failure can never succeed by retrying (§10's rule): a missing
    /// or unreadable local file, or a 4xx that is not 401, 403, 408 or 429.
    /// Transport errors, 5xx and those four statuses are worth another pass.
    private static func isTerminal(_ error: Error) -> Bool {
        guard let immich = error as? ImmichError else {
            // Anything the client did not produce is a local scan or read.
            return true
        }
        switch immich {
        case .file:
            return true
        case .transport, .unexpectedResponse:
            return false
        case .http(let status, _):
            guard (400..<500).contains(status) else { return false }
            return ![401, 403, 408, 429].contains(status)
        }
    }

    /// The client's own wording; it never carries the API key.
    private static func describe(_ error: Error) -> String {
        if let immich = error as? ImmichError { return immich.description }
        if let sync = error as? SyncError { return sync.description }
        return error.localizedDescription
    }

    /// PhotoCull's stable per-photo id, like the Mac hand-off (§10).
    private static func stem(of file: URL) -> String {
        file.deletingPathExtension().lastPathComponent.uppercased()
    }
}
