import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import PhotoCullCore
import PhotoCullImmich

// ImmichUploader.swift — the one post-Finalize Immich uploader
// (docs/ARCHITECTURE.md §5).
//
// Both hosts (`photocull-serve` and Local Mac mode) drive the same SQLite
// `immich_queue` through this actor: Finalize inserts the rows, the uploader
// claims one row at a time — right before uploading it — and records the outcome
// on that row. It never reads `trash/`, never deletes an archived file and never
// touches the archive's contents.
//
// A claim is a lease whose value is also the claim's ownership token
// (`LibraryStore+ImmichQueue.swift`): every settle is conditional on the row
// still holding it, so a worker whose lease ran out can never overwrite the
// state of the worker that took the row over. It logs the lost claim instead.
// Claiming one row at a time keeps the lease describing a single transfer, which
// is what makes that window small in the first place.
//
// Failure handling is per file, so one unreadable photo cannot block the rest
// of the queue:
//   * a missing or unreadable archived file, and a permanent 4xx, mark only
//     that row `failed` with its reason;
//   * network errors, 5xx, 401/403/408/429 and a source that is merely busy
//     keep the row `pending` and back off exponentially (1–30 min) from the
//     moment the failure happened;
//   * a cancelled run gives its claim back untouched, so a restart or `stop()`
//     never loses a photo to a lease.
//
// JPG-only edited keepers keep their uncropped original in the archive and
// carry the edit on their row; the uploader renders it on demand with
// `image-core` (through `ImmichEdits`) into this uploader's own disposable
// folder under `<root>/.photocull/immich-tmp/` and sends the render under the
// archived JPG's own name, so Immich receives one JPG per photo. Only a render
// that can never succeed — the edit only describes those exact bytes — falls
// back to the archived JPG; a render that failed on the way to disk (full disk,
// a folder that cannot be created, a transient I/O error) keeps the row pending
// like any other transient failure, because the edit is still uploadable.
//
// Safety gates, unchanged from the app and the server: a fixture run never
// uploads, and any non-REAL build may only reach a loopback Immich. The API key
// is never logged and is scrubbed from everything recorded on a row.

/// The one call the uploader needs from Immich. `ImmichClient` is the
/// production implementation; the test suite passes a stub, so no suite ever
/// talks to a real server.
public protocol ImmichAssetSender: Sendable {
    func upload(fileAt file: URL, deviceAssetId: String,
                fileCreatedAt: Date, fileModifiedAt: Date,
                filename: String?) async throws
}

extension ImmichClient: ImmichAssetSender {}

/// The edit a JPG-only keeper carries in `immich_queue.edit_json`: the same
/// non-destructive crop, tilt and quarter turns a RAW-bearing keeper is rendered
/// with at Finalize time, kept as JSON because only the uploader needs the bytes.
///
/// Reading is lenient — a missing field is the identity, out-of-range values are
/// clamped, and text that is not an edit at all is `nil` — because an
/// unreadable edit must cost at most the edit, never the photo.
public struct ImmichEdit: Codable, Sendable, Equatable {
    public var crop: CropRect?
    /// Degrees, -45..45 (the culling UI's quarter-degree grid).
    public var tilt: Double
    /// Quarter turns, 0..3.
    public var quarterTurns: Int

    public init(crop: CropRect? = nil, tilt: Double = 0, quarterTurns: Int = 0) {
        self.crop = crop
        self.tilt = tilt
        self.quarterTurns = quarterTurns
    }

    /// True when the render would be the archived bytes themselves, so the
    /// uploader sends the archived JPG rather than copying it through image-core.
    public var isIdentity: Bool {
        (crop?.isFullFrame ?? true) && abs(tilt) < 0.05 && quarterTurns == 0
    }

    /// The stored spelling: sorted keys, like the store's crop JSON, so the same
    /// edit always writes the same text.
    public var json: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Decodes `edit_json`. `nil` for absent or unusable text; the archived JPG
    /// is then uploaded as it is.
    public static func decode(_ json: String?) -> ImmichEdit? {
        guard let json, let data = json.data(using: .utf8),
              var edit = try? JSONDecoder().decode(ImmichEdit.self, from: data) else { return nil }
        edit.tilt = edit.tilt.isFinite ? min(max(edit.tilt, -45), 45) : 0
        if abs(edit.tilt) < 0.05 { edit.tilt = 0 }
        edit.quarterTurns = ((edit.quarterTurns % 4) + 4) % 4
        // `clamped` is the same normalisation the culling UI applies: a crop
        // outside the frame is pulled back inside it, never rendered outside.
        edit.crop = edit.crop.map { $0.clamped(minSize: 0.01) }
        if edit.crop?.isFullFrame ?? false { edit.crop = nil }
        return edit
    }
}

public actor ImmichUploader {
    /// Why this host may not upload at all. Both rules are decided when the
    /// uploader is built, so a misconfigured host cannot start one.
    public enum Refusal: Error, Equatable, CustomStringConvertible, Sendable {
        /// Fixture runs are disposable: they never upload, ever.
        case fixture
        /// Outside REAL mode the Immich server must be on this Mac.
        case notLoopback(host: String)

        public var description: String {
            switch self {
            case .fixture:
                return "Immich uploads are unavailable in disposable fixture mode."
            case .notLoopback(let host):
                return "In a development build, Immich must run on this Mac: "
                    + "\(host) is not a loopback address. Use 127.0.0.1, ::1 or localhost."
            }
        }
    }

    /// What one pass did. A row is counted once, in the state it ended in.
    public struct PassResult: Sendable, Equatable {
        /// Rows taken out of the queue by this pass.
        public var claimed: Int = 0
        /// Rows Immich now holds.
        public var uploaded: Int = 0
        /// Rows given up on for good (`status = 'failed'`).
        public var failed: Int = 0
        /// Rows kept pending for another attempt.
        public var retrying: Int = 0
        /// Rows whose lease ran out while they were being uploaded, so another
        /// uploader owns them now and this pass could not record its outcome.
        /// Nothing was overwritten.
        public var lostClaims: Int = 0

        /// Nothing was due.
        public var nothingDue: Bool { claimed == 0 }
    }

    /// How long an idle worker waits before looking at the queue again.
    static let pollIntervalMilliseconds: Int64 = 60_000

    public let rootURL: URL
    /// The Immich origin this uploader was allowed to reach.
    public let origin: URL
    public let mode: LibraryMode

    private let store: LibraryStore
    private let sender: any ImmichAssetSender
    /// `<root>/archive`; a row's `archive_path` is relative to `archive/<date>/`.
    private let archiveRoot: URL
    /// This uploader's own folder under `<root>/.photocull/immich-tmp`: the
    /// disposable render and multipart spool. Held locked while the actor lives.
    private let workDirectory: ImmichWorkDirectory
    /// Held only to scrub it from anything logged or recorded.
    private let secret: String
    /// The clock every settle reads: the backoff starts when the failure
    /// happened, not when the claim was taken. Injectable so tests can move it.
    private let clock: @Sendable () -> Int64
    private let log: @Sendable (String) -> Void
    private var worker: Task<Void, Never>?

    /// Opens the queue of the library at `root` — its own `LibraryStore`
    /// connection, so the actor is one thread against the same WAL database the
    /// host's store uses.
    ///
    /// - Parameters:
    ///   - origin: the Immich origin; refused in DEV unless it is loopback.
    ///   - apiKey: the key, only used to build the client and to scrub errors.
    ///   - sender: a stub for tests; nil builds the real `ImmichClient` with
    ///     its multipart spool in this uploader's own folder.
    ///   - mode: the host's measured library mode, so the fixture and loopback
    ///     gates are decided on what the process actually is.
    ///   - clock: the wall clock, in Unix ms; tests pass a movable one.
    public init(root: URL, origin: URL, apiKey: String = "",
                sender: (any ImmichAssetSender)? = nil,
                mode: LibraryMode = LibraryMode.current,
                clock: @escaping @Sendable () -> Int64 = { LibraryStore.nowMilliseconds() },
                log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        if mode == .fixture { throw Refusal.fixture }
        if mode != .real, !ImmichOrigin.isLoopback(origin.host) {
            throw Refusal.notLoopback(host: origin.host ?? origin.absoluteString)
        }
        let scrubLog: @Sendable (String) -> Void = { text in
            log(ImmichSecret.scrub(text, secret: apiKey))
        }
        let temporary = root.appendingPathComponent(".photocull", isDirectory: true)
            .appendingPathComponent("immich-tmp", isDirectory: true)
        let work = try ImmichWorkDirectory(preparing: temporary, log: scrubLog)
        self.rootURL = root
        self.origin = origin
        self.mode = mode
        self.secret = apiKey
        self.workDirectory = work
        self.archiveRoot = root.appendingPathComponent("archive", isDirectory: true)
        self.store = try LibraryStore(root: root)
        self.clock = clock
        self.log = scrubLog
        self.sender = sender ?? ImmichClient(baseURL: origin, apiKey: apiKey,
                                             spoolDirectory: work.url)
    }

    // MARK: - Worker

    /// Starts uploading in the background and resumes everything the last run
    /// left pending. Idempotent.
    public func start() {
        guard worker == nil else { return }
        log("immich: uploading to \(origin.absoluteString) (\(mode))")
        worker = Task { [weak self] in await self?.run() }
    }

    /// Stops uploading. An in-flight transfer is cancelled, and the row this
    /// run had claimed is given back without an attempt charged, so the next
    /// `start()` (or the next host) picks it up immediately.
    public func stop() async {
        let active = worker
        worker = nil
        active?.cancel()
        await active?.value
    }

    private func run() async {
        while !Task.isCancelled {
            do {
                _ = try await uploadDue()
            } catch is CancellationError {
                return
            } catch {
                log("immich: pass failed: \(describe(error))")
            }
            let wait = nextWaitMilliseconds()
            do {
                try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000)
            } catch {
                return
            }
        }
    }

    /// How long to sleep: until the earliest pending row is due, but never so
    /// long that a finalize's fresh rows wait more than one poll interval.
    private func nextWaitMilliseconds() -> Int64 {
        guard let due = try? store.nextImmichRetryAt() else { return Self.pollIntervalMilliseconds }
        let remaining = due - clock()
        return min(max(remaining, 1_000), Self.pollIntervalMilliseconds)
    }

    // MARK: - One pass

    /// Uploads the rows that are due now, oldest retry time first, at most
    /// `limit` of them. Each row is claimed immediately before its own upload
    /// and settled on its own, so the lease only has to cover one transfer and
    /// one failure never stops the pass.
    @discardableResult
    public func uploadDue(limit: Int = 32) async throws -> PassResult {
        var result = PassResult()
        while result.claimed < limit {
            try Task.checkCancellation()
            guard let row = try store.claimImmichRow(now: clock()) else { break }
            result.claimed += 1
            do {
                switch try await upload(row) {
                case .uploaded: result.uploaded += 1
                case .failed: result.failed += 1
                case .retrying: result.retrying += 1
                case .lost: result.lostClaims += 1
                }
            } catch {
                // The row in flight was never settled: hand its claim back (the
                // attempt goes with it) so a cancelled or failed pass costs
                // nothing, and let the caller see why.
                release(row)
                throw error
            }
        }
        return result
    }

    private enum Outcome {
        case uploaded
        case failed
        case retrying
        /// The lease ran out mid-upload and another uploader owns the row now;
        /// this pass recorded nothing on it.
        case lost
    }

    /// One claimed row: resolve its file, upload it, record what happened.
    /// The row's `nextRetryAt` is the lease its claim wrote, and every settle
    /// below only writes while the row still holds it.
    private func upload(_ row: ImmichQueueRecord) async throws -> Outcome {
        let claim = row.nextRetryAt
        let label = "archive/\(row.date)/\(row.archivePath)"
        guard Self.isSafeRelativePath(row.archivePath) else {
            return try fail(row, claim, "not a path inside the archive: \(row.archivePath)")
        }
        let archived = archiveRoot.appendingPathComponent(row.date, isDirectory: true)
            .appendingPathComponent(row.archivePath)
        let modified: Date
        switch ImmichSourceProbe.inspect(archived) {
        case .readable(let stamp):
            modified = stamp
        case .transient:
            return try retry(row, claim, "cannot read \(label) just now")
        case .permanent:
            return try fail(row, claim, "cannot read \(label) (not a readable regular file)")
        }
        // Immich's capture time comes from the queue row, not from the file: an
        // edited JPG-only keeper must sort with its own shoot, not with the day
        // the render happened.
        let created = Date(timeIntervalSince1970: TimeInterval(row.captureMTime) / 1000)
        var source = archived
        var filename: String?
        var renderedFolder: URL?
        let edit = ImmichEdit.decode(row.editJSON)
        if row.editJSON != nil, edit == nil {
            // Nothing a re-run would read differently: the photo matters, the edit not.
            log("immich: \(label): edit_json is not an edit; uploading the archived JPG")
        }
        if let edit, !edit.isIdentity {
            do {
                let render = try render(edit, of: row, source: archived)
                source = render
                renderedFolder = render.deletingLastPathComponent()
                // The render stands in for the photo's JPG: same name, so Immich
                // shows one JPG beside the RAW rather than a second copy.
                filename = archived.lastPathComponent
            } catch {
                let reason = describe(error)
                // Only a render the input itself decides can never succeed — the
                // edit describes exactly these bytes (§5). A full disk, a folder
                // that cannot be created or a transient I/O error says nothing
                // about the photo, so the row waits for the disk instead of
                // giving up the edit and uploading the unedited original.
                guard ImagePipeline.isInputDecided(error) else {
                    return try retry(row, claim, "cannot render the edit: \(reason)")
                }
                log("immich: \(label): cannot render the edit "
                    + "(\(reason)); uploading the archived JPG")
            }
        }
        defer { if let renderedFolder { try? FileManager.default.removeItem(at: renderedFolder) } }
        do {
            try await sender.upload(fileAt: source, deviceAssetId: row.stem,
                                    fileCreatedAt: created, fileModifiedAt: modified,
                                    filename: filename)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let reason = describe(error)
            if Self.isTerminal(error, source: source) {
                return try fail(row, claim, reason)
            }
            return try retry(row, claim, reason)
        }
        // Immich v3 answers an upload with `created`/`duplicate` and no asset id;
        // the column stays ready for the id a later client reports.
        guard try store.markImmichUploaded(id: row.id, lease: claim, assetID: nil) else {
            log("immich: \(label): uploaded, but this claim had expired; "
                + "leaving the row to the uploader that owns it now")
            return .lost
        }
        log("immich: uploaded \(label)")
        return .uploaded
    }

    // MARK: - Settling

    private func fail(_ row: ImmichQueueRecord, _ claim: Int64, _ reason: String) throws -> Outcome {
        guard try store.markImmichFailedPermanently(id: row.id, lease: claim,
                                                   lastError: reason) else {
            log("immich: \(row.stem): this claim had expired; leaving the row to its new owner")
            return .lost
        }
        log("immich: \(row.stem): skipped for good: \(reason)")
        return .failed
    }

    /// Keeps the row pending, backing off from *now* — when the failure
    /// happened — rather than from the claim, so a slow upload that gives up
    /// does not produce a retry that is already due.
    private func retry(_ row: ImmichQueueRecord, _ claim: Int64, _ reason: String) throws -> Outcome {
        let now = clock()
        guard let at = try store.scheduleImmichRetry(id: row.id, lease: claim,
                                                    lastError: reason, now: now) else {
            log("immich: \(row.stem): this claim had expired; leaving the row to its new owner")
            return .lost
        }
        let seconds = max(0, at - now) / 1000
        log("immich: \(row.stem): retrying in \(seconds)s: \(reason)")
        return .retrying
    }

    private func release(_ row: ImmichQueueRecord) {
        do {
            guard try store.releaseImmichClaim(id: row.id, lease: row.nextRetryAt,
                                               now: clock()) else {
                log("immich: \(row.stem): this claim had expired; nothing to give back")
                return
            }
        } catch {
            log("immich: \(row.stem): cannot release the claim: \(describe(error))")
        }
    }

    // MARK: - Rendering

    /// Renders one edited keeper into this uploader's private folder and returns
    /// the JPEG. `ImmichEdits` stages the encode and renames it into place, so a
    /// failed render never leaves a partial file behind.
    private func render(_ edit: ImmichEdit, of row: ImmichQueueRecord,
                        source: URL) throws -> URL {
        let folder = workDirectory.url.appendingPathComponent("render-\(UUID().uuidString)",
                                                             isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let job = ImmichEdits.Job(date: row.date, stem: row.stem, source: source,
                                  destination: folder.appendingPathComponent(row.stem + "-edit.jpg"),
                                  crop: edit.crop, tilt: edit.tilt,
                                  quarterTurns: edit.quarterTurns)
        do {
            try ImmichEdits.render(job)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return job.destination
    }

    // MARK: - Status and retries

    /// Pending/done/failed counts for `GET /api/health` and `GET /api/immich/status`.
    public func status() throws -> ImmichQueueCounts {
        try store.immichQueueCounts()
    }

    /// Requeues every failed row — the API's "retry failed uploads" — and
    /// returns how many are pending again. They are due by this actor's own
    /// clock, like every other queue write it makes.
    @discardableResult
    public func retryFailed() throws -> Int {
        let count = try store.retryFailedImmichRows(now: clock())
        if count > 0 { log("immich: requeued \(count) failed upload(s)") }
        return count
    }

    // MARK: - Helpers

    /// Whether a failure can never succeed by retrying (docs/ARCHITECTURE.md §5):
    /// an unreadable local file, or a 4xx that is not 401, 403, 408 or 429.
    /// Transport errors, 5xx and those four statuses are worth another attempt.
    ///
    /// `ImmichError.file` covers both a source the multipart writer cannot read
    /// and a spool it cannot write, so it is terminal only while the source
    /// itself can never be read.
    private static func isTerminal(_ error: Error, source: URL) -> Bool {
        guard let immich = error as? ImmichError else {
            // Not an Immich failure: nothing the client produced is worth
            // retrying, and a bug must not spin the queue forever.
            return true
        }
        switch immich {
        case .file:
            if case .permanent = ImmichSourceProbe.inspect(source) { return true }
            return false
        case .transport, .unexpectedResponse:
            return false
        case .http(let status, _):
            return ImmichFailure.isTerminal(status: status)
        }
    }

    /// A row's `archive_path` must name a file under `archive/<date>/`: no
    /// absolute path and no `..` can walk out of the archive.
    private static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.isEmpty else { return false }
        return !parts.contains { $0 == ".." || $0 == "." }
    }

    /// The client's own wording, with the key scrubbed: it is logged and can
    /// become a row's `last_error`.
    private func describe(_ error: Error) -> String {
        let text = (error as? ImmichError)?.description ?? error.localizedDescription
        return ImmichSecret.scrub(text, secret: secret)
    }
}

// MARK: - The uploader's own folder

/// `flock`, bound directly: the Swift modules do not expose it on both hosts.
@_silgen_name("flock") private func immichFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// One uploader's private folder under `immich-tmp`, held open with an `flock`
/// on its `lock` file for as long as the uploader lives.
///
/// Renders and the client's multipart spools go inside it, so two uploaders over
/// the same library never share a file tree. The lock is what tells a later
/// startup which folders are abandoned: a `worker-` folder whose lock it can
/// take belongs to no live process and may be swept, while one that is locked
/// belongs to an uploader that is still working — its renders and spools are in
/// use, and sweeping them would break that upload. Anything else in `immich-tmp`
/// is not this uploader's to delete and is left alone.
private final class ImmichWorkDirectory: @unchecked Sendable {
    /// `<immich-tmp>/worker-<uuid>` — where this uploader writes.
    let url: URL
    private let lockFD: Int32

    /// Creates `immich-tmp` (mode 700) when needed, sweeps the folders a crash
    /// left there, then creates and locks this uploader's own folder. A sweep
    /// that cannot run is a log line, never a refusal: those folders are derived
    /// data, and uploading matters more than tidying them.
    init(preparing root: URL, log: @Sendable (String) -> Void) throws {
        do {
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            throw ImmichError.file("cannot create \(root.path): \(error.localizedDescription)")
        }
        Self.sweepAbandoned(in: root, log: log)
        url = root.appendingPathComponent("worker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let fd = open(url.appendingPathComponent("lock").path,
                      O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: url)
            throw ImmichError.file("cannot open the lock of \(url.path): \(reason)")
        }
        guard immichFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let reason = String(cString: strerror(errno))
            close(fd)
            try? FileManager.default.removeItem(at: url)
            throw ImmichError.file("cannot lock \(url.path): \(reason)")
        }
        lockFD = fd
    }

    deinit {
        // Dropping the lock is enough: the folder itself is left for the next
        // uploader's sweep, so a deinit that races an in-flight transfer can
        // never pull a file out from under it.
        close(lockFD)
    }

    /// Removes the `worker-` folders no live uploader holds, keeping the locked
    /// ones — another uploader's renders and spools are in use there.
    private static func sweepAbandoned(in root: URL, log: @Sendable (String) -> Void) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        var swept = 0
        func afterwards(_ folder: URL, _ name: String) {
            do {
                try FileManager.default.removeItem(at: folder)
                swept += 1
            } catch {
                log("immich: could not remove abandoned \(name): \(error.localizedDescription)")
            }
        }
        for name in names where name.hasPrefix("worker-") {
            let folder = root.appendingPathComponent(name)
            var info = stat()
            // lstat: a symlink is never followed, and never ours to remove.
            guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
            let fd = open(folder.appendingPathComponent("lock").path, O_RDWR | O_CLOEXEC)
            guard fd >= 0 else {
                // No lock file at all: the folder was never finished, so no
                // uploader can be using it. Any other error is not ours to judge.
                if errno == ENOENT { afterwards(folder, name) }
                continue
            }
            // The lock is held until the tree is gone, so no other uploader can
            // start using this folder in between. A locked folder is a live
            // uploader's: leave its renders and spools alone.
            if immichFlock(fd, LOCK_EX | LOCK_NB) == 0 { afterwards(folder, name) }
            close(fd)
        }
        if swept > 0 { log("immich: removed \(swept) abandoned Immich spool folder(s)") }
    }
}
