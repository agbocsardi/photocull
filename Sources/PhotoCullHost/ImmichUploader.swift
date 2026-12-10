import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import PhotoCullCore
import PhotoCullImmich
import PhotoCullServer

// ImmichUploader.swift — the one post-Finalize Immich uploader
// (docs/ARCHITECTURE.md §5).
//
// Both hosts (`photocull-serve` and Local Mac mode) drive the same SQLite
// `immich_queue` through this actor: Finalize inserts the rows, the uploader
// reads the next due row right before uploading it and records the outcome on
// that row. It never reads `trash/`, never deletes an archived file and never
// touches the archive's contents.
//
// **One uploader per library root.** `start`ing an uploader means holding an
// `flock` on `<root>/.photocull/immich.lock` for its whole lifetime; a second
// uploader — in this process or any other — fails to build with
// `Refusal.alreadyRunning` instead of racing the first. That single guarantee is
// what the queue is built on: a row needs no lease, no ownership token and no
// renewal, a "claim" is just reading the next due row, and a settle is a plain
// update by id. Nothing has to be handed back when a run stops, and a crash
// leaves a pending row the next uploader picks up immediately.
//
// Because `immich-tmp` is nobody else's while we hold the lock, the uploader
// wipes `<root>/.photocull/immich-tmp/` when it starts and recreates it: the
// folder only ever holds this uploader's disposable renders and the client's
// multipart spools.
//
// Failure handling is per file, so one unreadable photo cannot block the rest
// of the queue:
//   * a missing or unreadable archived file, and a permanent 4xx, mark only
//     that row `failed` with its reason;
//   * network errors, 5xx, 401/403/408/429, a render that failed and a source
//     that is merely busy keep the row `pending` and back off exponentially
//     (1–30 min) from the moment the failure happened;
//   * `attempts` counts failures only, so an upload that works first time, an
//     idle pass and a stopped run never charge a row anything.
//
// JPG-only edited keepers keep their uncropped original in the archive and
// carry the edit on their row; the uploader renders it on demand with
// `image-core` (through `ImmichEdits`) into `immich-tmp/` and sends the render
// under the archived JPG's own name, so Immich receives one JPG per photo. A
// render failure of any kind — the core refusing the edit, or the disk not
// taking it — is a normal retry with backoff, so the edit is not thrown away.
// Only after `renderFallbackAttempts` failed attempts does the archived JPG go
// up instead, with a log line saying so.
//
// Safety gates, unchanged from the app and the server: a fixture run never
// uploads, and any non-REAL build may only reach a loopback Immich. The API key
// is never logged and is scrubbed from everything recorded on a row.

/// The one call the uploader needs from Immich. `ImmichClient` is the
/// production implementation; the test suite passes a stub, so no suite ever
/// talks to a real server.
public protocol ImmichAssetSender: Sendable {
    /// Returns the asset id Immich reported, or nil when it reported none.
    func upload(fileAt file: URL, deviceAssetId: String,
                fileCreatedAt: Date, fileModifiedAt: Date,
                filename: String?) async throws -> String?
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
    /// `PhotoCullCore.CropRect`: `PhotoCullServer` has a wire twin of the same
    /// name, and the stored edit is the culling model's.
    public var crop: PhotoCullCore.CropRect?
    /// Degrees, -45..45 (the culling UI's quarter-degree grid).
    public var tilt: Double
    /// Quarter turns, 0..3.
    public var quarterTurns: Int

    public init(crop: PhotoCullCore.CropRect? = nil, tilt: Double = 0, quarterTurns: Int = 0) {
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
    /// Why this uploader will not run. All three are decided when it is built,
    /// so a misconfigured host or a second uploader cannot start one.
    public enum Refusal: Error, Equatable, CustomStringConvertible, Sendable {
        /// Fixture runs are disposable: they never upload, ever.
        case fixture
        /// Outside REAL mode the Immich server must be on this Mac.
        case notLoopback(host: String)
        /// Another uploader already holds this library's lock (`path`).
        case alreadyRunning(path: String)

        public var description: String {
            switch self {
            case .fixture:
                return "Immich uploads are unavailable in disposable fixture mode."
            case .notLoopback(let host):
                return "In a development build, Immich must run on this Mac: "
                    + "\(host) is not a loopback address. Use 127.0.0.1, ::1 or localhost."
            case .alreadyRunning(let path):
                return "Another Immich uploader is already running for this library "
                    + "(\(path) is locked)."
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

        /// Nothing was due.
        public var nothingDue: Bool { claimed == 0 }
    }

    /// How long an idle worker waits before looking at the queue again.
    static let pollIntervalMilliseconds: Int64 = 60_000
    /// How many times a row's edit must fail to render before the archived
    /// JPG goes up instead. Counted per row in this uploader's memory, apart
    /// from upload failures, so network trouble never spends the edit's
    /// budget; a restart only starts the count again (the edit is kept longer).
    public static let renderFallbackAttempts = 3

    public let rootURL: URL
    /// The Immich origin this uploader was allowed to reach.
    public let origin: URL
    public let mode: LibraryMode

    private let store: LibraryStore
    private let sender: any ImmichAssetSender
    /// The configured archive folder (`cfg.paths.archive`, `<root>/archive` by
    /// default); a row's `archive_path` is relative to `<archive>/<date>/`.
    private let archiveRoot: URL
    /// `<root>/.photocull/immich-tmp`: this uploader's disposable renders and the
    /// client's multipart spool, wiped and recreated when it starts.
    private let workDirectory: URL
    /// Held for the actor's lifetime: the one-uploader-per-root guarantee.
    private let rootLock: ImmichRootLock
    /// Held only to scrub it from anything logged or recorded.
    private let secret: String
    /// The clock every settle reads: the backoff starts when the failure
    /// happened, not when the row was read. Injectable so tests can move it.
    private let clock: @Sendable () -> Int64
    /// Live-sync notifications (§3.1): the queue's depth after every settle.
    /// nil in a host with no bus.
    /// Opt-in post-Immich archive pruning: when non-nil, archived files whose
    /// `immich_queue` rows are `done` with an `immich_asset_id` are unlinked
    /// once `completed_at` is at least this many days old (`0` = immediately).
    /// Nil keeps every archived file forever.
    private let archiveRetentionDays: Int?
    private let events: CullEventBus?
    private let log: @Sendable (String) -> Void
    private var worker: Task<Void, Never>?
    /// The worker's current backoff sleep, cancelled by `kick()` so a fresh
    /// finalize's rows are uploaded at once instead of up to a poll interval later.
    private var sleepTask: Task<Void, Never>?
    /// A `kick()` that arrived while no sleep was set (a pass running, or the
    /// loop between its pass and its sleep): the next sleep ends at once.
    private var kicked = false
    /// True while a pass runs. The actor is reentrant across the upload's
    /// await, so a second pass must not read the same pending row meanwhile.
    private var passRunning = false
    /// Render failures per queue row id (see `renderFallbackAttempts`).
    private var renderFailures: [Int64: Int] = [:]

    /// Opens the queue of the library at `root` — its own `LibraryStore`
    /// connection, so the actor is one thread against the same WAL database the
    /// host's store uses — and takes the root's uploader lock.
    ///
    /// - Parameters:
    ///   - origin: the Immich origin; refused in DEV unless it is loopback.
    ///   - archive: the library's configured archive folder (`cfg.paths.archive`);
    ///     nil means `<root>/archive`.
    ///   - apiKey: the key, only used to build the client and to scrub errors.
    ///   - sender: a stub for tests; nil builds the real `ImmichClient` with
    ///     its multipart spool in `immich-tmp`.
    ///   - mode: the host's measured library mode, so the fixture and loopback
    ///     gates are decided on what the process actually is.
    ///   - clock: the wall clock, in Unix ms; tests pass a movable one.
    ///   - events: the host's live-sync bus, notified after every settle.
    ///
    /// Throws `Refusal.alreadyRunning` when another uploader holds the root.
    public init(root: URL, origin: URL, archive: URL? = nil, apiKey: String = "",
                sender: (any ImmichAssetSender)? = nil,
                mode: LibraryMode = LibraryMode.current,
                archiveRetentionDays: Int? = nil,
                clock: @escaping @Sendable () -> Int64 = { LibraryStore.nowMilliseconds() },
                events: CullEventBus? = nil,
                log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        if mode == .fixture { throw Refusal.fixture }
        if mode != .real, !ImmichOrigin.isLoopback(origin.host) {
            throw Refusal.notLoopback(host: origin.host ?? origin.absoluteString)
        }
        let scrubLog: @Sendable (String) -> Void = { text in
            log(ImmichSecret.scrub(text, secret: apiKey))
        }
        let state = root.appendingPathComponent(".photocull", isDirectory: true)
        try ImmichRootLock.ensureDirectory(state)
        // The work dir is wiped below: `.photocull` must be the library's own
        // folder, never a symlink leading somewhere else.
        try ImmichRootLock.requireRealDirectory(state)
        let lock = try ImmichRootLock(directory: state)
        let work = state.appendingPathComponent("immich-tmp", isDirectory: true)
        try ImmichRootLock.resetWorkDirectory(work)
        self.rootURL = root
        self.origin = origin
        self.mode = mode
        self.secret = apiKey
        self.rootLock = lock
        self.workDirectory = work
        self.archiveRoot = archive ?? root.appendingPathComponent("archive", isDirectory: true)
        self.store = try LibraryStore(root: root)
        self.archiveRetentionDays = archiveRetentionDays
        self.clock = clock
        self.events = events
        self.log = scrubLog
        self.sender = sender ?? ImmichClient(baseURL: origin, apiKey: apiKey,
                                             spoolDirectory: work)
    }

    // MARK: - Worker

    /// Starts uploading in the background and resumes everything the last run
    /// left pending. Idempotent.
    public func start() {
        guard worker == nil else { return }
        log("immich: uploading to \(origin.absoluteString) (\(mode))")
        // `self` is held only for one pass at a time, so dropping the last
        // reference ends the uploader (and releases the root lock) even
        // without `stop()`.
        worker = Task { [weak self] in
            while !Task.isCancelled {
                guard let wait = await self?.runOnce() else { return }
                guard !Task.isCancelled else { return }
                // A cancellable sleep, so `kick()` ends it early and the loop
                // looks at the queue again; `stop()` cancels this task too.
                let sleep = Task { () -> Void in
                    try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000)
                }
                await self?.setSleeping(sleep)
                // The sleep is not a child of this task: cancel it with the
                // loop, so `stop()` (a SIGTERM) never waits out a poll interval.
                await withTaskCancellationHandler {
                    await sleep.value
                } onCancel: {
                    sleep.cancel()
                }
                await self?.setSleeping(nil)
            }
        }
    }

    /// Upload now instead of at the end of the current backoff. Called after a
    /// finalize committed fresh rows (§5); idempotent and harmless while a pass
    /// is running (the pass that follows picks up whatever it left).
    public func kick() {
        if let sleepTask { sleepTask.cancel() } else { kicked = true }
    }

    private func setSleeping(_ task: Task<Void, Never>?) {
        sleepTask = task
        if let task, kicked {
            kicked = false
            task.cancel()
        }
    }

    deinit {
        worker?.cancel()
        sleepTask?.cancel()
    }

    /// Stops uploading. An in-flight transfer is cancelled and its row stays
    /// pending with the attempt count it had: nothing was claimed, so there is
    /// nothing to give back and the next `start()` (or host) picks it up at once.
    public func stop() async {
        guard let active = worker else { return }
        active.cancel()
        // `worker` stays set until the old loop has exited, so a `start()`
        // meanwhile is a no-op instead of a second loop.
        await active.value
        if worker == active { worker = nil }
    }

    /// One pass; returns how long to sleep before the next.
    private func runOnce() async -> Int64 {
        // This pass reads whatever a kick so far announced.
        kicked = false
        do {
            _ = try await uploadDue()
        } catch is CancellationError {
            return 0
        } catch {
            log("immich: pass failed: \(describe(error))")
        }
        _ = pruneArchived()
        return nextWaitMilliseconds()
    }

    /// How long to sleep: until the earliest pending row is due, but never so
    /// long that a finalize's fresh rows wait more than one poll interval.
    private func nextWaitMilliseconds() -> Int64 {
        guard let due = try? store.nextImmichRetryAt() else { return Self.pollIntervalMilliseconds }
        let remaining = due - clock()
        return min(max(remaining, 1_000), Self.pollIntervalMilliseconds)
    }

    /// Prunes archived copies of confirmed Immich uploads when
    /// `archiveRetentionDays` is configured. Returns how many rows were pruned.
    @discardableResult
    public func pruneArchived() -> Int {
        guard let days = archiveRetentionDays else { return 0 }
        return ArchiveRetention.prune(store: store, archiveRoot: archiveRoot,
                                      days: days, now: clock(), log: log)
    }

    // MARK: - One pass

    /// Uploads the rows that are due now, oldest retry time first, at most
    /// `limit` of them. Each row is read immediately before its own upload and
    /// settled on its own, so one failure never stops the pass.
    @discardableResult
    public func uploadDue(limit: Int = 32) async throws -> PassResult {
        var result = PassResult()
        guard !passRunning else { return result }
        passRunning = true
        defer { passRunning = false }
        var settled = Set<Int64>()
        while result.claimed < limit {
            try Task.checkCancellation()
            guard let row = try store.nextDueImmichRow(now: clock()) else { break }
            // A row that did not settle would be due again at once; the pass
            // must not spin on it.
            guard settled.insert(row.id).inserted else { break }
            result.claimed += 1
            switch try await upload(row) {
            case .uploaded: result.uploaded += 1
            case .failed: result.failed += 1
            case .retrying: result.retrying += 1
            case .unsettled: break
            }
        }
        return result
    }

    private enum Outcome {
        case uploaded
        case failed
        case retrying
        /// The row was no longer pending when it was settled: nothing was
        /// recorded on it.
        case unsettled
    }

    /// One row: resolve its file, upload it, record what happened.
    private func upload(_ row: ImmichQueueRecord) async throws -> Outcome {
        let label = "archive/\(row.date)/\(row.archivePath)"
        guard Self.isSafeRelativePath(row.archivePath),
              Self.isSafeRelativePath(row.date), !row.date.contains("/") else {
            return try fail(row, "not a path inside the archive: \(label)")
        }
        let archived = archiveRoot.appendingPathComponent(row.date, isDirectory: true)
            .appendingPathComponent(row.archivePath)
        // Known gap (waived 2026-12-10, predates this code): the probe refuses only
        // a symlinked file, not a symlinked archive/<date> folder, so a folder that
        // is (or becomes) a symlink can send a file from outside the archive to Immich.
        let modified: Date
        switch ImmichSourceProbe.inspect(archived) {
        case .readable(let stamp):
            modified = stamp
        case .transient:
            return try retry(row, "cannot read \(label) just now")
        case .permanent:
            return try fail(row, "cannot read \(label) (not a readable regular file)")
        }
        // Immich's capture time comes from the queue row, not from the file: an
        // edited JPG-only keeper must sort with its own shoot, not with the day
        // the render happened.
        let created = Date(timeIntervalSince1970: TimeInterval(row.captureMTime) / 1000)
        var source = archived
        var filename: String?
        var render: URL?
        defer { if let render { try? FileManager.default.removeItem(at: render) } }
        let edit = ImmichEdit.decode(row.editJSON)
        if row.editJSON != nil, edit == nil {
            // Nothing a re-run would read differently: the photo matters, the edit not.
            log("immich: \(label): edit_json is not an edit; uploading the archived JPG")
        }
        if let edit, !edit.isIdentity {
            do {
                let rendered = try renderEdit(edit, of: row, source: archived)
                source = rendered
                render = rendered
                // The render stands in for the photo's JPG: same name, so Immich
                // shows one JPG beside the RAW rather than a second copy.
                filename = archived.lastPathComponent
            } catch {
                let reason = describe(error)
                renderFailures[row.id, default: 0] += 1
                // A failed render is an ordinary failed attempt: the edit is
                // still worth another try, whether the core refused it or the
                // disk did. Only once the row has failed enough times do the
                // archived bytes — which the edit describes — go up instead.
                guard let attempt = try store.scheduleImmichRetry(
                    id: row.id, lastError: "cannot render the edit: \(reason)", now: clock())
                else { return .unsettled }
                publishQueueDepth()
                guard renderFailures[row.id, default: 0] >= Self.renderFallbackAttempts else {
                    let seconds = max(0, attempt.nextRetryAt - clock()) / 1000
                    log("immich: \(label): retrying in \(seconds)s to render the edit: \(reason)")
                    return .retrying
                }
                log("immich: \(label): the edit failed to render "
                    + "\(renderFailures[row.id, default: 0]) times (\(reason)); uploading the archived JPG")
            }
        }
        let assetID: String?
        do {
            assetID = try await sender.upload(fileAt: source, deviceAssetId: row.stem,
                                              fileCreatedAt: created, fileModifiedAt: modified,
                                              filename: filename)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let reason = describe(error)
            if Self.isTerminal(error, source: source) {
                return try fail(row, reason)
            }
            return try retry(row, reason)
        }
        // Immich answers `created`/`duplicate` with the asset's id: kept for
        // future RAW+JPG stacking (§5).
        renderFailures[row.id] = nil
        guard try store.markImmichUploaded(id: row.id, assetID: assetID, now: clock()) else {
            log("immich: \(label): uploaded, but the row was already settled")
            return .unsettled
        }
        log("immich: uploaded \(label)")
        publishQueueDepth()
        return .uploaded
    }

    // MARK: - Settling

    private func fail(_ row: ImmichQueueRecord, _ reason: String) throws -> Outcome {
        guard try store.markImmichFailedPermanently(id: row.id, lastError: reason) else {
            log("immich: \(row.stem): the row was already settled")
            return .unsettled
        }
        log("immich: \(row.stem): skipped for good: \(reason)")
        publishQueueDepth()
        return .failed
    }

    /// Keeps the row pending, backing off from *now* — when the failure
    /// happened — so a slow upload that gives up does not produce a retry that
    /// is already due.
    private func retry(_ row: ImmichQueueRecord, _ reason: String) throws -> Outcome {
        let now = clock()
        guard let attempt = try store.scheduleImmichRetry(id: row.id, lastError: reason, now: now)
        else {
            log("immich: \(row.stem): the row was already settled")
            return .unsettled
        }
        let seconds = max(0, attempt.nextRetryAt - now) / 1000
        log("immich: \(row.stem): retrying in \(seconds)s: \(reason)")
        publishQueueDepth()
        return .retrying
    }

    /// §3.1: `immich_updated` after a row settled, so a connected UI sees the
    /// queue drain without polling. Best effort — a count read that fails only
    /// costs the notification.
    private func publishQueueDepth() {
        guard let events, let counts = try? store.immichQueueCounts() else { return }
        events.publish(.immichUpdated(pending: counts.pending, failed: counts.failed))
    }

    // MARK: - Rendering

    /// Renders one edited keeper into `immich-tmp` and returns the JPEG.
    /// `ImmichEdits` stages the encode under a temporary name in the same folder
    /// and renames it into place, so a failed render never leaves a partial file
    /// behind; the caller removes the render once the upload is done with it.
    private func renderEdit(_ edit: ImmichEdit, of row: ImmichQueueRecord,
                            source: URL) throws -> URL {
        let job = ImmichEdits.Job(
            date: row.date, stem: row.stem, source: source,
            destination: workDirectory.appendingPathComponent(row.stem + "-edit.jpg"),
            crop: edit.crop, tilt: edit.tilt, quarterTurns: edit.quarterTurns)
        try ImmichEdits.render(job)
        return job.destination
    }

    // MARK: - Status and retries

    /// Pending/done/failed counts for `GET /api/health` and `GET /api/immich/status`.
    public func status() throws -> ImmichQueueCounts {
        try store.immichQueueCounts()
    }

    /// Requeues every failed row — the API's "retry failed uploads" — and
    /// returns how many are pending again. They are due by this actor's own
    /// clock, like every other queue write it makes, and the worker is kicked
    /// so its next pass uploads them now; nothing here runs a pass of its own,
    /// which would race that loop.
    @discardableResult
    public func retryFailed() throws -> Int {
        let count = try store.retryFailedImmichRows(now: clock())
        if count > 0 {
            log("immich: requeued \(count) failed upload(s)")
            publishQueueDepth()
            kick()
        }
        return count
    }

    // MARK: - The API's view of the queue (§3.1)

    /// `GET /api/immich/status`: pending/done/failed counts plus the failed rows,
    /// so an owner can see why a photo never arrived without SSHing into the host.
    public func immichStatus() async throws -> ImmichStatusResponse {
        let counts = try status()
        let failed = try store.immichFailedRows(limit: ImmichStatusResponse.failedItemLimit)
        return ImmichStatusResponse(pending: Int(counts.pending), done: Int(counts.done),
                                    failed: Int(counts.failed),
                                    items: failed.map {
                                        ImmichFailedItem(stem: $0.stem, date: $0.date,
                                                         lastError: $0.lastError)
                                    })
    }

    /// `POST /api/immich/retry`: requeue every failed row, through this uploader
    /// so the retry is really attempted.
    public func retryFailedImmich() async throws -> Int {
        try retryFailed()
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

// MARK: - The API's queue

extension ImmichUploader: ImmichQueueHost {}

// MARK: - One uploader per library root

/// `flock`, bound directly: the Swift modules do not expose it on both hosts.
@_silgen_name("flock") private func immichFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// The library root's uploader lock: an `flock` on
/// `<root>/.photocull/immich.lock`, created when needed and held for as long as
/// the uploader lives.
///
/// This is the guarantee the whole queue rests on. There is exactly one uploader
/// per root, so a row needs no lease, no ownership token and no renewal, and
/// `immich-tmp` is nobody else's — which is why the holder wipes it when it
/// starts. A second uploader — another process, or the same one twice — cannot
/// take the lock and fails to build (`Refusal.alreadyRunning`) rather than
/// racing this one.
///
/// A lock file left behind by a crash holds no lock, so the next uploader takes
/// it as if it were new; nothing has to be cleaned up first.
private final class ImmichRootLock: @unchecked Sendable {
    private let fd: Int32

    /// Creates `<directory>` if it is not there (mode 700).
    static func ensureDirectory(_ directory: URL) throws {
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            throw ImmichError.file("cannot create \(directory.path): \(error.localizedDescription)")
        }
    }

    /// Refuses a path that is not a real directory (a symlink included).
    static func requireRealDirectory(_ directory: URL) throws {
        var st = stat()
        guard lstat(directory.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR else {
            throw ImmichError.file("\(directory.path) is not a plain directory")
        }
    }

    /// Wipes `immich-tmp` and recreates it empty (mode 700): the folder is the
    /// lock holder's alone, so whatever a crash left there is disposable.
    static func resetWorkDirectory(_ work: URL) throws {
        try? FileManager.default.removeItem(at: work)
        try ensureDirectory(work)
    }

    /// Takes `directory`'s uploader lock, or throws `Refusal.alreadyRunning`.
    init(directory: URL) throws {
        let path = directory.appendingPathComponent("immich.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw ImmichError.file("cannot open \(path): \(String(cString: strerror(errno)))")
        }
        guard immichFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw ImmichUploader.Refusal.alreadyRunning(path: path)
        }
        self.fd = fd
    }

    deinit {
        // Closing the descriptor releases the lock.
        close(fd)
    }
}
