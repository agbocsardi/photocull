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
// The collaborators, one file each in this module:
//   * `RemoteHTTPTransport` — the one URLSession (no redirects, bearer token);
//   * `RemoteImageCache.swift` — `cache/previews/` and `cache/originals/`;
//   * `RemoteOutbox.swift` — queued edits, their flush, retry and overlay;
//   * `RemoteSpoolUploader.swift` — ingest, the spool's view, the uploader;
//   * `RemoteEventStream.swift` — the SSE reader and its `rev`-poll fallback;
//   * `RemoteDetailMapping.swift` — wire bodies → client snapshots.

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
    /// The client was stopped (the app swapped it out); it sends nothing more.
    case stopped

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
        case .stopped:
            return "This Home Server connection was closed."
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

    let originalsCapBytes: Int64
    let previewsCapBytes: Int64
    let log: @Sendable (String) -> Void
    let transport: RemoteHTTPTransport

    /// The last server snapshot per session, for the times the host is away.
    /// The base snapshot (no outbox overlay) is kept, so a later flush that
    /// lands does not apply an edit twice.
    let stateLock = NSLock()
    var snapshots: [String: LibrarySessionSnapshot] = [:]
    /// The one background outbox retry task per client.
    var retryTask: Task<Void, Never>?
    /// The one background uploader task per client (nil while it is not running).
    var uploaderTask: Task<Void, Never>?
    /// The uploader's wake-up: a kick, its timer or `stop()`. Its own object,
    /// so the parked uploader holds the signal and not the client.
    let uploadSignal = UploadSignal()
    /// The outbox drain a (re)connect started, so `stop()` can end it.
    var flushTask: Task<Void, Never>?
    /// Background preview warmer for large sessions (> `initialPreviewBatch` uncached).
    var previewWarmTask: Task<Void, Never>?
    var warmingSessionID: String?
    /// Every live `changes()` reader, so `stop()` can end them.
    var readers: [UUID: (task: Task<Void, Never>, relay: ChangeRelay)] = [:]
    /// Set once by `stop()`: nothing new is started afterwards.
    var stopped = false
    /// The lifecycle gate: `stop()` sets `stopped` holding it, and every
    /// mutation of `client.db`, the spool or the caches that follows an await
    /// runs inside it via `commit`. So once `stop()` returns, a retired client
    /// changes nothing the replacement client shares. Never held across an
    /// await; commits never nest (the primitives they call are ungated).
    let lifecycleLock = NSLock()
    /// Whether `checkHealth()` passed since the last connection failure.
    var healthVerified = false
    /// Whether the SSE reader has had a successful connect yet, so only a
    /// *re*connect says "refetch everything" (the bus has no replay).
    var sawEventConnect = false
    /// Event streams currently connected to the host. More than zero means the
    /// host is reachable and live changes are arriving.
    var liveEventStreams = 0

    /// True while an event stream is connected: the toolbar's "connected".
    public var isLive: Bool { withStateLock { liveEventStreams > 0 } }

    /// Previews fetched concurrently when a session is opened: enough to hide
    /// the round trips, few enough to leave a phone on the same Wi-Fi alone.
    public static let previewWindow = 6
    /// Maximum uncached previews awaited before opening a session; any remaining
    /// previews warm in the background and stream in via `.sessionChanged`.
    public static let initialPreviewBatch = 12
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
        self.transport = RemoteHTTPTransport(origin: origin, token: token)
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
        // Taking the gate waits for an in-progress commit to finish.
        lifecycleLock.lock()
        let (tasks, relays): ([Task<Void, Never>], [ChangeRelay]) = withStateLock {
            stopped = true
            let tasks = [uploaderTask, retryTask, flushTask, previewWarmTask].compactMap { $0 }
                + readers.values.map(\.task)
            let relays = readers.values.map(\.relay)
            readers = [:]
            uploaderTask = nil
            retryTask = nil
            flushTask = nil
            previewWarmTask = nil
            warmingSessionID = nil
            return (tasks, relays)
        }
        lifecycleLock.unlock()
        for task in tasks { task.cancel() }
        for relay in relays { relay.finish() }
        uploadSignal.stop()
        // Requests are refused from here on and in-flight ones cancelled; the
        // uploader and cache writers also check `isStopped` after each await,
        // so nothing reaches client.db or the caches through a late reply.
        transport.invalidate()
    }

    var isStopped: Bool { withStateLock { stopped } }

    /// Runs one synchronous mutation inside the lifecycle gate, or nothing
    /// (nil) when the client is stopped. Hashing and network stay outside.
    @discardableResult
    func commit<T>(_ body: () throws -> T) rethrows -> T? {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard !isStopped else { return nil }
        return try body()
    }

    /// The `rev` a client-made `sessionChanged` carries when only local asset
    /// paths moved (a spool JPG moved into the cache): above any host `rev`,
    /// so every UI refetches the session; nothing stores it as a revision.
    public static let assetsMovedRev = Int64.max

    /// Pushes a change to every live `changes()` subscriber.
    func publish(_ change: LibraryChange) {
        let relays = withStateLock { readers.values.map(\.relay) }
        for relay in relays { relay.push(change) }
    }

    /// The host confirmed (`410`) that a session is finalized: the same cleanup
    /// a `session_finalized` event does — its caches and spool copy go, and the
    /// UI hears it. Never inferred from a session merely missing from a list.
    func sessionGone(_ id: String) {
        let dropped: Void? = commit { () -> Void in
            log("session \(id) is finalized on the host; dropping its local copy")
            purgeSessionCaches(sessionID: id)
            dropSpool(sessionID: id)
        }
        guard dropped != nil else { return }
        publish(.sessionFinalized(id: id))
    }

    static func isGone(_ error: any Error) -> Bool {
        if case let RemoteLibraryError.serverError(status, _) = error, status == 410 { return true }
        return false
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
    func requireHealth() async throws {
        if withStateLock({ healthVerified }) { return }
        do {
            try await checkHealth()
        } catch let error as RemoteLibraryError {
            if case .healthMismatch = error { log("health: \(error.localizedDescription)") }
            throw error
        }
    }

    func forgetHealth() {
        withStateLock { healthVerified = false }
    }

    // MARK: - Immich queue

    /// `GET /api/immich/status`: the host's Immich queue depth and failed rows.
    /// Nil when the host has no Immich uploader (the route answers 404).
    public func immichStatus() async throws -> ImmichStatusResponse? {
        let reply = try await send("GET", path: "/api/immich/status")
        if reply.status == 404 { return nil }
        guard reply.status == 200 else {
            throw Self.remoteError(reply, context: "GET /api/immich/status")
        }
        return try JSONDecoder().decode(ImmichStatusResponse.self, from: reply.body)
    }

    /// `POST /api/immich/retry`: requeue every failed row; answers how many.
    public func retryImmich() async throws -> Int {
        let reply = try await send("POST", path: "/api/immich/retry")
        guard reply.status == 200 else {
            throw Self.remoteError(reply, context: "POST /api/immich/retry")
        }
        return try JSONDecoder().decode(ImmichRetryResponse.self, from: reply.body).requeued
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
        let weakSelf = WeakClient(self)
        let reader: Task<Void, Never> = Task {
            await Self.readEvents(client: weakSelf, into: relay)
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
        commit {
            purgeSessionCaches(sessionID: sessionID)
            dropSpool(sessionID: sessionID)
        }

        var finalized = record
        finalized.status = LibrarySessionStatus(rawValue: summary.status) ?? .finalized
        finalized.rev = summary.rev
        finalized.finalizedAt = RemoteClientStore.nowMilliseconds()
        return (finalized, summary)
    }
    // MARK: - In-memory snapshots

    func remember(_ detail: SessionDetail) {
        let snapshot = Self.snapshot(from: detail)
        withStateLock { snapshots[detail.id] = snapshot }
    }

    func cachedSnapshot(id: String) -> LibrarySessionSnapshot? {
        withStateLock { snapshots[id] }
    }

    /// One synchronous critical section: no `await` is ever taken with the lock
    /// held, so an async caller can use it freely.
    func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }
}
#endif
