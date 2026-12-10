#if canImport(Darwin)
import Darwin
import Foundation
import PhotoCullCore
import PhotoCullImage
import PhotoCullServer

// RemoteLibraryClient.swift — the Mac's Home Server mode behind `LibraryClient`
// (docs/ARCHITECTURE.md §4.2).
//
// The library lives on another machine; the Mac keeps only what it needs to
// stay usable while that machine is away:
//
//   * `client.db` (`RemoteClientStore`, Slice 4a) — the change outbox and the
//     preview/original cache index, scoped per DEV/REAL mode under
//     `~/Library/Caches/PhotoCull/remote/<mode>/`. Nothing here reads or writes
//     `~/Pictures/PhotoCull`.
//   * `GET /api/events` — the live-sync stream (SSE), so a decision made on the
//     phone lands on the Mac without polling.
//
// What this covers: the session list/detail reads, the change outbox (a write is
// durable before it is sent, and a server refusal rolls the UI back), the
// preview/original caches, the change stream, Mac-triggered Finalize over HTTP,
// and (Slice 4c) the offline SD-card spool with its background uploader:
//
//   * `ingest` copies a card into `spool/<id>/` and records every file's
//     `(size, mtime, sha256)` there, so the card can be ejected in seconds. The
//     session is cullable from the spool while the host is away.
//   * The uploader (one task per client) declares each spool session on the
//     host, flushes that session's offline edits, sends previews → JPGs →
//     non-rejected RAWs, and evicts what the host verified: RAWs are deleted,
//     JPGs move into the bounded `cache/originals/` LRU so 1:1 zoom stays local.
//
// `mode` and `configuration` are whatever the client was built with: this
// client never opens the local library, so `configuration` is only carried for
// the Settings/UI code that asks every client the same question.
//
// Networking is deliberately boring: one ephemeral `URLSession` with the bearer
// token as a header, no cookie/urL cache (the caches here are files this client
// owns and indexes itself), and no redirects — a redirect would carry the token
// and a photo body somewhere the origin check never approved.

// MARK: - Errors

/// Failures specific to the Home Server client. A refusal the owner can act on
/// (`finalizeRefused`, the reason the server gave) uses `LibraryClientError`, so
/// the UI's existing handling of a refused finalize keeps working.
public enum RemoteLibraryError: Error, Equatable, Sendable, LocalizedError {
    /// Fixture runs never own a server: they are disposable and have no token.
    case fixtureUnsupported
    /// The typed origin is not one an origin of this mode may be.
    case invalidServer(String)
    /// The host answered, but not with a library this client may use.
    case healthMismatch(String)
    /// The host could not be reached and nothing cached describes the answer.
    case offline(sessionID: String)
    /// A non-2xx answer with the host's own message when it sent one.
    case serverError(status: Int, message: String)
    /// The bytes did not match the hash their ETag named.
    case hashMismatch(sessionID: String, stem: String)
    /// A path component the client is about to use in a cache or spool path is
    /// not a single plain component.
    case invalidComponent(String)

    public var errorDescription: String? {
        switch self {
        case .fixtureUnsupported:
            return "Home Server mode is not available in a fixture run."
        case let .invalidServer(reason):
            return reason
        case let .healthMismatch(reason):
            return reason
        case let .offline(sessionID):
            return sessionID.isEmpty
                ? "The Home Server is unreachable and nothing cached describes this."
                : "The Home Server is unreachable and session \(sessionID) is not cached."
        case let .serverError(_, message):
            return message
        case let .hashMismatch(_, stem):
            return "The full-resolution JPG of \(stem) did not match the hash the server named."
        case let .invalidComponent(value):
            return "Refused a path component for the local cache: \(value)"
        }
    }
}

// MARK: - Spool status

/// One spool session as Settings shows it (Slice 5): what was copied off a card,
/// how far the host's copy got, and why uploads stopped.
public struct RemoteSpoolStatus: Sendable, Equatable {
    public var id: String
    /// `YYYY-MM-DD` or `undated`, as the host will store it.
    public var date: String
    /// True once `POST /api/uploads/sessions` succeeded for it.
    public var registered: Bool
    /// Files copied off the card.
    public var files: Int
    /// Files the host verified (whether or not their spool copy is still here,
    /// so it includes `evicted`).
    public var uploaded: Int
    /// Files gone from the spool because their verified bytes are elsewhere: a
    /// RAW deleted, a JPG moved into `cache/originals/`.
    public var evicted: Int
    /// Why uploads are paused (a missing or tampered spool file), else nil.
    public var pausedError: String?

    public init(id: String, date: String, registered: Bool, files: Int, uploaded: Int,
                evicted: Int, pausedError: String?) {
        self.id = id
        self.date = date
        self.registered = registered
        self.files = files
        self.uploaded = uploaded
        self.evicted = evicted
        self.pausedError = pausedError
    }
}

// MARK: - The client

public final class RemoteLibraryClient: LibraryClient, @unchecked Sendable {
    public let configuration: PCConfig
    /// The mode this client was opened in. The origin check used it, and every
    /// answer is interpreted as that mode's library.
    public let mode: LibraryMode
    /// The checked origin (`https://…`, or `http://127.0.0.1:…` in DEV), with no
    /// path, user, query or fragment.
    public let origin: URL
    /// The private client database and its cache folders.
    public let store: RemoteClientStore

    private let originalsCapBytes: Int64
    private let previewsCapBytes: Int64
    private let log: @Sendable (String) -> Void
    private let session: URLSession

    /// The last server snapshot per session, for the times the host is away.
    /// The base snapshot (no outbox overlay) is kept, so a later flush that
    /// lands does not apply an edit twice.
    private let stateLock = NSLock()
    private var snapshots: [String: LibrarySessionSnapshot] = [:]
    /// The one background outbox retry task per client.
    private var retryTask: Task<Void, Never>?
    /// The one background uploader task per client (nil while it is not running).
    private var uploaderTask: Task<Void, Never>?
    /// Set by `kickUploader()`; cleared when the uploader starts a pass, so a kick
    /// that arrives mid-pass starts another one instead of being lost.
    private var uploadKick = false
    /// The uploader parked between passes; a kick, its timer, or `stop()`
    /// resumes it (exactly once: whoever takes it out of here resumes it).
    private var uploadWaiter: CheckedContinuation<Void, Never>?
    /// Every live `changes()` reader, so `stop()` can end them.
    private var readers: [UUID: (task: Task<Void, Never>, relay: ChangeRelay)] = [:]
    /// Set once by `stop()`: nothing new is started afterwards.
    private var stopped = false
    /// Whether `checkHealth()` passed since the last connection failure.
    private var healthVerified = false
    /// Whether the SSE reader has had a successful connect yet, so only a
    /// *re*connect says "refetch everything" (the bus has no replay).
    private var sawEventConnect = false

    /// Previews fetched concurrently when a session is opened: enough to hide
    /// the round trips, few enough to leave a phone on the same Wi-Fi alone.
    public static let previewWindow = 6
    /// Outbox retry backoff, in seconds: first wait, doubling, capped.
    public static let initialRetryDelay: Double = 2
    public static let maxRetryDelay: Double = 60
    /// SSE reconnect backoff, in seconds: first wait, doubling, capped.
    public static let initialReconnectDelay: Double = 1
    public static let maxReconnectDelay: Double = 30
    /// How long the uploader waits for a kick before trying the spool again.
    public static let uploadInterval: Double = 60
    /// How stale the host's reject set may get while RAWs are being sent.
    public static let rejectRecheckInterval: Double = 30
    /// The request timeout of one file upload: a RAW streams for a while, and
    /// the host hashes it before it answers.
    public static let fileUploadTimeout: Double = 300

    /// - Parameters:
    ///   - server: the server origin as the owner typed it (See
    ///     `WireValidation.serverOrigin` for what each mode accepts).
    ///   - token: the bearer token every `/api` route needs.
    ///   - mode: the process's mode; fixture is refused outright.
    ///   - configuration: carried for the UI; this client never opens it.
    ///   - store: the mode-scoped client database and cache root.
    ///   - originalsCapBytes: the LRU budget of `cache/originals/` (2 GiB by
    ///     default, as §4.2 documents).
    ///   - previewsCapBytes: the LRU budget of `cache/previews/` (2 GiB by
    ///     default, §4.2's "generous cap").
    ///   - log: where a retry that cannot make progress (and every reconnect)
    ///     is reported. Never a UI path.
    /// - Throws: `RemoteLibraryError.fixtureUnsupported` in fixture mode, and
    ///   `RemoteLibraryError.invalidServer` for an origin this mode refuses:
    ///   REAL needs `https`, DEV also accepts `http` on loopback only.
    public init(server: String, token: String, mode: LibraryMode,
                configuration: PCConfig, store: RemoteClientStore,
                originalsCapBytes: Int64 = 2 << 30,
                previewsCapBytes: Int64 = 2 << 30,
                log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        guard mode != .fixture else { throw RemoteLibraryError.fixtureUnsupported }
        guard let origin = WireValidation.serverOrigin(server, mode: mode) else {
            throw RemoteLibraryError.invalidServer(
                "Enter the server’s HTTPS origin (without a path). "
                + "DEV also allows HTTP on loopback.")
        }
        self.configuration = configuration
        self.mode = mode
        self.origin = origin
        self.store = store
        self.originalsCapBytes = max(0, originalsCapBytes)
        self.previewsCapBytes = max(0, previewsCapBytes)
        self.log = log
        let sessionConfig = URLSessionConfiguration.ephemeral
        // One request is one small answer or one JPEG: a stalled request is
        // retried, not waited on. No resource timeout, because the event stream
        // is deliberately long-lived.
        sessionConfig.timeoutIntervalForRequest = 20
        sessionConfig.urlCache = nil
        sessionConfig.httpAdditionalHeaders = ["Authorization": "Bearer \(token)"]
        self.session = URLSession(configuration: sessionConfig,
                                 delegate: RemoteNoRedirect(), delegateQueue: nil)
        // A previous run that died mid-ingest leaves `spool/.incoming-<uuid>/`:
        // it is not a session and never will be, so it is reported and left
        // alone rather than deleted under a task that may still be copying.
        sweepLeftoverIngest()
    }

    // MARK: - Lifecycle

    /// Ends this client for good (the app swapped it out): the uploader, the
    /// outbox retry and every event reader are cancelled, and the URLSession is
    /// invalidated — which is also what releases its delegate. Rows already in
    /// `client.db` stay; the next client picks them up.
    public func stop() {
        let (tasks, relays, waiter): ([Task<Void, Never>], [ChangeRelay],
                                      CheckedContinuation<Void, Never>?) = withStateLock {
            stopped = true
            let tasks = [uploaderTask, retryTask].compactMap { $0 } + readers.values.map(\.task)
            let relays = readers.values.map(\.relay)
            readers = [:]
            uploaderTask = nil
            retryTask = nil
            let waiter = uploadWaiter
            uploadWaiter = nil
            return (tasks, relays, waiter)
        }
        for task in tasks { task.cancel() }
        for relay in relays { relay.finish() }
        waiter?.resume()
        session.invalidateAndCancel()
    }

    private var isStopped: Bool { withStateLock { stopped } }

    deinit {
        session.invalidateAndCancel()
    }

    // MARK: - Health

    /// `GET /api/health`, checked before the client is used as a library: a
    /// host that does not serve API v2 or belongs to another mode would answer
    /// every later request in a way this client would misread (a DEV Mac
    /// culling a REAL library). Settings' "Save & Test" calls it directly; every
    /// other request goes through `requireHealth()`, so nothing is read, sent,
    /// uploaded or finalized against a host that has not passed it.
    public func checkHealth() async throws {
        let reply = try await sendUnchecked("GET", path: "/api/health")
        guard reply.status == 200 else { throw Self.remoteError(reply, context: "GET /api/health") }
        let health: HealthResponse
        do {
            health = try JSONDecoder().decode(HealthResponse.self, from: reply.body)
        } catch {
            throw RemoteLibraryError.healthMismatch(
                "This host does not speak the PhotoCull API: \(error.localizedDescription)")
        }
        guard health.ok else {
            throw RemoteLibraryError.healthMismatch("The host reports it is not healthy.")
        }
        guard health.api >= 2 else {
            throw RemoteLibraryError.healthMismatch(
                "This host serves API \(health.api); update it to serve API 2 or newer.")
        }
        let expected = mode == .dev ? "dev" : "real"
        guard health.mode == expected else {
            throw RemoteLibraryError.healthMismatch(
                "Library mode mismatch: the server is \(health.mode); no photos were sent.")
        }
        withStateLock { healthVerified = true }
    }

    /// The runtime gate behind every API request: one `checkHealth()` per
    /// connection. A transport failure or a dropped event stream forgets the
    /// verdict, because whatever answers next at this origin may be another
    /// host; a mismatch is logged and thrown, never sent past.
    private func requireHealth() async throws {
        if withStateLock({ healthVerified }) { return }
        do {
            try await checkHealth()
        } catch let error as RemoteLibraryError {
            if case .healthMismatch = error { log("health: \(error.localizedDescription)") }
            throw error
        }
    }

    private func forgetHealth() {
        withStateLock { healthVerified = false }
    }

    // MARK: - Sessions

    /// The open and recovering sessions the host lists, newest first — plus every
    /// spool session the host's list does not contain, so a shoot is cullable the
    /// moment it is copied off the card. When the host is unreachable the answer
    /// is the spool plus the snapshots this client remembered.
    ///
    /// The list body carries no per-photo decisions, so the outbox overlay cannot
    /// refine the *host's* counts; what an offline edit changes is what
    /// `session(id:)`, `apply` and an open session's row show. A spool session is
    /// different: its row is built here, so it always carries the overlay.
    public func sessions() async throws -> [LibrarySessionSummary] {
        let local = try spoolSummaries()
        do {
            let reply = try await send("GET", path: "/api/sessions")
            guard reply.status == 200 else {
                throw Self.remoteError(reply, context: "GET /api/sessions")
            }
            let body = try JSONDecoder().decode(SessionsResponse.self, from: reply.body)
            let remote = body.sessions.map { summary in
                LibrarySessionSummary(session: Self.record(summary),
                                      counts: SessionCullCounts(total: summary.total,
                                                                keep: summary.keep,
                                                                reject: summary.reject,
                                                                cropped: 0),
                                      upload: SessionUploadProgress(verified: summary.verified ?? 0,
                                                                    required: summary.required ?? 0))
            }
            return Self.merged(local: local, remote: remote)
        } catch {
            guard Self.isOffline(error) else { throw error }
            return Self.merged(local: local, remote: rememberedSummaries())
        }
    }

    /// The spool's sessions first (the shoot the owner just copied), then the
    /// host's own list, skipping any spool session the host already describes.
    private static func merged(local: [LibrarySessionSummary],
                               remote: [LibrarySessionSummary]) -> [LibrarySessionSummary] {
        let known = Set(remote.map(\.session.id))
        return local.filter { !known.contains($0.session.id) } + remote
    }

    public func session(id: String) async throws -> LibrarySessionSnapshot {
        let spool = spoolSession(id: id)
        // A session the host has not been told about yet can only be answered
        // from the spool: there is nothing to ask for.
        if let spool, !spool.registered {
            return try spoolSnapshot(spool)
        }
        let detail: SessionDetail
        do {
            detail = try await fetchDetail(id: id)
        } catch {
            // Away from the host, a session this client has already seen is
            // still cullable — from the cached previews and the outbox. A spool
            // session is cullable from the spool itself, warm and at 1:1.
            if Self.isOffline(error) {
                if let spool { return try spoolSnapshot(spool) }
                if let cached = cachedSnapshot(id: id) {
                    var snapshot = overlay(cached)
                    snapshot.assets = await previewAssets(sessionID: id,
                                                          stems: snapshot.photos.map(\.stem),
                                                          cachedOnly: true)
                    return snapshot
                }
            }
            throw error
        }
        remember(detail)
        var snapshot = overlay(Self.snapshot(from: detail))
        snapshot.assets = await sessionAssets(sessionID: id, stems: snapshot.photos.map(\.stem),
                                              spool: spool, cachedOnly: false)
        return snapshot
    }

    /// The display assets of a session the host describes. A spool session's
    /// bytes on this Mac come first — the host answers `404` for a preview it
    /// has not received yet, so a declared shoot would otherwise go blank
    /// mid-upload — and only the stems the spool no longer covers are asked of
    /// the preview cache (and, unless `cachedOnly`, the host).
    private func sessionAssets(sessionID: String, stems: [String], spool: RemoteSpoolSession?,
                               cachedOnly: Bool) async -> [String: LibraryImageAsset] {
        var local: [String: LibraryImageAsset] = [:]
        if let spool, let files = try? store.spoolFiles(sessionID: spool.id) {
            local = spoolAssets(sessionID: sessionID, files: files)
        }
        let remaining = stems.filter { local[$0] == nil }
        let fetched = await previewAssets(sessionID: sessionID, stems: remaining,
                                          cachedOnly: cachedOnly)
        return local.merging(fetched) { spoolAsset, _ in spoolAsset }
    }

    // MARK: - Changes

    /// Queue first, then send: the outbox is what makes an edit made without a
    /// connection survive the app closing, and it is what the retry task and the
    /// event stream's reconnect drain.
    ///
    /// The answer is always the session with the outbox laid over it, so an edit
    /// the host has not accepted yet is visible where the host's own answer
    /// would not show it.
    public func apply(changes: [PhotoCullCore.SessionChange],
                      sessionID: String) async throws -> LibrarySessionSnapshot {
        for change in changes {
            guard !change.stem.isEmpty else {
                throw LibraryStoreError.invalidValue("change needs a stem")
            }
            let value = try Self.jsonValue(for: change.value)
            try store.enqueueChange(sessionID: sessionID, stem: change.stem,
                                    field: change.field, valueJSON: value, at: change.at)
        }
        // A session the host has not been told about yet has nowhere to send a
        // change: the queue is durable, the answer is the spool snapshot with it
        // laid over, and the uploader flushes it after the declaration (which is
        // what makes an offline reject skip its RAW).
        let spool = spoolSession(id: sessionID)
        if let spool, !spool.registered {
            return try spoolSnapshot(spool)
        }
        guard let rows = try? store.pendingChanges(sessionID: sessionID), !rows.isEmpty else {
            // Nothing to send: the enqueued change lost to a newer queued one.
            if let cached = cachedSnapshot(id: sessionID) { return overlay(cached) }
            if let spool { return try spoolSnapshot(spool) }
            throw RemoteLibraryError.offline(sessionID: sessionID)
        }
        switch await flush(rows: rows, sessionID: sessionID) {
        case let .accepted(detail):
            remember(detail)
            var snapshot = overlay(Self.snapshot(from: detail))
            snapshot.assets = await sessionAssets(sessionID: sessionID,
                                                  stems: snapshot.photos.map(\.stem),
                                                  spool: spool, cachedOnly: true)
            return snapshot
        case let .refused(message):
            // The rows are already deleted — the host will never accept them —
            // and the UI rolls back on the thrown error.
            throw LibraryClientError.finalizeRefused(sessionID: sessionID, reason: message)
        case .transient:
            // The edit is safe in the outbox. Answer from memory when there is
            // one, and keep retrying in the background.
            scheduleOutboxRetry()
            if let cached = cachedSnapshot(id: sessionID) {
                var snapshot = overlay(cached)
                snapshot.assets = await sessionAssets(sessionID: sessionID,
                                                      stems: snapshot.photos.map(\.stem),
                                                      spool: spool, cachedOnly: true)
                return snapshot
            }
            if let spool { return try spoolSnapshot(spool) }
            throw RemoteLibraryError.offline(sessionID: sessionID)
        }
    }

    // MARK: - Images

    /// `.display` is the server's 2048 px preview in `cache/previews/`;
    /// `.original` is the verified full-res JPG in `cache/originals/`, which is
    /// an LRU cache with a byte budget. A cached file whose size/mtime still
    /// match its index row is a hit: no request at all. One whose stamp moved is
    /// hashed against the row: the same bytes stay a hit, anything else is
    /// dropped and fetched again in full.
    public func image(sessionID: String, stem: String,
                      variant: LibraryImageVariant) async throws -> LibraryImageAsset {
        // A spool photo's bytes are on this Mac until the host has verified
        // them; the host may not have a preview or original to serve yet.
        if spoolSession(id: sessionID) != nil,
           let files = try? store.spoolFiles(sessionID: sessionID) {
            let wanted = stem.uppercased()
            let mine = files.filter { $0.stem == wanted && (variant == .display || $0.kind == .jpg) }
            if let asset = spoolAssets(sessionID: sessionID, files: mine)[wanted] {
                return asset
            }
        }
        switch variant {
        case .display:
            return try await displayAsset(sessionID: sessionID, stem: stem)
        case .original:
            return try await originalAsset(sessionID: sessionID, stem: stem)
        }
    }

    // MARK: - Ingest

    /// Copy an SD card into the spool (docs/ARCHITECTURE.md §4.2, offline-capable
    /// ingest): `Ingest.run` groups the card by EXIF capture date into a fresh
    /// staging folder inside the client root, then each date folder becomes one
    /// spool session `<date>-<8 hex>` with every file's `(size, mtime, sha256)`
    /// recorded. The card can be ejected as soon as this returns.
    ///
    /// `Ingest.run` writes into `cfg.paths.inbox` and applies no mode gate of its
    /// own — `PCConfig.validate` and `LibraryMode.requireLibraryRoots` are what
    /// gate a *library*, and Home Server mode never opens one — so pointing the
    /// copy at `<client root>/spool/.incoming-<uuid>/` needs no allowance and
    /// leaves the REAL/DEV gate exactly as it was.
    public func ingest(source: URL?,
                       progress: @escaping @Sendable (IngestProgress) -> Void) async throws -> IngestResult {
        let incoming = store.spoolURL.appendingPathComponent(".incoming-\(UUID().uuidString)",
                                                            isDirectory: true)
        var staging = configuration
        staging.paths.inbox = incoming.path
        // A card copy blocks for as long as the card is slow: never on a
        // cooperative thread the rest of the app shares.
        let copied: IngestResult
        do {
            copied = try await Task.detached(priority: .userInitiated) {
                try Ingest.run(cfg: staging, source: source, onProgress: progress)
            }.value
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            throw error
        }
        var ids: [String] = []
        do {
            for date in copied.folders {
                let id = Self.newSessionID(date: date)
                let from = incoming.appendingPathComponent(date, isDirectory: true)
                let to = store.spoolURL.appendingPathComponent(id, isDirectory: true)
                try FileManager.default.moveItem(at: from, to: to)
                // Hashed outside the store lock: a card's bytes are read here,
                // never while another thread waits for the database.
                let files = try Self.spoolInputs(sessionID: id, folder: to, cfg: configuration)
                guard !files.isEmpty else {
                    try? FileManager.default.removeItem(at: to)
                    continue
                }
                do {
                    _ = try store.createSpoolSession(id: id, date: date, files: files)
                } catch {
                    // No rows means no session: a copy left behind would be an
                    // orphan nothing can list, upload or evict.
                    try? FileManager.default.removeItem(at: to)
                    throw error
                }
                ids.append(id)
            }
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            // Some dates may already be registered: the owner has to hear that
            // the card was partly taken, never that the ingest failed cleanly.
            guard ids.isEmpty else {
                throw LibraryClientError.ingestRegistrationFailed(
                    folders: ids, reason: error.localizedDescription)
            }
            throw error
        }
        try? FileManager.default.removeItem(at: incoming)
        // The host is told about the new sessions in the background: uploads do
        // not hold up the owner's culling.
        kickUploader()
        return IngestResult(copied: copied.copied, skipped: copied.skipped, folders: ids)
    }

    /// The id a date folder becomes on both sides: `<date>-<8 lowercase hex>`.
    /// The host's upload ids are folder names (`WireValidation.plainComponent`:
    /// no dot, no separator, no control byte), which this passes with room to
    /// spare, and the 8 hex digits keep two shoots on one calendar day apart.
    static func newSessionID(date: String) -> String {
        String(format: "%@-%08x", date, UInt32.random(in: UInt32.min...UInt32.max))
    }

    /// Every file of one date folder as a spool row, relative to `spool/`.
    private static func spoolInputs(sessionID: String, folder: URL,
                                    cfg: PCConfig) throws -> [RemoteSpoolFileInput] {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        let raw = cfg.rawExtSet
        var inputs: [RemoteSpoolFileInput] = []
        for name in names where !name.hasPrefix(".") {
            let url = folder.appendingPathComponent(name)
            let ext = (name as NSString).pathExtension
            guard !ext.isEmpty else { continue }
            let stem = String(name.dropLast(ext.count + 1))
            let kind: RemoteSpoolFileKind = raw.contains(ext.uppercased()) ? .raw : .jpg
            let stamp = try SyncHash.stamp(fileAt: url.path)
            inputs.append(RemoteSpoolFileInput(stem: stem, kind: kind, name: name,
                                               relPath: "\(sessionID)/\(name)",
                                               size: stamp.size, mtimeNS: stamp.mtimeNs,
                                               sha256: try SyncHash.hex(fileAt: url.path)))
        }
        return inputs
    }

    /// What Settings shows about the spool (Slice 5): one row per session, with
    /// the counts and the reason it stopped, if it did.
    public func spoolStatus() throws -> [RemoteSpoolStatus] {
        try store.spoolSessions().map { session in
            let files = try store.spoolFiles(sessionID: session.id)
            return RemoteSpoolStatus(id: session.id, date: session.date,
                                     registered: session.registered, files: files.count,
                                     uploaded: files.filter { $0.state != .pending }.count,
                                     evicted: files.filter { $0.state == .evicted }.count,
                                     pausedError: session.pausedError)
        }
    }

    /// Clears a session's tamper pause after re-checking every file it still has
    /// to send against its recorded sha256 (not only size and mtime). Throws,
    /// leaving the pause in place, while any such file is missing or differs:
    /// then the card has to be ingested again. Queued decisions are untouched.
    public func resumeSpoolSession(id: String) throws {
        let files = try store.spoolFiles(sessionID: id)
        for file in files where file.state == .pending {
            guard let url = spoolFileURL(relPath: file.relPath),
                  (try? SyncHash.hex(fileAt: url.path)) == file.sha256 else {
                throw RemoteLibraryError.invalidComponent(
                    "\(file.name) is missing or changed on the Mac; ingest the card again")
            }
            // Same bytes: adopt the file's current stamp so the size/mtime
            // check stops flagging a file whose timestamp alone changed.
            if let stamp = try? SyncHash.stamp(fileAt: url.path),
               stamp.size != file.size || stamp.mtimeNs != file.mtimeNS {
                try store.updateSpoolFileStamp(sessionID: id, stem: file.stem, kind: file.kind,
                                               mtimeNS: stamp.mtimeNs)
            }
        }
        _ = try store.setSpoolError(sessionID: id, error: nil)
        kickUploader()
    }

    /// Tells a previous run's unfinished staging folder apart from a session:
    /// `.incoming-*` is never a session id, so it is reported, not used.
    private func sweepLeftoverIngest() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: store.spoolURL.path)) ?? []
        for name in names.sorted() where name.hasPrefix(".incoming-") {
            log("spool: leaving \(name) alone (an earlier ingest did not finish)")
        }
    }

    // MARK: - Spool views

    private func spoolSession(id: String) -> RemoteSpoolSession? {
        ((try? store.spoolSessions()) ?? []).first { $0.id == id }
    }

    /// `<spool>/<relPath>`. The row's path is relative to `spool/` and was
    /// validated by the store (not absolute, no `..`), so the join is the
    /// containment check — every byte this client reads, moves or unlinks comes
    /// from a row it wrote, never from the host's data.
    private func spoolFileURL(relPath: String) -> URL? {
        guard !relPath.isEmpty, !relPath.hasPrefix("/"),
              !relPath.split(separator: "/").contains("..") else { return nil }
        return store.spoolURL.appendingPathComponent(relPath)
    }

    /// One spool session as the sidebar lists it: its photos are the files the
    /// Mac holds, its decisions are the outbox laid over "all undecided", and its
    /// upload badge counts the files the host has verified.
    private func spoolSummaries() throws -> [LibrarySessionSummary] {
        try store.spoolSessions().map { session in
            let snapshot = try spoolSnapshot(session, assets: false)
            return LibrarySessionSummary(session: snapshot.session, counts: snapshot.counts,
                                        upload: snapshot.upload)
        }
    }

    /// A spool session's own view of itself: every file as a complete slot on the
    /// Mac (its bytes are here, whatever the host has of them), the outbox laid
    /// over it, and — for a session opened for culling — where each photo's
    /// display bytes are.
    private func spoolSnapshot(_ session: RemoteSpoolSession,
                               assets: Bool = true) throws -> LibrarySessionSnapshot {
        let files = try store.spoolFiles(sessionID: session.id)
        let photos = Self.spoolPhotos(sessionID: session.id, files: files)
        let decisions = photos.map { DecisionRecord(stem: $0.stem) }
        let base = LibrarySessionSnapshot(
            session: SessionRecord(id: session.id, date: session.date, folderName: session.id,
                                   status: .open, rev: 0, createdAt: session.createdAt),
            photos: photos, decisions: decisions,
            counts: Self.counts(photos: photos, decisions: decisions),
            upload: Self.spoolUploadProgress(files))
        var snapshot = overlay(base)
        if assets { snapshot.assets = spoolAssets(sessionID: session.id, files: files) }
        return snapshot
    }

    /// One row per stem, its slots complete: the spool holds the bytes, so the
    /// host's per-file state is not what this view answers.
    private static func spoolPhotos(sessionID: String, files: [RemoteSpoolFile]) -> [PhotoRecord] {
        var stems: [String] = []
        for file in files where !stems.contains(file.stem) { stems.append(file.stem) }
        return stems.sorted().map { stem in
            let rows = files.filter { $0.stem == stem }
            let jpg = rows.first { $0.kind == .jpg }
            let raw = rows.first { $0.kind == .raw }
            return PhotoRecord(sessionID: sessionID, stem: stem,
                               jpgName: jpg?.name, jpgSize: jpg?.size, jpgSHA256: jpg?.sha256,
                               jpgMTimeNS: jpg?.mtimeNS,
                               jpgState: jpg == nil ? .missing : .complete,
                               jpgReceived: jpg?.size ?? 0,
                               rawName: raw?.name, rawSize: raw?.size, rawSHA256: raw?.sha256,
                               rawMTimeNS: raw?.mtimeNS,
                               rawState: raw == nil ? .missing : .complete,
                               rawReceived: raw?.size ?? 0)
        }
    }

    /// Verified = the host has the bytes (still in the spool, or evicted after
    /// verification); required = every file the card yielded.
    private static func spoolUploadProgress(_ files: [RemoteSpoolFile]) -> SessionUploadProgress {
        SessionUploadProgress(verified: files.filter { $0.state != .pending }.count,
                              required: files.count)
    }

    /// Where a spool photo's display bytes are now: the spool JPG, else its RAW,
    /// else the JPG this client moved into `cache/originals/` after the host
    /// verified it. A stem with none of those gets no asset.
    private func spoolAssets(sessionID: String,
                             files: [RemoteSpoolFile]) -> [String: LibraryImageAsset] {
        var assets: [String: LibraryImageAsset] = [:]
        for file in files.sorted(by: { $0.kind.rawValue < $1.kind.rawValue }) {
            guard assets[file.stem] == nil, file.state == .pending,
                  let url = spoolFileURL(relPath: file.relPath),
                  FileManager.default.fileExists(atPath: url.path) else { continue }
            assets[file.stem] = LibraryImageAsset(url: url)
        }
        for file in files where assets[file.stem] == nil {
            guard file.kind == .jpg,
                  let cached = cachedAsset(kind: .original, sessionID: sessionID,
                                           stem: file.stem) else { continue }
            assets[file.stem] = cached
        }
        return assets
    }

    /// The sessions this client saw before the host went away, as list rows.
    private func rememberedSummaries() -> [LibrarySessionSummary] {
        withStateLock {
            snapshots.values.map {
                LibrarySessionSummary(session: $0.session, counts: $0.counts, upload: $0.upload)
            }
        }
    }

    // MARK: - Uploader

    /// Starts (or nudges) the one background uploader. Kicked by an ingest, by an
    /// SSE connect — the host is obviously reachable — and by the uploader's own
    /// timer while spool sessions remain. A kick wakes a parked uploader at once.
    public func kickUploader() {
        let waiter: CheckedContinuation<Void, Never>? = withStateLock {
            guard !stopped else { return nil }
            uploadKick = true
            if uploaderTask == nil {
                uploaderTask = Task { [weak self] in
                    await self?.runUploader()
                    guard let self else { return }
                    let restart: Bool = self.withStateLock { () -> Bool in
                        self.uploaderTask = nil
                        // A kick that landed exactly as the task finished.
                        return self.uploadKick && !self.stopped
                    }
                    if restart, !Task.isCancelled { self.kickUploader() }
                }
            }
            let waiter = uploadWaiter
            uploadWaiter = nil
            return waiter
        }
        waiter?.resume()
    }

    private func runUploader() async {
        // Backoff while the host is unreachable; a kick (an SSE connect, an
        // ingest) cuts any wait short.
        var backoff = Self.initialRetryDelay
        while !Task.isCancelled {
            withStateLock { uploadKick = false }
            let sessions = (try? store.spoolSessions()) ?? []
            if sessions.isEmpty { return }
            let wait: Double
            if await uploadPass(sessions) {
                wait = Self.uploadInterval
                backoff = Self.initialRetryDelay
            } else {
                wait = backoff
                backoff = min(backoff * 2, Self.maxRetryDelay)
            }
            if Task.isCancelled { return }
            await waitForUploadKick(seconds: wait)
        }
    }

    /// Parks until a kick, `seconds`, or cancellation — whichever comes first.
    /// No polling: the kick resumes the parked continuation directly.
    private func waitForUploadKick(seconds: Double) async {
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.resumeUploadWaiter()
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let now: Bool = withStateLock {
                    if uploadKick || stopped || Task.isCancelled { return true }
                    uploadWaiter = continuation
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            resumeUploadWaiter()
        }
    }

    private func resumeUploadWaiter() {
        let waiter: CheckedContinuation<Void, Never>? = withStateLock {
            let waiter = uploadWaiter
            uploadWaiter = nil
            return waiter
        }
        waiter?.resume()
    }

    /// How one session's pass ended: carry on, stop this session, or stop the
    /// whole pass because the host could not be reached at all.
    private enum UploadStep { case go, stopped, offline }

    /// One pass over the spool; false when the host could not be reached.
    private func uploadPass(_ sessions: [RemoteSpoolSession]) async -> Bool {
        // Oldest first: the shoot that has waited longest reaches the host first.
        for session in sessions.reversed() {
            if Task.isCancelled { return true }
            if case .offline = await uploadSession(session) { return false }
        }
        return true
    }

    private func uploadSession(_ session: RemoteSpoolSession) async -> UploadStep {
        // 1. A paused session stays paused until the owner re-ingests the card.
        guard session.pausedError == nil else { return .stopped }
        guard let files = try? store.spoolFiles(sessionID: session.id) else { return .stopped }
        // Before anything at all is sent: the `(size, mtime)` on the row is the
        // only claim the host's verified bytes will have. A file that changed or
        // vanished on the Mac pauses the session instead of sending bytes the
        // manifest never declared — including a preview rendered from it, which
        // would otherwise reach the host ahead of the original it belongs to.
        if let damaged = Self.previewSources(files).values
            .first(where: { $0.state == .pending && !spoolFileIntact($0) }) {
            return pause(session, file: damaged)
        }

        // 2. Declare (or re-declare) the manifest. Idempotent on the host, so a
        // resumed uploader costs one small request per pass.
        switch await register(session, files: files) {
        case .offline: return .offline
        case .stopped: return .stopped
        case .go: break
        }

        // 3. Offline edits first: a reject made without a connection has to
        // reach the host before any RAW is sent, or a photo the owner threw away
        // would be uploaded anyway.
        if let rows = try? store.pendingChanges(sessionID: session.id), !rows.isEmpty {
            switch await flush(rows: rows, sessionID: session.id) {
            case let .accepted(detail):
                remember(detail)
            case let .refused(message):
                log("upload: \(session.id): the host refused \(rows.count) queued edit(s): \(message)")
            case .transient:
                log("upload: \(session.id): queued edits could not be sent; retrying later")
                return .offline
            }
        }

        // 4. Previews, so a phone can start culling while the originals come.
        switch await uploadPreviews(session, files: files) {
        case .offline: return .offline
        case .stopped: return .stopped
        case .go: break
        }

        // 5a. JPGs, always before their pair's RAW.
        switch await uploadFiles(session, kind: .jpg) {
        case .offline: return .offline
        case .stopped: return .stopped
        case .go: break
        }

        // 5b. RAWs — but only those the host does not hold as rejected, re-read
        // right before the phase because a decision may have moved meanwhile.
        let pendingRAWs = files.contains { $0.kind == .raw && $0.state == .pending }
        if pendingRAWs {
            switch await uploadFiles(session, kind: .raw) {
            case .offline: return .offline
            case .stopped: return .stopped
            case .go: break
            }
        }
        // 6. Nothing left to send: the rows stay until the host finalizes the
        // session, because its rejected RAWs are the owner's originals.
        return .go
    }

    private func register(_ session: RemoteSpoolSession,
                          files: [RemoteSpoolFile]) async -> UploadStep {
        var stems: [String] = []
        for file in files where !stems.contains(file.stem) { stems.append(file.stem) }
        let photos = stems.sorted().map { stem -> UploadPhotoBody in
            let rows = files.filter { $0.stem == stem }
            return UploadPhotoBody(stem: stem,
                                   jpg: rows.first { $0.kind == .jpg }.map(Self.declared),
                                   raw: rows.first { $0.kind == .raw }.map(Self.declared))
        }
        let manifest = UploadManifestBody(id: session.id, date: session.date, photos: photos)
        let body: Data
        do {
            body = try JSONEncoder().encode(manifest)
        } catch {
            log("upload: \(session.id): the manifest could not be encoded: "
                + error.localizedDescription)
            return .stopped
        }
        let reply: HTTPReply
        do {
            reply = try await send("POST", path: "/api/uploads/sessions", body: body)
        } catch {
            log("upload: \(session.id): \(error.localizedDescription)")
            return .offline
        }
        switch reply.status {
        case 200:
            _ = try? store.markSessionRegistered(id: session.id)
            return .go
        case 400, 409, 410:
            // The host will never accept this manifest (another declaration, an
            // unusable id or name, a session that is gone): retrying cannot
            // help, so the session is paused with the host's own words.
            let message = Self.message(reply)
                ?? "The host refused this session's upload manifest (HTTP \(reply.status))."
            _ = try? store.setSpoolError(sessionID: session.id, error: message)
            log("upload: \(session.id) paused: \(message)")
            return .stopped
        default:
            log("upload: \(session.id): the manifest answered HTTP \(reply.status); retrying later")
            return .offline
        }
    }

    private static func declared(_ file: RemoteSpoolFile) -> UploadFileBody {
        UploadFileBody(name: file.name, size: file.size, sha256: file.sha256, mtimeNS: file.mtimeNS)
    }

    /// The file a stem's preview is rendered from: its JPG, or its RAW when the
    /// stem has no JPG.
    private static func previewSources(_ files: [RemoteSpoolFile]) -> [String: RemoteSpoolFile] {
        var sources: [String: RemoteSpoolFile] = [:]
        for file in files {
            if sources[file.stem] == nil || (sources[file.stem]?.kind == .raw && file.kind == .jpg) {
                sources[file.stem] = file
            }
        }
        return sources
    }

    private func uploadPreviews(_ session: RemoteSpoolSession,
                                files: [RemoteSpoolFile]) async -> UploadStep {
        for (stem, file) in Self.previewSources(files).sorted(by: { $0.key < $1.key }) {
            if Task.isCancelled { return .stopped }
            guard !file.previewUploaded, file.state == .pending, spoolFileIntact(file),
                  let url = spoolFileURL(relPath: file.relPath) else { continue }
            let jpeg: Data
            do {
                // image-core renders the same 2048 px sRGB JPEG on both sides, so
                // the preview the phone sees is the one this Mac culled from.
                jpeg = try ImageCore.preview(try Data(contentsOf: url),
                                            maxEdge: UInt32(PreviewStore.maxPixel))
            } catch {
                // A source the core cannot render is not a reason to stop the
                // session: the host renders it from the original once that lands.
                log("upload: \(session.id)/\(stem): no preview available "
                    + "(\(error.localizedDescription))")
                continue
            }
            let reply: HTTPReply
            do {
                reply = try await send("PUT", path: "/api/uploads/sessions/"
                    + "\(try Self.component(session.id))/previews/\(try Self.component(stem))",
                    body: jpeg)
            } catch {
                log("upload: \(session.id)/\(stem): the preview could not be sent: "
                    + error.localizedDescription)
                return .offline
            }
            guard reply.status == 204 || reply.status == 200 else {
                log("upload: \(session.id)/\(stem): the preview answered HTTP \(reply.status)")
                continue
            }
            _ = try? store.markPreviewUploaded(sessionID: session.id, stem: stem)
            cachePreview(sessionID: session.id, stem: stem, jpeg: jpeg)
        }
        return .go
    }

    /// Keeps the preview this Mac rendered in the same `cache/previews/` file and
    /// `cache_index` row a downloaded one has, so opening the session never
    /// fetches its own bytes back from the host.
    private func cachePreview(sessionID: String, stem: String, jpeg: Data) {
        guard let relPath = try? cacheRelPath(kind: .preview, sessionID: sessionID, stem: stem),
              let destination = try? writeCacheFile(relPath: relPath, bytes: jpeg) else { return }
        _ = try? record(destination, kind: .preview, sessionID: sessionID, stem: stem,
                        relPath: relPath, bytes: jpeg, etag: "")
        evictPreviews()
    }

    /// Uploads one kind of a session's files, one at a time, oldest row first.
    /// A row already `uploaded` is included: its eviction is what a crash between
    /// the host's verification and the local move or unlink may have lost.
    private func uploadFiles(_ session: RemoteSpoolSession,
                            kind: RemoteSpoolFileKind) async -> UploadStep {
        guard let all = try? store.spoolFiles(sessionID: session.id) else { return .stopped }
        let todo = all.filter { $0.kind == kind && $0.state != .evicted }
        guard !todo.isEmpty else { return .go }
        // RAWs: the reject set is re-read before the phase and again whenever
        // it is older than `rejectRecheckInterval`, so a photo rejected on the
        // phone (or offline on this Mac) mid-upload stops its RAW being sent.
        var rejected: Set<String> = []
        var rejectsReadAt = Date.distantPast
        let server: [String: UploadFileStatusResponse]
        switch await serverFiles(sessionID: session.id) {
        case let .files(files): server = files
        case .gone: return .stopped
        case .offline: return .offline
        }
        for file in todo {
            if Task.isCancelled { return .stopped }
            // A RAW never goes before its pair's JPG is verified on the host: a
            // landed RAW with no JPG beside it is a pairing the host cannot fix.
            if kind == .raw,
               all.contains(where: { $0.stem == file.stem && $0.kind == .jpg && $0.state == .pending }) {
                continue
            }
            if kind == .raw, file.state == .pending {
                if Date().timeIntervalSince(rejectsReadAt) >= Self.rejectRecheckInterval {
                    switch await currentRejects(sessionID: session.id) {
                    case let .success(set):
                        rejected = set
                        rejectsReadAt = Date()
                    case let .failure(error):
                        log("upload: \(session.id): the host's rejects could not be read: "
                            + error.localizedDescription)
                        return Self.isOffline(error) ? .offline : .stopped
                    }
                }
                if rejected.contains(file.stem) { continue }
            }
            switch await uploadOne(session, file: file, server: server[file.name]) {
            case .offline: return .offline
            case .stopped: return .stopped
            case .go: continue
            }
        }
        return .go
    }

    /// The stems rejected now: the host's decisions with this Mac's unsent
    /// edits laid over them, so an offline reject counts before it is flushed.
    private func currentRejects(sessionID: String) async -> Result<Set<String>, any Error> {
        do {
            let detail = try await fetchDetail(id: sessionID)
            remember(detail)
            let snapshot = overlay(Self.snapshot(from: detail))
            return .success(Set(snapshot.decisions.filter { $0.decision == .reject }.map(\.stem)))
        } catch {
            return .failure(error)
        }
    }

    private func uploadOne(_ session: RemoteSpoolSession, file: RemoteSpoolFile,
                          server: UploadFileStatusResponse?) async -> UploadStep {
        // The host already verified these bytes: only the local eviction is left,
        // and the spool file may legitimately be gone already.
        if file.state == .uploaded { return finishUploaded(session, file: file) ? .go : .stopped }
        // The row's `(size, mtime)` is the whole claim: a file rewritten since the
        // copy would upload bytes the manifest does not describe.
        guard spoolFileIntact(file) else { return pause(session, file: file) }
        if server?.state != "complete" {
            guard let url = spoolFileURL(relPath: file.relPath) else { return .stopped }
            // §4.2: the bytes about to go must still be the ones whose sha256
            // the manifest declared, not only the same size and mtime.
            guard (try? SyncHash.hex(fileAt: url.path)) == file.sha256 else {
                return pause(session, file: file)
            }
            let offset = server?.received ?? 0
            guard offset >= 0, offset <= file.size,
                  let stream = Self.bodyStream(of: url, from: offset) else {
                return pause(session, file: file)
            }
            let reply: HTTPReply
            do {
                reply = try await send("PUT", path: "/api/uploads/sessions/"
                    + "\(try Self.component(session.id))/files/\(try Self.component(file.name))"
                    + "?offset=\(offset)",
                    bodyStream: stream, length: file.size - offset,
                    timeout: Self.fileUploadTimeout)
            } catch {
                log("upload: \(session.id)/\(file.name): \(error.localizedDescription)")
                return .offline
            }
            guard reply.status == 200 else {
                // A 409 (an offset that moved, a declaration that changed) is
                // retried next pass from a fresh status, never guessed at.
                log("upload: \(session.id)/\(file.name): the host answered HTTP \(reply.status)")
                return .stopped
            }
            guard let status = try? JSONDecoder().decode(UploadFileStatusResponse.self,
                                                         from: reply.body),
                  status.state == "complete" else {
                log("upload: \(session.id)/\(file.name): the host did not report the file complete")
                return .stopped
            }
        }
        return finishUploaded(session, file: file) ? .go : .stopped
    }

    /// One spool file from `offset` to its end, streamed from disk: a RAW is
    /// never held in memory, and the whole-file `URLSession.upload` would
    /// resend what the host already has.
    private static func bodyStream(of url: URL, from offset: Int64) -> InputStream? {
        guard let stream = InputStream(url: url) else { return nil }
        if offset > 0,
           !stream.setProperty(NSNumber(value: offset), forKey: .fileCurrentOffsetKey) {
            return nil
        }
        return stream
    }

    private enum ServerFiles {
        case files([String: UploadFileStatusResponse])
        /// The host answered, but not with this session's upload state.
        case gone
        case offline
    }

    private func serverFiles(sessionID: String) async -> ServerFiles {
        let reply: HTTPReply
        do {
            reply = try await send("GET",
                                   path: "/api/uploads/sessions/\(try Self.component(sessionID))")
        } catch {
            log("upload: \(sessionID): \(error.localizedDescription)")
            return .offline
        }
        guard reply.status == 200 else {
            log("upload: \(sessionID): the upload state answered HTTP \(reply.status)")
            return .gone
        }
        guard let body = try? JSONDecoder().decode(UploadSessionResponse.self, from: reply.body) else {
            log("upload: \(sessionID): the upload state could not be read")
            return .gone
        }
        var files: [String: UploadFileStatusResponse] = [:]
        for photo in body.photos {
            for file in [photo.jpg, photo.raw].compactMap({ $0 }) { files[file.name] = file }
        }
        return .files(files)
    }

    /// The host verified these bytes: record it, then evict the Mac's copy — a
    /// JPG into the bounded `cache/originals/` cache (so 1:1 zoom still needs no
    /// request), a RAW deleted outright (it is never displayed).
    private func finishUploaded(_ session: RemoteSpoolSession, file: RemoteSpoolFile) -> Bool {
        guard (try? store.markFileUploaded(sessionID: session.id, stem: file.stem,
                                           kind: file.kind)) != nil else { return false }
        switch file.kind {
        case .jpg:
            guard let relPath = try? cacheRelPath(kind: .original, sessionID: session.id,
                                                 stem: file.stem),
                  let source = spoolFileURL(relPath: file.relPath),
                  let destination = cacheFileURL(relPath: relPath) else { return false }
            // A move interrupted after its rename left the file in the cache: the
            // verified bytes are there, only the row is behind.
            // The host verified the bytes that were sent; the spool copy must
            // still be those bytes before it becomes the cached original. A
            // copy that differs is dropped instead: the cache re-fetches the
            // host's verified original on demand.
            if FileManager.default.fileExists(atPath: source.path),
               (try? SyncHash.hex(fileAt: source.path)) != file.sha256 {
                log("upload: \(session.id)/\(file.name): the spool copy no longer matches the "
                    + "verified hash; dropping it, the original will be re-fetched")
                try? FileManager.default.removeItem(at: source)
                _ = try? store.markFileEvicted(sessionID: session.id, stem: file.stem, kind: .jpg)
                return true
            }
            if FileManager.default.fileExists(atPath: source.path)
                || !FileManager.default.fileExists(atPath: destination.path) {
                do {
                    try FileManager.default.createDirectory(
                        at: destination.deletingLastPathComponent(),
                        withIntermediateDirectories: true)
                    // The verified bytes are the spool copy's, so a destination
                    // left by an interrupted move is simply replaced.
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: source, to: destination)
                } catch {
                    log("upload: \(session.id)/\(file.name): the verified JPG could not move "
                        + "into the cache: \(error.localizedDescription)")
                    return false
                }
            }
            if let stamp = try? SyncHash.stamp(fileAt: destination.path) {
                try? store.recordCacheEntry(kind: .original, sessionID: session.id, stem: file.stem,
                                            relPath: relPath, size: stamp.size,
                                            mtimeNS: stamp.mtimeNs, sha256: file.sha256,
                                            etag: Self.hashTag(file.sha256))
            }
            _ = try? store.markFileEvicted(sessionID: session.id, stem: file.stem, kind: .jpg)
            evictOriginals()
        case .raw:
            if let url = spoolFileURL(relPath: file.relPath) {
                try? FileManager.default.removeItem(at: url)
            }
            _ = try? store.markFileEvicted(sessionID: session.id, stem: file.stem, kind: .raw)
        }
        return true
    }

    /// The ETag spelling this client records for bytes it uploaded itself: the
    /// same `sha256-<hex>` a download's `normalizedETag` produces, so one cache
    /// row's validator reads the same whichever way its bytes arrived.
    private static func hashTag(_ sha256: String) -> String { "sha256-\(sha256)" }

    private func spoolFileIntact(_ file: RemoteSpoolFile) -> Bool {
        guard let url = spoolFileURL(relPath: file.relPath),
              let stamp = try? SyncHash.stamp(fileAt: url.path) else { return false }
        return stamp.size == file.size && stamp.mtimeNs == file.mtimeNS
    }

    private func pause(_ session: RemoteSpoolSession, file: RemoteSpoolFile) -> UploadStep {
        let reason = "\(file.name) changed or went missing on the Mac; re-ingest the card."
        _ = try? store.setSpoolError(sessionID: session.id, error: reason)
        log("upload: \(session.id) paused: \(reason)")
        return .stopped
    }

    /// Drops a finalized session's spool: the rows first (so a failed unlink is
    /// at worst a stray file, never a row whose files are gone), then every file
    /// the rows named and the folder they lived in. Everything comes from a row
    /// this client wrote, never from the host's data.
    private func dropSpool(sessionID: String) {
        let files = (try? store.spoolFiles(sessionID: sessionID)) ?? []
        _ = try? store.removeSpoolSession(id: sessionID)
        var folders: [String] = []
        for file in files {
            guard let url = spoolFileURL(relPath: file.relPath) else { continue }
            try? FileManager.default.removeItem(at: url)
            let folder = url.deletingLastPathComponent()
            guard folder.deletingLastPathComponent().standardizedFileURL
                    == store.spoolURL.standardizedFileURL,
                  !folders.contains(folder.lastPathComponent) else { continue }
            folders.append(folder.lastPathComponent)
        }
        for name in folders {
            guard name != ".", name != "..", !name.isEmpty, !name.hasPrefix(".") else { continue }
            let folder = store.spoolURL.appendingPathComponent(name, isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    // MARK: - Finalize

    /// The Finalize sheet's numbers and the consent baseline, from fresh server
    /// details. `fileIdentities` is empty on purpose: the Mac does not hold the
    /// session's files, so it cannot describe them — the server's own refusal
    /// checks are what stand between the sheet and the moves.
    public func finalizeSummary(sessionIDs: [String]) async throws -> [LibraryFinalizeSummary] {
        var summaries: [LibraryFinalizeSummary] = []
        summaries.reserveCapacity(sessionIDs.count)
        for id in sessionIDs {
            let detail = try await fetchDetail(id: id)
            remember(detail)
            summaries.append(Self.summary(from: detail))
        }
        return summaries
    }

    /// Mac-triggered Finalize in Home Server mode (§4.2): there is no local
    /// Finalize, so this is one request per session after the outbox is empty
    /// and the reviewed baseline still holds.
    ///
    /// `exportJPGs` and `cropMode` are **ignored**: the host owns the files, so
    /// its own finalize decides where keepers go and renders the edits on the
    /// server (`image-core`). The Mac cannot export or crop differently.
    ///
    /// `LibraryFinalizeOutcome.result` carries the host summary's counts: the
    /// photo counts of every session that committed (`keep` → archived, `reject`
    /// → trashed), with the file-level tallies the host does not report left at
    /// zero.
    public func finalize(_ request: LibraryFinalizeRequest) async throws -> LibraryFinalizeOutcome {
        guard !request.sessionIDs.isEmpty else {
            throw LibraryStoreError.invalidValue("no sessions to finalize")
        }
        var result = FinalizeResult(sessions: 0, archived: 0, trashed: 0, dumped: 0, cropped: 0,
                                   dumpFolder: "")
        var finalized: [SessionRecord] = []
        var firstError: (any Error)?
        for id in request.sessionIDs {
            do {
                let (record, summary) = try await finalizeOne(sessionID: id, request: request)
                finalized.append(record)
                result.sessions += 1
                result.archived += summary.keep
                result.trashed += summary.reject
                result.completedDates.append(record.folderName)
            } catch {
                firstError = firstError ?? error
                break
            }
        }
        // A run that stopped after some sessions were archived must report what
        // happened next to the failure; only a failure of the first session
        // reads as a plain refusal.
        if finalized.isEmpty, let firstError { throw firstError }
        return LibraryFinalizeOutcome(result: result, finalized: finalized,
                                      failure: firstError?.localizedDescription)
    }

    /// Home Server mode has no local session rows to forget: the server owns
    /// the folders and the list, so a folder the owner removed on the Mac is
    /// simply not part of this library.
    public func discardSessions(ids: [String]) async throws {}

    // MARK: - Live changes

    /// One SSE subscription per call: `GET /api/events` frames are mapped onto
    /// `LibraryChange` and yielded as they arrive. The reader reconnects with a
    /// capped backoff while the caller is iterating, and is cancelled when the
    /// consumer stops.
    public func changes() -> AsyncStream<LibraryChange> {
        // The same bounded relay as the local client: a consumer that falls
        // behind gets one `.resync`, never a silent gap.
        let relay = ChangeRelay(limit: LocalLibraryClient.changeBufferLimit)
        let key = UUID()
        let reader: Task<Void, Never> = Task { [weak self] in
            await self?.readEvents(into: relay)
        }
        let started: Bool = withStateLock { () -> Bool in
            guard !stopped else { return false }
            readers[key] = (task: reader, relay: relay)
            return true
        }
        if !started {
            reader.cancel()
            relay.finish()
        }
        return AsyncStream(unfolding: { await relay.next() }, onCancel: { [weak self] in
            self?.forgetReader(key)
            reader.cancel()
            relay.finish()
        })
    }

    private func forgetReader(_ key: UUID) {
        withStateLock { () -> Void in readers[key] = nil }
    }

    // MARK: - Detail mapping

    private func fetchDetail(id: String) async throws -> SessionDetail {
        let reply = try await send("GET", path: "/api/sessions/\(try Self.component(id))")
        guard reply.status == 200 else {
            throw Self.remoteError(reply, context: "session \(id)")
        }
        return try JSONDecoder().decode(SessionDetail.self, from: reply.body)
    }

    /// One wire detail as the client's own view. The Mac never resolves a
    /// photo by name here — its bytes come from the local cache — so the rows
    /// carry stems and slot states only.
    private static func snapshot(from detail: SessionDetail) -> LibrarySessionSnapshot {
        var photos: [PhotoRecord] = []
        var decisions: [DecisionRecord] = []
        photos.reserveCapacity(detail.photos.count)
        decisions.reserveCapacity(detail.photos.count)
        var verified = 0
        var required = 0
        for photo in detail.photos {
            let stem = photo.stem.uppercased()
            // The names are what the UI reads a RAW's extension from (the +RAW
            // badge); the bytes still come from this client's own cache, never
            // from a path built out of them. The EXIF summary is kept in the
            // store's own `exif_json` shape.
            photos.append(PhotoRecord(sessionID: detail.id, stem: stem,
                                      jpgName: photo.jpgName,
                                      jpgState: state(photo.jpgState),
                                      rawName: photo.rawName,
                                      rawState: state(photo.rawState),
                                      exifJSON: photo.exif.flatMap(exifJSON)))
            if photo.jpgState == "complete" { verified += 1 }
            if photo.rawState == "complete" { verified += 1 }
            if photo.jpgState != nil { required += 1 }
            if photo.rawState != nil, decision(photo.decision) != .reject { required += 1 }
            let stamps = photo.stamps
            decisions.append(DecisionRecord(
                stem: stem,
                decision: decision(photo.decision),
                decisionAt: stamps?.decision ?? 0,
                rotation: photo.rotation,
                rotationAt: stamps?.rotation ?? 0,
                crop: photo.crop.map { PhotoCullCore.CropRect(x: $0.x, y: $0.y,
                                                              w: $0.w, h: $0.h) },
                cropAt: stamps?.crop ?? 0,
                tilt: photo.tilt,
                tiltAt: stamps?.tilt ?? 0))
        }
        return LibrarySessionSnapshot(
            session: record(fromDetail: detail),
            photos: photos,
            decisions: decisions,
            counts: counts(photos: photos, decisions: decisions),
            upload: SessionUploadProgress(verified: verified, required: required))
    }

    /// A stem in a listed session exists on the host, so a slot state the body
    /// leaves out means "no such slot" (never "still arriving"): it reads as
    /// complete here. Whether the slot exists at all is what the upload rollup
    /// and `hasRaw` below use the body's optional fields for.
    private static func state(_ raw: String?) -> PhotoFileState {
        guard let raw else { return .complete }
        return PhotoFileState(rawValue: raw) ?? .complete
    }

    private static func exifJSON(_ summary: PhotoExifSummary) -> String? {
        guard let data = try? JSONEncoder().encode(summary) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func decision(_ value: DecisionValue) -> Decision {
        switch value {
        case .keep: return .keep
        case .reject: return .reject
        case .undecided: return .undecided
        }
    }

    /// The rollup the sidebar shows, from the detail itself: `cropped` is the
    /// store's rule (`crop_json IS NOT NULL`).
    private static func counts(photos: [PhotoRecord],
                               decisions: [DecisionRecord]) -> SessionCullCounts {
        var byStem: [String: DecisionRecord] = [:]
        for row in decisions { byStem[row.stem] = row }
        var keep = 0, reject = 0, cropped = 0
        for photo in photos {
            switch byStem[photo.stem]?.decision ?? .undecided {
            case .keep: keep += 1
            case .reject: reject += 1
            case .undecided: break
            }
            if byStem[photo.stem]?.crop != nil { cropped += 1 }
        }
        return SessionCullCounts(total: photos.count, keep: keep, reject: reject,
                                 cropped: cropped)
    }

    private static func record(_ summary: SessionSummary) -> SessionRecord {
        record(id: summary.id, date: summary.date, folder: summary.folder,
               status: summary.status, rev: summary.rev)
    }

    private static func record(fromDetail detail: SessionDetail) -> SessionRecord {
        record(id: detail.id, date: detail.date, folder: detail.folder,
               status: detail.status, rev: detail.rev)
    }

    private static func record(id: String, date: String, folder: String?,
                               status: String, rev: Int64) -> SessionRecord {
        SessionRecord(id: id, date: date, folderName: folder ?? id,
                      status: LibrarySessionStatus(rawValue: status) ?? .open,
                      rev: rev, createdAt: 0)
    }

    /// A Core `Session` built from the server's decisions, so Finalize's own
    /// edit rule (`FinalizeStemEdit.effective`) decides the edits it would move —
    /// the same helper the store-backed hosts use, never a copy.
    private static func sessionModel(from detail: SessionDetail) -> Session {
        var decisions: [String: Decision] = [:]
        var rotations: [String: Int] = [:]
        var crops: [String: PhotoCullCore.CropRect] = [:]
        var tilts: [String: Double] = [:]
        var stamps: [String: [SessionField: Int64]] = [:]
        for photo in detail.photos {
            let stem = photo.stem.uppercased()
            decisions[stem] = decision(photo.decision)
            if photo.rotation != 0 { rotations[stem] = photo.rotation }
            if let crop = photo.crop {
                crops[stem] = PhotoCullCore.CropRect(x: crop.x, y: crop.y, w: crop.w, h: crop.h)
            }
            if photo.tilt != 0 { tilts[stem] = photo.tilt }
            var row: [SessionField: Int64] = [:]
            if let value = photo.stamps?.decision, value > 0 { row[.decision] = value }
            if let value = photo.stamps?.rotation, value > 0 { row[.rotation] = value }
            if let value = photo.stamps?.crop, value > 0 { row[.crop] = value }
            if let value = photo.stamps?.tilt, value > 0 { row[.tilt] = value }
            if !row.isEmpty { stamps[stem] = row }
        }
        return Session(version: 1, decisions: decisions, lastIndex: 0, crops: crops,
                       tilts: tilts, rotations: rotations, stamps: stamps)
    }

    private static func summary(from detail: SessionDetail) -> LibraryFinalizeSummary {
        let record = record(fromDetail: detail)
        let session = sessionModel(from: detail)
        var decisions: [String: Decision] = [:]
        for photo in detail.photos { decisions[photo.stem.uppercased()] = session.get(photo.stem) }
        let edits = decisions.keys.reduce(into: [String: FinalizeStemEdit]()) { edits, stem in
            edits[stem] = FinalizeStemEdit.effective(in: session, stem: stem)
        }
        let consent = FinalizeConsentSnapshot(date: record.folderName, decisions: decisions,
                                              fileIdentities: [:], edits: edits)
        var keep = 0, reject = 0, undecided = 0, keepRAW = 0, rejectRAW = 0
        for photo in detail.photos {
            switch session.get(photo.stem) {
            case .keep:
                keep += 1
                if photo.hasRaw { keepRAW += 1 }
            case .reject:
                reject += 1
                if photo.hasRaw { rejectRAW += 1 }
            case .undecided:
                undecided += 1
            }
        }
        let stats = FinalizeStats(date: record.folderName, keep: keep, reject: reject,
                                  undecided: undecided, keepRAW: keepRAW, rejectRAW: rejectRAW)
        return LibraryFinalizeSummary(session: record, stats: stats, consent: consent)
    }

    // MARK: - Finalize plumbing

    /// One session of `finalize`, in §4.2's order: unsent edits first, then the
    /// reviewed baseline, then the request, then the caches.
    private func finalizeOne(sessionID: String,
                             request: LibraryFinalizeRequest) async throws
        -> (SessionRecord, SessionSummary) {
        // 1. Nothing may be archived while a Mac edit is still owed to the host.
        let rows: [RemoteOutboxChange]
        do {
            rows = try store.pendingChanges(sessionID: sessionID)
        } catch {
            throw LibraryClientError.finalizeRefused(
                sessionID: sessionID,
                reason: "Could not read this Mac's unsent edits (\(error.localizedDescription)); "
                    + "nothing was finalized.")
        }
        if !rows.isEmpty {
            switch await flush(rows: rows, sessionID: sessionID) {
            case let .accepted(detail):
                remember(detail)
            case let .refused(message):
                throw LibraryClientError.finalizeRefused(sessionID: sessionID, reason: message)
            case .transient:
                throw LibraryClientError.finalizeRefused(
                    sessionID: sessionID,
                    reason: "The Home Server is unreachable and this session has "
                        + "\(rows.count) unsent edit(s); retry once it is back.")
            }
            let remaining: [RemoteOutboxChange]
            do {
                remaining = try store.pendingChanges(sessionID: sessionID)
            } catch {
                throw LibraryClientError.finalizeRefused(
                    sessionID: sessionID,
                    reason: "Could not read this Mac's unsent edits (\(error.localizedDescription)); "
                        + "nothing was finalized.")
            }
            guard remaining.isEmpty else {
                throw LibraryClientError.finalizeRefused(
                    sessionID: sessionID,
                    reason: "This session still has \(remaining.count) unsent edit(s); "
                        + "retry once the Home Server has them.")
            }
        }

        // 2. What the owner reviewed must still be what would be archived.
        let detail = try await fetchDetail(id: sessionID)
        remember(detail)
        let record = Self.record(fromDetail: detail)
        let fresh = Self.summary(from: detail)
        if let expected = request.expectations[record.folderName],
           expected.date != record.folderName
            || expected.decisions != fresh.consent.decisions
            || expected.edits != fresh.consent.edits {
            throw LibraryClientError.finalizeRefused(
                sessionID: sessionID,
                reason: "Session \(record.folderName) changed since Finalize was opened; "
                    + "please review and confirm again.")
        }

        // 3. The host finalizes where the files live.
        let reply = try await send("POST",
                                   path: "/api/sessions/\(try Self.component(sessionID))/finalize",
                                   body: Data("{\"confirm\":true,\"rev\":\(detail.rev)}".utf8))
        switch reply.status {
        case 200:
            break
        case 500...:
            throw LibraryClientError.finalizeFailed(
                sessionID: sessionID, reason: Self.message(reply) ?? "Finalize failed on the host.")
        default:
            // 4xx: the host refused before moving anything, and it says why.
            throw LibraryClientError.finalizeRefused(
                sessionID: sessionID, reason: Self.message(reply) ?? "Finalize was refused.")
        }
        let summary: SessionSummary
        do {
            summary = try JSONDecoder().decode(SessionSummary.self, from: reply.body)
        } catch {
            throw LibraryClientError.finalizeFailed(
                sessionID: sessionID,
                reason: "The host finalized session \(record.folderName) but its answer "
                    + "could not be read: \(error.localizedDescription)")
        }

        // 4. Derived data only: the archive is the keepers' only copy, so the
        // caches and the spool copy of a session the host no longer has must go.
        purgeSessionCaches(sessionID: sessionID)
        dropSpool(sessionID: sessionID)

        var finalized = record
        finalized.status = LibrarySessionStatus(rawValue: summary.status) ?? .finalized
        finalized.rev = summary.rev
        finalized.finalizedAt = RemoteClientStore.nowMilliseconds()
        return (finalized, summary)
    }

    // MARK: - Caches

    /// The file a `cache_index.rel_path` names. The row's path is relative to
    /// `cache/` and was validated by the store (not absolute, no `..`), so the
    /// join is the containment check: every byte this client writes or unlinks
    /// is inside its own cache folder. Path prefixes are deliberately not
    /// compared: `/tmp` and `/private/tmp` are the same folder, and URL
    /// standardization picks one spelling for a directory URL and another for a
    /// file URL, which would refuse a perfectly contained path.
    private func cacheFileURL(relPath: String) -> URL? {
        guard !relPath.isEmpty, !relPath.hasPrefix("/"),
              !relPath.split(separator: "/").contains("..") else { return nil }
        return store.cacheURL.appendingPathComponent(relPath)
    }

    /// `<kind.directoryName>/<session>/<STEM>.jpg`, relative to `cache/`.
    private func cacheRelPath(kind: RemoteCacheKind, sessionID: String,
                              stem: String) throws -> String {
        try Self.requireComponent(sessionID)
        try Self.requireComponent(stem)
        return "\(kind.directoryName)/\(sessionID)/\(stem.uppercased()).jpg"
    }

    /// A cached file whose `(size, mtime)` still match its row. Touching it
    /// is what keeps a preview in use out of the LRU's way.
    private func cachedAsset(kind: RemoteCacheKind, sessionID: String, stem: String,
                            touch: Bool = true) -> LibraryImageAsset? {
        guard let entry = try? store.cacheEntry(kind: kind, sessionID: sessionID, stem: stem),
              let url = cacheFileURL(relPath: entry.relPath),
              let stamp = try? SyncHash.stamp(fileAt: url.path),
              stamp.size == entry.size, stamp.mtimeNs == entry.mtimeNS else { return nil }
        if touch {
            _ = try? store.touchCacheEntry(kind: kind, sessionID: sessionID, stem: stem)
        }
        return LibraryImageAsset(url: url, etag: entry.etag.isEmpty ? nil : entry.etag)
    }

    /// Writes one cache file: a temp name in the same folder, then `rename`, so
    /// a reader never sees a half-written JPEG and a crash leaves at worst a
    /// dot-file the next write overwrites.
    private func writeCacheFile(relPath: String, bytes: Data) throws -> URL {
        guard let destination = cacheFileURL(relPath: relPath) else {
            throw RemoteLibraryError.invalidComponent(relPath)
        }
        let folder = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temp = folder.appendingPathComponent(
            ".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        try bytes.write(to: temp)
        guard rename(temp.path, destination.path) == 0 else {
            let failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try? FileManager.default.removeItem(at: temp)
            throw failure
        }
        return destination
    }

    /// Records a written file and returns the asset a caller can decode. When
    /// the server sent no ETag the row keeps an empty one, which only means "no
    /// validator": the size/mtime identity is what makes it a hit.
    private func record(_ destination: URL, kind: RemoteCacheKind, sessionID: String,
                        stem: String, relPath: String, bytes: Data, etag: String) throws
        -> LibraryImageAsset {
        guard let stamp = try? SyncHash.stamp(fileAt: destination.path) else {
            throw RemoteLibraryError.invalidComponent(destination.path)
        }
        try store.recordCacheEntry(kind: kind, sessionID: sessionID, stem: stem,
                                   relPath: relPath, size: stamp.size, mtimeNS: stamp.mtimeNs,
                                   sha256: SyncHash.hex(bytes), etag: etag)
        return LibraryImageAsset(url: destination, etag: etag.isEmpty ? nil : etag)
    }

    private func removeCacheFile(relPath: String) {
        guard let url = cacheFileURL(relPath: relPath) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Forgets a session's previews and originals: rows first (in the store),
    /// then the bytes, so a failed unlink is a stray file rather than a cache
    /// hit for a session the host no longer has.
    private func purgeSessionCaches(sessionID: String) {
        if let paths = try? store.removeSessionCache(sessionID: sessionID) {
            for path in paths { removeCacheFile(relPath: path) }
        }
        withStateLock { snapshots[sessionID] = nil }
    }

    private func displayAsset(sessionID: String, stem: String) async throws -> LibraryImageAsset {
        let wanted = stem.uppercased()
        if let asset = cachedAsset(kind: .preview, sessionID: sessionID, stem: wanted)
            ?? revalidatedAsset(kind: .preview, sessionID: sessionID, stem: wanted) {
            return asset
        }
        let path = "/api/sessions/\(try Self.component(sessionID))/photos/"
            + "\(try Self.component(wanted))/preview"
        let reply: HTTPReply
        do {
            reply = try await send("GET", path: path)
        } catch {
            throw RemoteLibraryError.serverError(
                status: 0, message: "The Home Server is unreachable: \(error.localizedDescription)")
        }
        guard reply.status == 200 else {
            throw LibraryClientError.imageUnavailable(sessionID: sessionID, stem: stem,
                                                      variant: .display)
        }
        let relPath = try cacheRelPath(kind: .preview, sessionID: sessionID, stem: wanted)
        let destination = try writeCacheFile(relPath: relPath, bytes: reply.body)
        let asset = try record(destination, kind: .preview, sessionID: sessionID, stem: wanted,
                               relPath: relPath, bytes: reply.body, etag: reply.eTag ?? "")
        evictPreviews()
        return asset
    }

    private func originalAsset(sessionID: String, stem: String) async throws -> LibraryImageAsset {
        let wanted = stem.uppercased()
        if let asset = cachedAsset(kind: .original, sessionID: sessionID, stem: wanted)
            ?? revalidatedAsset(kind: .original, sessionID: sessionID, stem: wanted) {
            return asset
        }
        let path = "/api/sessions/\(try Self.component(sessionID))/photos/"
            + "\(try Self.component(wanted))/original"
        let reply: HTTPReply
        do {
            reply = try await send("GET", path: path)
        } catch {
            throw LibraryClientError.imageUnavailable(sessionID: sessionID, stem: stem,
                                                      variant: .original)
        }
        guard reply.status == 200 else {
            throw LibraryClientError.imageUnavailable(sessionID: sessionID, stem: stem,
                                                      variant: .original)
        }
        let bytes = reply.body
        let etag = reply.eTag ?? ""
        // `"sha256-<hex>"` names immutable bytes: check the download is exactly
        // those bytes before it can enter the cache or be decoded at 1:1.
        if etag.hasPrefix("sha256-") {
            let digest = SyncHash.hex(bytes)
            guard etag == "sha256-\(digest)" else {
                throw RemoteLibraryError.hashMismatch(sessionID: sessionID, stem: stem)
            }
        }
        let relPath = try cacheRelPath(kind: .original, sessionID: sessionID, stem: wanted)
        let destination = try writeCacheFile(relPath: relPath, bytes: bytes)
        let asset = try record(destination, kind: .original, sessionID: sessionID, stem: wanted,
                               relPath: relPath, bytes: bytes, etag: etag)
        evictOriginals()
        return asset
    }

    /// A cache row whose file's `(size, mtime)` no longer match: the bytes are
    /// hashed against the row's `sha256`. Same bytes (a copy, a touched mtime)
    /// re-stamp the row and stay a hit with no request. Anything else — the
    /// file deleted, or its bytes changed — drops the row and the file, so the
    /// caller fetches a clean copy without `If-None-Match`: a `304` would vouch
    /// for bytes this Mac no longer has.
    private func revalidatedAsset(kind: RemoteCacheKind, sessionID: String,
                                  stem: String) -> LibraryImageAsset? {
        guard let entry = try? store.cacheEntry(kind: kind, sessionID: sessionID, stem: stem) else {
            return nil
        }
        if let url = cacheFileURL(relPath: entry.relPath), !entry.sha256.isEmpty,
           (try? SyncHash.hex(fileAt: url.path)) == entry.sha256,
           let stamp = try? SyncHash.stamp(fileAt: url.path) {
            try? store.recordCacheEntry(kind: kind, sessionID: sessionID, stem: stem,
                                        relPath: entry.relPath, size: stamp.size,
                                        mtimeNS: stamp.mtimeNs, sha256: entry.sha256,
                                        etag: entry.etag)
            return LibraryImageAsset(url: url, etag: entry.etag.isEmpty ? nil : entry.etag)
        }
        if let path = try? store.removeCacheEntry(kind: kind, sessionID: sessionID, stem: stem) {
            removeCacheFile(relPath: path)
        }
        return nil
    }

    private func evictOriginals() {
        guard let evicted = try? store.evictLRU(kind: .original, maxBytes: originalsCapBytes) else {
            return
        }
        for path in evicted { removeCacheFile(relPath: path) }
    }

    /// `cache/previews/` has its own, generous budget (§4.2): every open
    /// session's previews fit, and only shoots nobody looked at age out.
    private func evictPreviews() {
        guard let evicted = try? store.evictLRU(kind: .preview, maxBytes: previewsCapBytes) else {
            return
        }
        for path in evicted { removeCacheFile(relPath: path) }
    }

    /// The display assets of a session: cached previews directly, missing ones
    /// downloaded with a small bounded fan-out. A photo whose preview cannot be
    /// had is absent, never replaced by another photo's bytes.
    private func previewAssets(sessionID: String, stems: [String],
                               cachedOnly: Bool) async -> [String: LibraryImageAsset] {
        var assets: [String: LibraryImageAsset] = [:]
        if cachedOnly {
            for stem in stems {
                if let asset = cachedAsset(kind: .preview, sessionID: sessionID, stem: stem) {
                    assets[stem] = asset
                }
            }
            return assets
        }
        await withTaskGroup(of: (String, LibraryImageAsset?).self) { group in
            var index = 0
            for _ in 0..<min(Self.previewWindow, stems.count) {
                let stem = stems[index]
                index += 1
                group.addTask {
                    (stem, try? await self.displayAsset(sessionID: sessionID, stem: stem))
                }
            }
            while let finished = await group.next() {
                if let asset = finished.1 { assets[finished.0] = asset }
                guard index < stems.count else { continue }
                let stem = stems[index]
                index += 1
                group.addTask {
                    (stem, try? await self.displayAsset(sessionID: sessionID, stem: stem))
                }
            }
        }
        return assets
    }

    // MARK: - Outbox

    private enum FlushOutcome {
        /// The host accepted the batch and answered with the authoritative detail.
        case accepted(SessionDetail)
        /// The host will never accept these rows: they are gone from the outbox.
        case refused(String)
        /// The host was unreachable: the rows stay queued for the retry task.
        case transient
    }

    /// Sends one session's queued rows. The rows were read before the request,
    /// so a row written while it was in flight is not among them and stays
    /// queued — `deleteChanges` only deletes the exact stamps and values it is
    /// given.
    private func flush(rows: [RemoteOutboxChange], sessionID: String) async -> FlushOutcome {
        guard !rows.isEmpty else { return .transient }
        let body: Data
        do {
            body = try Self.changesBody(rows)
        } catch {
            log("outbox: could not encode changes for \(sessionID): \(error.localizedDescription)")
            return .transient
        }
        let reply: HTTPReply
        do {
            reply = try await send("POST",
                                   path: "/api/sessions/\(try Self.component(sessionID))/changes",
                                   body: body)
        } catch is URLError {
            return .transient
        } catch {
            log("outbox: \(sessionID): \(error.localizedDescription)")
            return .transient
        }
        switch reply.status {
        case 200:
            deleteFlushed(rows)
            do {
                return .accepted(try JSONDecoder().decode(SessionDetail.self, from: reply.body))
            } catch {
                log("outbox: \(sessionID): the host's answer could not be read: "
                    + error.localizedDescription)
                return .transient
            }
        case 400, 409, 410:
            // The host will never accept these rows (the session is finalizing
            // or gone, or a change is invalid): keeping them would retry for
            // ever, so they are dropped and the caller rolls back.
            deleteFlushed(rows)
            return .refused(Self.message(reply)
                ?? "The host refused the change (HTTP \(reply.status)).")
        case 404 where isSpoolSession(sessionID):
            // The host has not registered this spool session yet: the uploader
            // declares it before it flushes, so the rows are still owed and stay
            // queued instead of being thrown away as refused.
            log("outbox: \(sessionID) is not on the host yet; kept \(rows.count) row(s) queued")
            return .transient
        default:
            // 5xx and the like: a transient host problem, not the outbox's
            // fault. Everything stays queued.
            log("outbox: \(sessionID): host answered HTTP \(reply.status); kept queued")
            return .transient
        }
    }

    private func deleteFlushed(_ rows: [RemoteOutboxChange]) {
        do {
            try store.deleteChanges(rows)
        } catch {
            log("outbox: could not delete \(rows.count) flushed row(s): \(error.localizedDescription)")
        }
    }

    /// The one background task per client: flush every session with pending
    /// rows, waiting 2 s → 60 s between attempts, and stop when the outbox is
    /// empty. The rows are already durable, so the only thing a wait costs is
    /// how soon the host hears about them.
    private func scheduleOutboxRetry() {
        // The task is created under the lock and does its own locking through
        // the synchronous helper: an `NSLock` taken from an async context is a
        // Swift 6 error, and none of these critical sections ever awaits.
        let alreadyRunning: Bool = withStateLock { () -> Bool in
            guard retryTask == nil, !stopped else { return true }
            // Weak between attempts: a client nobody holds any more is not
            // kept alive by its own retry loop.
            retryTask = Task { [weak self] in
                var delay = Self.initialRetryDelay
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard !Task.isCancelled, let self else { return }
                    await self.flushAllPending()
                    if self.flushableSessions().isEmpty { break }
                    delay = min(delay * 2, Self.maxRetryDelay)
                }
                guard let self else { return }
                let more: Bool = self.withStateLock { () -> Bool in
                    self.retryTask = nil
                    return !self.stopped
                }
                let pending = more && !self.flushableSessions().isEmpty
                // A row queued exactly as this task stopped still needs a drain.
                if pending, !Task.isCancelled { self.scheduleOutboxRetry() }
            }
            return false
        }
        _ = alreadyRunning
    }

    private func flushAllPending() async {
        for sessionID in flushableSessions() {
            guard let rows = try? store.pendingChanges(sessionID: sessionID), !rows.isEmpty else {
                continue
            }
            if case let .accepted(detail) = await flush(rows: rows, sessionID: sessionID) {
                remember(detail)
            }
        }
    }

    /// The sessions whose queued rows may be sent now: everything except a spool
    /// session the host has not been told about, whose edits only mean something
    /// after the uploader's declaration (and which the uploader flushes itself,
    /// in that order, so an offline reject skips its RAW).
    private func flushableSessions() -> [String] {
        guard let pending = try? store.pendingChanges() else { return [] }
        let unregistered = Set(((try? store.spoolSessions()) ?? [])
            .filter { !$0.registered }.map(\.id))
        var sessions: [String] = []
        for row in pending where !unregistered.contains(row.sessionID)
            && !sessions.contains(row.sessionID) {
            sessions.append(row.sessionID)
        }
        return sessions
    }

    private func isSpoolSession(_ id: String) -> Bool { spoolSession(id: id) != nil }

    /// A connect (or reconnect) is the natural moment to drain the outbox: the
    /// host is obviously reachable, and the bus replays nothing.
    private func kickOutboxFlush() {
        guard !isStopped else { return }
        Task { [weak self] in await self?.flushAllPending() }
    }

    /// The `POST /api/sessions/{id}/changes` body: the same `{changes:[…]}` the
    /// PWA sends, with each queued `value_json` embedded verbatim so the server
    /// sees exactly the value the client stored.
    private static func changesBody(_ rows: [RemoteOutboxChange]) throws -> Data {
        let changes: [[String: Any]] = rows.map { row in
            let value = (try? JSONSerialization.jsonObject(with: Data(row.valueJSON.utf8),
                                                          options: [.fragmentsAllowed]))
                ?? NSNull()
            return ["stem": row.stem, "field": row.field.rawValue,
                    "value": value, "at": row.at]
        }
        return try JSONSerialization.data(withJSONObject: ["changes": changes])
    }

    /// One Core change as the JSON the outbox and the host's `ChangePayload`
    /// both expect: a string for the decision, a number for the rotation and the
    /// tilt, the rectangle (or `null`) for the crop.
    private static func jsonValue(for value: PhotoCullCore.SessionChange.Value) throws -> String {
        let encoder = JSONEncoder()
        let data: Data
        switch value {
        case let .decision(decision):
            data = try encoder.encode(decision)
        case let .rotation(turns):
            data = try encoder.encode(turns)
        case let .crop(rect):
            data = try encoder.encode(rect)
        case let .tilt(degrees):
            data = try encoder.encode(degrees)
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Outbox overlay

    /// The server snapshot with this session's queued rows laid over it, field
    /// by field: a row wins when its stamp is at least the snapshot's for that
    /// field. The counts are then recomputed from the overlaid decisions, so an
    /// edit made offline still shows after a refetch of the host's older state.
    private func overlay(_ snapshot: LibrarySessionSnapshot) -> LibrarySessionSnapshot {
        let rows = (try? store.pendingChanges(sessionID: snapshot.session.id)) ?? []
        guard !rows.isEmpty else { return snapshot }
        let known = Set(snapshot.photos.map(\.stem))
        var byStem: [String: DecisionRecord] = [:]
        for row in snapshot.decisions { byStem[row.stem] = row }
        for row in rows where known.contains(row.stem) {
            var record = byStem[row.stem] ?? DecisionRecord(stem: row.stem)
            switch row.field {
            case .decision:
                guard let decision = Self.decode(String.self, row.valueJSON),
                      let value = Decision(rawValue: decision),
                      row.at >= record.decisionAt else { continue }
                record.decision = value
                record.decisionAt = row.at
            case .rotation:
                guard let turns = Self.decode(Double.self, row.valueJSON),
                      row.at >= record.rotationAt else { continue }
                record.rotation = Int(turns)
                record.rotationAt = row.at
            case .crop:
                guard row.at >= record.cropAt else { continue }
                if let rect = Self.decode(PhotoCullCore.CropRect.self, row.valueJSON) {
                    record.crop = rect
                } else {
                    record.crop = nil
                }
                record.cropAt = row.at
            case .tilt:
                guard let tilt = Self.decode(Double.self, row.valueJSON),
                      row.at >= record.tiltAt else { continue }
                record.tilt = tilt
                record.tiltAt = row.at
            }
            byStem[row.stem] = record
        }
        let decisions = snapshot.photos.map { byStem[$0.stem] ?? DecisionRecord(stem: $0.stem) }
        var overlaid = snapshot
        overlaid.decisions = decisions
        overlaid.counts = Self.counts(photos: snapshot.photos, decisions: decisions)
        return overlaid
    }

    /// A row exists only while the session is open. Rows for a stem the snapshot
    /// no longer has are left alone (the host decides) and simply not shown.
    private static func decode<T: Decodable>(_ type: T.Type, _ text: String) -> T? {
        try? JSONDecoder().decode(type, from: Data(text.utf8))
    }

    // MARK: - In-memory snapshots

    private func remember(_ detail: SessionDetail) {
        let snapshot = Self.snapshot(from: detail)
        withStateLock { snapshots[detail.id] = snapshot }
    }

    private func cachedSnapshot(id: String) -> LibrarySessionSnapshot? {
        withStateLock { snapshots[id] }
    }

    /// One synchronous critical section: no `await` is ever taken with the lock
    /// held, so an async caller can use it freely.
    private func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    // MARK: - SSE reader

    /// One subscription's reader: connect, parse frames, reconnect with backoff
    /// until the consumer stops iterating. A successful connect after the first
    /// yields `.resync` (the bus has no replay) and drains the outbox.
    private func readEvents(into continuation: ChangeRelay) async {
        var delay = Self.initialReconnectDelay
        // §3.1: while the stream is down, the session list's `rev`s stand in
        // for it. Nil until the first poll of an outage.
        var polledRevs: [String: Int64]?
        while !Task.isCancelled {
            let connected: Bool
            do {
                connected = try await streamEvents(into: continuation)
            } catch {
                if Task.isCancelled { return }
                log("events: \(error.localizedDescription); reconnecting in \(Int(delay))s")
                connected = false
            }
            if connected {
                polledRevs = nil
            } else if !Task.isCancelled {
                polledRevs = await pollRevs(previous: polledRevs, into: continuation)
            }
            // A host that answered and then dropped starts from the first wait,
            // so a flapping connection is not punished with minutes of silence.
            delay = connected ? Self.initialReconnectDelay
                : min(delay * 2, Self.maxReconnectDelay)
            if Task.isCancelled { return }
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
        }
    }

    /// One `rev` poll while the event stream is down: the first successful
    /// poll of an outage says `.resync` (what happened before it is unknown),
    /// later ones name each session whose `rev` moved, and a session that
    /// appeared or left the list is a `.resync` too. An unreachable host
    /// keeps the previous baseline.
    private func pollRevs(previous: [String: Int64]?,
                          into continuation: ChangeRelay) async -> [String: Int64]? {
        guard let reply = try? await send("GET", path: "/api/sessions"), reply.status == 200,
              let body = try? JSONDecoder().decode(SessionsResponse.self, from: reply.body) else {
            return previous
        }
        var revs: [String: Int64] = [:]
        for summary in body.sessions { revs[summary.id] = summary.rev }
        guard let previous, Set(previous.keys) == Set(revs.keys) else {
            continuation.push(.resync)
            return revs
        }
        for (id, rev) in revs.sorted(by: { $0.key < $1.key }) where previous[id] != rev {
            continuation.push(.sessionChanged(id: id, rev: rev))
        }
        return revs
    }

    /// Reads one connection until it ends: `true` once the host answered with a
    /// stream (however it ended), throws when no stream was had at all.
    private func streamEvents(into continuation: ChangeRelay) async throws -> Bool {
        try await requireHealth()
        // However this connection ends, the next one re-checks the host.
        defer { forgetHealth() }
        var request = URLRequest(url: try Self.url(path: "/api/events", origin: origin))
        request.httpMethod = "GET"
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RemoteLibraryError.serverError(status: 0,
                                                 message: "the event response is not HTTP")
        }
        guard http.statusCode == 200 else {
            throw RemoteLibraryError.serverError(status: http.statusCode,
                                                 message: "the event stream answered HTTP "
                                                     + "\(http.statusCode)")
        }
        let reconnected: Bool = withStateLock { () -> Bool in
            let seen = sawEventConnect
            sawEventConnect = true
            return seen
        }
        if reconnected {
            // Whatever happened while the stream was down is not replayed.
            continuation.push(.resync)
        }
        kickOutboxFlush()
        kickUploader()
        log("events: connected")

        // Frames are split on the blank line that ends them. They are read from
        // the byte stream rather than through `AsyncBytes.lines`, which would
        // keep the frame delimiter to itself: a frame's last line would then
        // never look complete to a line-at-a-time parser.
        var pending: [UInt8] = []
        for try await byte in bytes {
            if Task.isCancelled { return true }
            pending.append(byte)
            guard let end = Self.frameTerminator(ending: pending) else { continue }
            let frame = String(decoding: pending.dropLast(end), as: UTF8.self)
            pending.removeAll(keepingCapacity: true)
            handleFrame(frame, into: continuation)
        }
        return true
    }

    /// How many bytes end `pending` as an SSE frame terminator: a blank line,
    /// LF or CRLF. Nil while the frame is still arriving.
    private static func frameTerminator(ending pending: [UInt8]) -> Int? {
        let count = pending.count
        if count >= 2, pending[count - 1] == 0x0A, pending[count - 2] == 0x0A { return 2 }
        if count >= 3, pending[count - 1] == 0x0A, pending[count - 2] == 0x0D,
           pending[count - 3] == 0x0A {
            return 3
        }
        return nil
    }

    /// One complete frame: its `event:` name and `data:` payload. A `:` line is
    /// the heartbeat, not an event.
    private func handleFrame(_ frame: String,
                             into continuation: ChangeRelay) {
        var name = ""
        var data = ""
        for raw in frame.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(raw)
            if line.hasSuffix("\r") { line.removeLast() }
            if line.isEmpty || line.hasPrefix(":") { continue }
            if line.hasPrefix("event:") {
                name = line.dropFirst("event:".count).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
                if !data.isEmpty { data += "\n" }
                data += line.dropFirst("data:".count).trimmingCharacters(in: .whitespaces)
            }
        }
        if !name.isEmpty || !data.isEmpty {
            dispatch(event: name, data: data, into: continuation)
        }
    }

    private func dispatch(event name: String, data: String,
                          into continuation: ChangeRelay) {
        let payload = Data(data.utf8)
        switch name {
        case "session_updated":
            guard let body = try? JSONDecoder().decode(EventBody.self, from: payload),
                  let id = body.id else { return }
            continuation.push(.sessionChanged(id: id, rev: body.rev ?? 0))
        case "session_finalized":
            guard let body = try? JSONDecoder().decode(EventBody.self, from: payload),
                  let id = body.id else { return }
            // The host no longer serves its photos: drop what is cached for it
            // and the spool copy, whose rejected RAWs were the only bytes left.
            purgeSessionCaches(sessionID: id)
            dropSpool(sessionID: id)
            continuation.push(.sessionFinalized(id: id))
        case "upload_progress":
            guard let body = try? JSONDecoder().decode(EventBody.self, from: payload),
                  let id = body.id else { return }
            continuation.push(.uploadProgress(id: id,
                                               verified: body.verified ?? 0,
                                               required: body.required ?? 0))
        case "immich_updated":
            // The Immich frame is the only one with no session.
            guard let body = try? JSONDecoder().decode(EventBody.self, from: payload) else { return }
            continuation.push(.immichChanged(pending: body.pending ?? 0,
                                              failed: body.failed ?? 0))
        default:
            break
        }
    }

    /// The union of the fields the four `GET /api/events` frames carry; each
    /// case reads only the ones it documents.
    private struct EventBody: Decodable {
        var id: String?
        var rev: Int64?
        var verified: Int?
        var required: Int?
        var pending: Int64?
        var failed: Int64?
    }

    // MARK: - HTTP

    private struct HTTPReply {
        var status: Int
        var body: Data
        var eTag: String?
    }

    private func send(_ method: String, path: String, body: Data? = nil,
                      bodyStream: InputStream? = nil, length: Int64 = 0,
                      timeout: Double? = nil) async throws -> HTTPReply {
        try await requireHealth()
        return try await sendUnchecked(method, path: path, body: body, bodyStream: bodyStream,
                                       length: length, timeout: timeout)
    }

    private func sendUnchecked(_ method: String, path: String, body: Data? = nil,
                               bodyStream: InputStream? = nil, length: Int64 = 0,
                               timeout: Double? = nil) async throws -> HTTPReply {
        var request = URLRequest(url: try Self.url(path: path, origin: origin))
        request.httpMethod = method
        if let bodyStream {
            request.httpBodyStream = bodyStream
            request.setValue(String(length), forHTTPHeaderField: "Content-Length")
        } else {
            request.httpBody = body
        }
        if let timeout { request.timeoutInterval = timeout }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            forgetHealth()
            throw error
        }
        guard let http = response as? HTTPURLResponse else {
            throw RemoteLibraryError.serverError(status: 0, message: "the response is not HTTP")
        }
        return HTTPReply(status: http.statusCode, body: data,
                         eTag: http.value(forHTTPHeaderField: "ETag").map(Self.normalizedETag))
    }

    private static func url(path: String, origin: URL) throws -> URL {
        guard let url = URL(string: path, relativeTo: origin)?.absoluteURL else {
            throw RemoteLibraryError.invalidServer("Could not build a request URL for \(path).")
        }
        return url
    }

    /// The host's `{"error": "…"}` body when it sent one.
    private static func message(_ reply: HTTPReply) -> String? {
        struct ErrorBody: Decodable { var error: String }
        guard let body = try? JSONDecoder().decode(ErrorBody.self, from: reply.body),
              !body.error.isEmpty else { return nil }
        return body.error
    }

    private static func remoteError(_ reply: HTTPReply, context: String) -> RemoteLibraryError {
        .serverError(status: reply.status,
                     message: message(reply) ?? "\(context) answered HTTP \(reply.status).")
    }

    /// Strips a weak marker and quotes so a stored ETag has one spelling.
    private static func normalizedETag(_ value: String) -> String {
        var tag = value.trimmingCharacters(in: .whitespaces)
        if tag.hasPrefix("W/") {
            tag.removeFirst(2)
            tag = tag.trimmingCharacters(in: .whitespaces)
        }
        if tag.count >= 2, tag.hasPrefix("\""), tag.hasSuffix("\"") {
            tag = String(tag.dropFirst().dropLast())
        }
        return tag
    }

    /// A session id or stem used as one cache path component: a plain, single
    /// component (what the host's own rows always are).
    private static func component(_ value: String) throws -> String {
        try requireComponent(value)
        return value
    }

    /// The check alone, for a caller that does not need the value back.
    private static func requireComponent(_ value: String) throws {
        guard !value.isEmpty, value != ".", value != "..",
              !value.contains("/"), !value.contains("\\"), !value.contains("\0"),
              !value.utf8.contains(where: { $0 < 0x20 }) else {
            throw RemoteLibraryError.invalidComponent(value)
        }
    }

    private static func isOffline(_ error: any Error) -> Bool {
        if error is URLError { return true }
        if case let RemoteLibraryError.serverError(status, _) = error, status == 0 { return true }
        return false
    }
}
/// Never follow a redirect with the bearer token or a photo body.
private final class RemoteNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
#endif
