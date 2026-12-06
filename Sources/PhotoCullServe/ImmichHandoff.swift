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
    /// A render is derived data: when it can never be read, or its upload fails
    /// for good, the archived JPG it stands in for is sent instead — and the
    /// render is dropped as soon as that JPG lands, so no later pass sends the
    /// edited frame beside it as a second JPG for the same photo. A render that
    /// merely cannot be opened now keeps the date pending instead. Only an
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
        // Stems whose render was replaced by the archived JPG in this pass. The
        // render goes once that JPG is in Immich (§9): the JPG slot is filled,
        // and a later pass must not send the edited frame beside it as a second
        // JPG for the same photo — Immich dedupes by checksum, not by name.
        var substituted = Set<String>()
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
            /// The two timestamps Immich stores. An edited keeper is the photo's
            /// JPG in Immich, so its capture date is the archived JPG's own time
            /// and it sorts with its RAW; the render's time only says when
            /// PhotoCull made it (H1). This host has no EXIF reader, so the
            /// modification time is the only date there is (§9).
            let created: Date
            let modified: Date
            let state = Self.inspect(item.file)
            if case .readable(let stamp) = state {
                source = item
                created = Self.captureStamp(of: item) ?? stamp
                modified = stamp
            } else if state == .transient {
                // The source could not be opened *now* (EMFILE, EIO, EACCES):
                // another pass may read it, so keep the date pending instead of
                // dropping it — or, on a render, substituting a frame the owner
                // edited away.
                log("immich: \(date): stopping after \(sent)/\(items.count) file(s): "
                    + "cannot read \(path) just now")
                return .retry
            } else if let original = Self.original(of: item) {
                // Gone, a loop, not under a directory, or not a regular file: the
                // render can never be read, so its archived JPG goes instead.
                let originalPath = Self.folder(of: original, date: date)
                    + "/" + original.file.lastPathComponent
                log("immich: \(date): \(path) cannot be read; sending the archived JPG instead")
                let originalState = Self.inspect(original.file)
                guard case .readable(let originalStamp) = originalState else {
                    guard originalState == .permanent else {
                        log("immich: \(date): stopping after \(sent)/\(items.count) file(s): "
                            + "cannot read \(originalPath) just now")
                        return .retry
                    }
                    return drop(date, reason: "cannot read \(originalPath) (not a readable regular file)",
                                sent: sent)
                }
                source = original
                created = originalStamp
                modified = originalStamp
                substituted.insert(item.deviceAssetId)
            } else if item.kind == .edit {
                // Defensive: `ImmichQueue.uploads` only makes a render item with
                // the archived JPG it stands in for on it, so there is nothing to
                // substitute. Derived data with nowhere to go is skipped.
                log("immich: \(date): skipped the edit \(path): not a readable regular file")
                continue
            } else {
                return drop(date, reason: "cannot read \(path) (not a readable regular file)",
                            sent: sent)
            }
            do {
                try await client.upload(fileAt: source.file, deviceAssetId: source.deviceAssetId,
                                        fileCreatedAt: created, fileModifiedAt: modified,
                                        filename: source.filename)
                sent += 1
                // The JPG slot of a photo whose render stood in for it is filled
                // now: drop the render, so a later pass (the date can still be
                // pending on another file) cannot upload the edited frame as a
                // second JPG asset for the same photo.
                if source.kind == .original, substituted.remove(item.deviceAssetId) != nil {
                    dropRender(of: item, date: date)
                }
            } catch is CancellationError {
                return .cancelled
            } catch {
                let reason = describe(error)
                // The reported path is the file actually sent: a substituted
                // original is never named as the render it replaced (L2).
                let sentPath = Self.folder(of: source, date: date)
                    + "/" + source.file.lastPathComponent
                let terminal = Self.isTerminal(error, source: source.file)
                if let original = Self.original(of: source) {
                    guard terminal else {
                        // A render that failed on the way (transport, 5xx, a spool
                        // that cannot be written) gets another pass: the archived
                        // JPG is no substitute for a frame the owner edited away.
                        log("immich: \(date): stopping after \(sent)/\(items.count) file(s): \(reason)")
                        return .retry
                    }
                    // A render that can never upload — one that is itself
                    // unreadable, or a permanent rejection — is replaced by the
                    // archived JPG: the photo still arrives.
                    log("immich: \(date): skipped the edit \(path): \(reason); "
                        + "sending the archived JPG instead")
                    substituted.insert(source.deviceAssetId)
                    pending.insert(original, at: 0)
                    continue
                }
                if source.kind == .edit {
                    // Defensive, as above: no archived JPG stands in for this
                    // render, so a permanent failure skips it and the date
                    // continues, and a transient one keeps the date pending.
                    guard terminal else {
                        log("immich: \(date): stopping after \(sent)/\(items.count) file(s): \(reason)")
                        return .retry
                    }
                    log("immich: \(date): skipped the edit \(path): \(reason)")
                    continue
                }
                if terminal {
                    return drop(date, reason: "\(sentPath): \(reason)", sent: sent)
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
    /// its photo's id. `nil` for an original, and for a render `uploads` did not
    /// give a JPG (it only makes one with the archived JPG it replaces).
    private static func original(of item: ImmichQueue.UploadItem) -> ImmichQueue.UploadItem? {
        guard item.kind == .edit, let file = item.fallback else { return nil }
        return ImmichQueue.UploadItem(file: file, kind: .original,
                                      deviceAssetId: item.deviceAssetId)
    }

    /// The date Immich stores as an edited keeper's capture time: the archived
    /// JPG's modification time, the frame the render replaces, so the edited JPG
    /// sorts with its RAW rather than to the day it was rendered. `nil` for an
    /// original, and for a render whose archived JPG cannot be read (the
    /// render's own time is the fallback, as §10 does without EXIF).
    private static func captureStamp(of item: ImmichQueue.UploadItem) -> Date? {
        guard item.kind == .edit, let file = item.fallback,
              case .readable(let modified) = inspect(file) else { return nil }
        return modified
    }

    /// Drops a substituted photo's render now that its archived JPG is in
    /// Immich: the JPG slot is filled, so a later pass must not send the edited
    /// frame beside it. Derived data: a failure is a log line, and the date's own
    /// cleanup still drops the folder when it completes.
    private func dropRender(of item: ImmichQueue.UploadItem, date: String) {
        do {
            try SyncStore.removeEdit(cfg: cfg, date: date, stem: item.deviceAssetId)
        } catch {
            log("immich: \(date): cannot drop the render for \(item.deviceAssetId): \(describe(error))")
        }
    }

    private static func archiveFolder(_ date: String) -> String { "archive/\(date)" }

    /// Whether a failure can never succeed by retrying (§10's rule): a missing
    /// or unreadable local file, or a 4xx that is not 401, 403, 408 or 429.
    /// Transport errors, 5xx and those four statuses are worth another pass.
    ///
    /// `ImmichError.file` covers both an archive copy the multipart writer
    /// cannot read and a spool it cannot write (a full disk, a vanished spool
    /// folder), so it is terminal only while the source itself can never be read.
    private static func isTerminal(_ error: Error, source file: URL) -> Bool {
        guard let immich = error as? ImmichError else {
            // Anything the client did not produce is a local scan or read.
            return true
        }
        switch immich {
        case .file:
            if case .permanent = inspect(file) { return true }
            return false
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

    /// How a source opens right now, and — when it does not — whether the next
    /// pass could still succeed (§9's rule for a source).
    ///
    /// The descriptor is opened with `O_NOFOLLOW`, so a symlink (or anything but
    /// a regular file) is refused, and the same open proves the archive original
    /// (or the render) is readable before the client streams it.
    private enum SourceState: Equatable {
        /// Opened, and a regular file, with its modification time.
        case readable(Date)
        /// `ENOENT`, `ELOOP`, `ENOTDIR`, or an entry that is not a regular file:
        /// no later pass can read it.
        case permanent
        /// Any other open failure (`EMFILE`, `EIO`, `EACCES`…) or a `fstat` that
        /// failed: the file may be readable next time.
        case transient
    }

    private static func inspect(_ file: URL) -> SourceState {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            switch errno {
            case ENOENT, ELOOP, ENOTDIR: return .permanent
            default: return .transient
            }
        }
        defer { close(fd) }
        var info = stat()
        // A descriptor that just opened and still cannot be stat'ed is a local
        // problem another pass can clear; it is not "this file is gone".
        guard fstat(fd, &info) == 0 else { return .transient }
        guard info.st_mode & S_IFMT == S_IFREG else { return .permanent }
        #if canImport(Darwin)
        return .readable(Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
            + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000))
        #else
        return .readable(Date(timeIntervalSince1970: TimeInterval(info.st_mtim.tv_sec)
            + TimeInterval(info.st_mtim.tv_nsec) / 1_000_000_000))
        #endif
    }
}
