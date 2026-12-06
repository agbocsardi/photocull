import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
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
    /// The API key, held only to scrub it from anything logged or recorded.
    private let secret: String
    private let stream: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation
    private let log: (String) -> Void
    private var task: Task<Void, Never>?

    init(cfg: PCConfig, target: ServeGate.ImmichTarget, log: @escaping (String) -> Void) throws {
        self.cfg = cfg
        self.secret = target.apiKey
        // Every line this worker logs is scrubbed, so a server echoing the key
        // back in an error body cannot put it on stderr.
        let scrubLog: (String) -> Void = { log(Self.scrub($0, secret: target.apiKey)) }
        self.log = scrubLog
        // A disk-backed spool under the data root: the container's TMPDIR is
        // tmpfs, and a RAW must not be written into RAM.
        let spool = try ImmichQueue.prepareSpool(cfg: cfg, log: scrubLog)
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
            log("immich: could not queue \(date): \(describe(error))")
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
            log("immich: cannot read the queue: \(describe(error))")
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

    /// One date, one file at a time — originals, with an edited keeper's render
    /// in the place of that photo's JPG (§7/§9). Stops at the first retryable
    /// failure and leaves the record pending; Immich's checksum dedupe makes
    /// re-sending the files that already arrived a cheap `duplicate`.
    ///
    /// A render is derived data: when it is missing or cannot be read, or its
    /// upload fails for good on the local side, the archived JPG it stands in
    /// for is sent instead — a photo never reaches Immich without a JPG. Only an
    /// archive original can make a date terminal.
    private func upload(_ date: String) async -> UploadOutcome {
        let items: [ImmichQueue.UploadItem]
        do {
            items = try ImmichQueue.uploads(cfg: cfg, date: date, log: log)
        } catch {
            return drop(date, reason: "cannot read \(Self.archiveFolder(date))/: \(describe(error))",
                        sent: 0)
        }
        guard !items.isEmpty else {
            do { try ImmichQueue.complete(cfg: cfg, date: date) } catch {
                log("immich: \(date): cannot clear the queue record: \(describe(error))")
                return .retry
            }
            // A rejects-only date: nothing will ever upload its renders.
            try? SyncStore.removeEdits(cfg: cfg, date: date)
            log("immich: \(date): no archived originals to upload")
            return .done
        }
        var sent = 0
        // Front first. A render that cannot be sent is replaced at the front by
        // the archived JPG it stands in for, so the photo still goes up.
        var pending = items
        while !pending.isEmpty {
            let item = pending.removeFirst()
            if Task.isCancelled { return .cancelled }
            let path = Self.folder(of: item, date: date) + "/" + item.file.lastPathComponent
            // The source is opened with O_NOFOLLOW right before the upload:
            // a symlink planted in the archive or the edits folder is refused,
            // and the same open proves the source itself is readable — the one
            // local failure that can never succeed, as opposed to a spool that
            // cannot be written (M2).
            let source: ImmichQueue.UploadItem
            let stamp: Date
            if let modified = Self.sourceModified(item.file) {
                source = item
                stamp = modified
            } else if let original = Self.original(of: item) {
                log("immich: \(date): \(path) is not a readable regular file; "
                    + "sending the archived JPG instead")
                guard let originalStamp = Self.sourceModified(original.file) else {
                    let originalPath = Self.folder(of: original, date: date)
                        + "/" + original.file.lastPathComponent
                    return drop(date, reason: "cannot read \(originalPath) (not a readable regular file)",
                                sent: sent)
                }
                source = original
                stamp = originalStamp
            } else if item.kind == .edit {
                log("immich: \(date): skipped the edit \(path): not a readable regular file")
                continue
            } else {
                return drop(date, reason: "cannot read \(path) (not a readable regular file)",
                            sent: sent)
            }
            do {
                // No EXIF reader on this host: the modification time is both
                // timestamps (§9). An edited keeper keeps its photo's id and
                // goes up under the archived JPG's name.
                try await client.upload(fileAt: source.file, deviceAssetId: source.deviceAssetId,
                                        fileCreatedAt: stamp, fileModifiedAt: stamp,
                                        filename: source.filename)
                sent += 1
            } catch is CancellationError {
                return .cancelled
            } catch {
                let reason = describe(error)
                if let original = Self.original(of: source),
                   Self.isLocalFileFailure(error) || Self.isTerminal(error, source: source.file) {
                    // A render that can never upload — a local-file failure or a
                    // permanent rejection — is replaced by the archived JPG: the
                    // photo still arrives. A transient failure keeps the date
                    // pending so the render gets another pass.
                    log("immich: \(date): skipped the edit \(path): \(reason); "
                        + "sending the archived JPG instead")
                    pending.insert(original, at: 0)
                    continue
                }
                if source.kind == .edit {
                    // A render with no archived JPG to replace it: derived data,
                    // skipped while the rest of the date continues.
                    log("immich: \(date): skipped the edit \(path): \(reason)")
                    continue
                }
                if Self.isTerminal(error, source: source.file) {
                    return drop(date, reason: "\(path): \(reason)", sent: sent)
                }
                log("immich: \(date): stopping after \(sent)/\(items.count) file(s): \(reason)")
                return .retry
            }
        }
        do {
            try ImmichQueue.complete(cfg: cfg, date: date)
        } catch {
            // Still pending: the next pass re-reads the record and re-sends
            // the date (a cheap dedupe) instead of leaving it stuck until a
            // restart's resume.
            log("immich: \(date): uploaded \(sent) file(s), but cannot clear the queue record: "
                + describe(error))
            return .retry
        }
        // Every asset of the date is Immich's: its renders are derived data.
        try? SyncStore.removeEdits(cfg: cfg, date: date)
        log("immich: \(date): uploaded \(sent) file(s)")
        return .done
    }

    /// A date that cannot succeed by retrying: record it as failed, keep the
    /// archive copy, drop its renders (nothing will retry them), and let the
    /// pass continue with the next date.
    private func drop(_ date: String, reason: String, sent: Int) -> UploadOutcome {
        let note = sent > 0 ? "\(reason) (after \(sent) file(s))" : reason
        do {
            try ImmichQueue.fail(cfg: cfg, date: date, reason: note)
        } catch {
            log("immich: \(date): cannot record the failure: \(describe(error))")
        }
        try? SyncStore.removeEdits(cfg: cfg, date: date)
        log("immich: \(date): skipped: \(note)")
        return .done
    }

    // MARK: - Failures

    /// The docs' path for one item, so a log line or a failed record never
    /// leaves it ambiguous whether a name is an archived original or a render.
    private static func folder(of item: ImmichQueue.UploadItem, date: String) -> String {
        switch item.kind {
        case .original: return archiveFolder(date)
        case .edit: return "\(SyncStore.editsFolderName)/\(date)"
        }
    }

    /// The archived JPG a render stands in for, as its own asset: its own name,
    /// its photo's id. `nil` for an original, and for a render the archive holds
    /// no JPG for (nothing to fall back to).
    private static func original(of item: ImmichQueue.UploadItem) -> ImmichQueue.UploadItem? {
        guard item.kind == .edit, let file = item.fallback else { return nil }
        return ImmichQueue.UploadItem(file: file, kind: .original,
                                      deviceAssetId: item.deviceAssetId)
    }

    private static func archiveFolder(_ date: String) -> String { "archive/\(date)" }

    /// The upload client's local-file failure: the multipart body could not be
    /// written (a full disk, a vanished spool) or the source could not be read.
    private static func isLocalFileFailure(_ error: Error) -> Bool {
        guard let immich = error as? ImmichError, case .file = immich else { return false }
        return true
    }

    /// Whether a failure can never succeed by retrying (§10's rule): a missing
    /// or unreadable local file, or a 4xx that is not 401, 403, 408 or 429.
    /// Transport errors, 5xx and those four statuses are worth another pass.
    ///
    /// `ImmichError.file` covers both an archive copy the multipart writer
    /// cannot read and a spool it cannot write (a full disk, a vanished spool
    /// folder), so it is terminal only while the source itself is unreadable.
    private static func isTerminal(_ error: Error, source file: URL) -> Bool {
        guard let immich = error as? ImmichError else {
            // Anything the client did not produce is a local scan or read.
            return true
        }
        switch immich {
        case .file:
            return Self.sourceModified(file) == nil
        case .transport, .unexpectedResponse:
            return false
        case .http(let status, _):
            guard (400..<500).contains(status) else { return false }
            return ![401, 403, 408, 429].contains(status)
        }
    }

    /// The client's own wording, with the key scrubbed: this text is logged and
    /// can become a failed record's reason.
    private func describe(_ error: Error) -> String {
        let text: String
        if let immich = error as? ImmichError {
            text = immich.description
        } else if let sync = error as? SyncError {
            text = sync.description
        } else {
            text = error.localizedDescription
        }
        return Self.scrub(text, secret: secret)
    }

    /// `text` with every occurrence of the API key replaced, like the Mac's
    /// `ImmichReport.text`: a rejected key echoed back in an Immich error body
    /// must not reach a log line or a failed record.
    private static func scrub(_ text: String, secret: String) -> String {
        guard !secret.isEmpty else { return text }
        return text.replacingOccurrences(of: secret, with: "••••")
    }

    /// The source's modification time, read through a descriptor opened with
    /// `O_NOFOLLOW`: a symlink (or anything but a regular file) is refused, and
    /// the open proves the archive original (or the render) is readable before
    /// the client streams it. `nil` means the source can never be uploaded.
    private static func sourceModified(_ file: URL) -> Date? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        #if canImport(Darwin)
        return Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
            + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
        #else
        return Date(timeIntervalSince1970: TimeInterval(info.st_mtim.tv_sec)
            + TimeInterval(info.st_mtim.tv_nsec) / 1_000_000_000)
        #endif
    }
}
