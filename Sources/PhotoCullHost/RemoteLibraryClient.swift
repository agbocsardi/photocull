#if canImport(Darwin)
import Darwin
import Foundation
import PhotoCullCore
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
// What this slice covers: the session list/detail reads, the change outbox (a
// write is durable before it is sent, and a server refusal rolls the UI back),
// the preview/original caches, the change stream, and Mac-triggered Finalize
// over HTTP. The offline SD-card spool and its uploader are Slice 4c, so
// `ingest` refuses with a clear message rather than pretending.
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
    /// A path component the client is about to use in a cache path is not a
    /// single plain component.
    case invalidComponent(String)
    /// SD-card ingest is not part of this slice.
    case ingestUnsupported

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
        case .ingestUnsupported:
            return "SD-card ingest in Home Server mode comes in Slice 4c."
        }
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
    private let log: @Sendable (String) -> Void
    private let session: URLSession

    /// The last server snapshot per session, for the times the host is away.
    /// The base snapshot (no outbox overlay) is kept, so a later flush that
    /// lands does not apply an edit twice.
    private let stateLock = NSLock()
    private var snapshots: [String: LibrarySessionSnapshot] = [:]
    /// The one background outbox retry task per client.
    private var retryTask: Task<Void, Never>?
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

    /// - Parameters:
    ///   - server: the server origin as the owner typed it (See
    ///     `SyncStore.serverOrigin` for what each mode accepts).
    ///   - token: the bearer token every `/api` route needs.
    ///   - mode: the process's mode; fixture is refused outright.
    ///   - configuration: carried for the UI; this client never opens it.
    ///   - store: the mode-scoped client database and cache root.
    ///   - originalsCapBytes: the LRU budget of `cache/originals/` (2 GiB by
    ///     default, as §4.2 documents).
    ///   - log: where a retry that cannot make progress (and every reconnect)
    ///     is reported. Never a UI path.
    /// - Throws: `RemoteLibraryError.fixtureUnsupported` in fixture mode, and
    ///   `RemoteLibraryError.invalidServer` for an origin this mode refuses:
    ///   REAL needs `https`, DEV also accepts `http` on loopback only.
    public init(server: String, token: String, mode: LibraryMode,
                configuration: PCConfig, store: RemoteClientStore,
                originalsCapBytes: Int64 = 2 << 30,
                log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        guard mode != .fixture else { throw RemoteLibraryError.fixtureUnsupported }
        guard let origin = SyncStore.serverOrigin(server, mode: mode) else {
            throw RemoteLibraryError.invalidServer(
                "Enter the server’s HTTPS origin (without a path). "
                + "DEV also allows HTTP on loopback.")
        }
        self.configuration = configuration
        self.mode = mode
        self.origin = origin
        self.store = store
        self.originalsCapBytes = max(0, originalsCapBytes)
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
    }

    // MARK: - Health

    /// `GET /api/health`, checked before the client is used as a library: a
    /// host that does not serve API v2 or belongs to another mode would answer
    /// every later request in a way this client would misread (a DEV Mac
    /// culling a REAL library).
    public func checkHealth() async throws {
        let reply = try await send("GET", path: "/api/health")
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
    }

    // MARK: - Sessions

    /// The open and recovering sessions the host lists, newest first. The list
    /// body carries no per-photo decisions, so the outbox overlay cannot refine
    /// its counts; what an offline edit changes is what `session(id:)`,
    /// `apply` and the open session's row show.
    public func sessions() async throws -> [LibrarySessionSummary] {
        let reply = try await send("GET", path: "/api/sessions")
        guard reply.status == 200 else {
            throw Self.remoteError(reply, context: "GET /api/sessions")
        }
        let body = try JSONDecoder().decode(SessionsResponse.self, from: reply.body)
        return body.sessions.map { summary in
            LibrarySessionSummary(session: Self.record(summary),
                                  counts: SessionCullCounts(total: summary.total,
                                                            keep: summary.keep,
                                                            reject: summary.reject,
                                                            cropped: 0),
                                  upload: SessionUploadProgress(verified: summary.verified ?? 0,
                                                                required: summary.required ?? 0))
        }
    }

    public func session(id: String) async throws -> LibrarySessionSnapshot {
        let detail: SessionDetail
        do {
            detail = try await fetchDetail(id: id)
        } catch {
            // Away from the host, a session this client has already seen is
            // still cullable — from the cached previews and the outbox.
            guard Self.isOffline(error), let cached = cachedSnapshot(id: id) else { throw error }
            var snapshot = overlay(cached)
            snapshot.assets = await previewAssets(sessionID: id, stems: snapshot.photos.map(\.stem),
                                                  cachedOnly: true)
            return snapshot
        }
        remember(detail)
        var snapshot = overlay(Self.snapshot(from: detail))
        snapshot.assets = await previewAssets(sessionID: id, stems: snapshot.photos.map(\.stem),
                                              cachedOnly: false)
        return snapshot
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
        guard let rows = try? store.pendingChanges(sessionID: sessionID), !rows.isEmpty else {
            // Nothing to send: the enqueued change lost to a newer queued one.
            if let cached = cachedSnapshot(id: sessionID) { return overlay(cached) }
            throw RemoteLibraryError.offline(sessionID: sessionID)
        }
        switch await flush(rows: rows, sessionID: sessionID) {
        case let .accepted(detail):
            remember(detail)
            var snapshot = overlay(Self.snapshot(from: detail))
            snapshot.assets = await previewAssets(sessionID: sessionID,
                                                  stems: snapshot.photos.map(\.stem),
                                                  cachedOnly: true)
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
                snapshot.assets = await previewAssets(sessionID: sessionID,
                                                      stems: snapshot.photos.map(\.stem),
                                                      cachedOnly: true)
                return snapshot
            }
            throw RemoteLibraryError.offline(sessionID: sessionID)
        }
    }

    // MARK: - Images

    /// `.display` is the server's 2048 px preview in `cache/previews/`;
    /// `.original` is the verified full-res JPG in `cache/originals/`, which is
    /// an LRU cache with a byte budget. A cached file whose size/mtime still
    /// match its index row is a hit: no request at all. A recorded ETag is sent
    /// as `If-None-Match`, so a re-fetch of unchanged bytes is a `304`.
    public func image(sessionID: String, stem: String,
                      variant: LibraryImageVariant) async throws -> LibraryImageAsset {
        switch variant {
        case .display:
            return try await displayAsset(sessionID: sessionID, stem: stem)
        case .original:
            return try await originalAsset(sessionID: sessionID, stem: stem)
        }
    }

    // MARK: - Ingest

    public func ingest(source: URL?,
                       progress: @escaping @Sendable (IngestProgress) -> Void) async throws -> IngestResult {
        // Slice 4c: copy the card into `spool/` here, then upload previews, JPGs
        // and non-rejected RAWs. Refused loudly until then, never faked.
        throw RemoteLibraryError.ingestUnsupported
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
        let reader = Task { await self.readEvents(into: relay) }
        return AsyncStream(unfolding: { await relay.next() }, onCancel: {
            reader.cancel()
            relay.finish()
        })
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
            // The host only reports slot states, never the file names it keeps
            // them under: the Mac resolves bytes through its own cache, so the
            // names stay nil here.
            photos.append(PhotoRecord(sessionID: detail.id, stem: stem,
                                      jpgState: state(photo.jpgState),
                                      rawState: state(photo.rawState)))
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
        // caches of a session the host no longer has must go.
        purgeSessionCaches(sessionID: sessionID)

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
        if let asset = cachedAsset(kind: .preview, sessionID: sessionID, stem: wanted) {
            return asset
        }
        let entry = try? store.cacheEntry(kind: .preview, sessionID: sessionID, stem: wanted)
        let path = "/api/sessions/\(try Self.component(sessionID))/photos/"
            + "\(try Self.component(wanted))/preview"
        let reply: HTTPReply
        do {
            reply = try await send("GET", path: path, ifNoneMatch: entry?.etag)
        } catch {
            throw RemoteLibraryError.serverError(
                status: 0, message: "The Home Server is unreachable: \(error.localizedDescription)")
        }
        if reply.status == 304, let entry, let destination = cacheFileURL(relPath: entry.relPath),
           let stamp = try? SyncHash.stamp(fileAt: destination.path) {
            // The bytes on disk are the server's: only the local stamp moved
            // (a copy, a touched mtime), so re-validate the row and keep them.
            try? store.recordCacheEntry(kind: .preview, sessionID: sessionID, stem: wanted,
                                        relPath: entry.relPath, size: stamp.size,
                                        mtimeNS: stamp.mtimeNs, sha256: entry.sha256,
                                        etag: entry.etag)
            return LibraryImageAsset(url: destination, etag: entry.etag.isEmpty ? nil : entry.etag)
        }
        guard reply.status == 200 else {
            throw LibraryClientError.imageUnavailable(sessionID: sessionID, stem: stem,
                                                      variant: .display)
        }
        let relPath = try cacheRelPath(kind: .preview, sessionID: sessionID, stem: wanted)
        let destination = try writeCacheFile(relPath: relPath, bytes: reply.body)
        return try record(destination, kind: .preview, sessionID: sessionID, stem: wanted,
                          relPath: relPath, bytes: reply.body, etag: reply.eTag ?? "")
    }

    private func originalAsset(sessionID: String, stem: String) async throws -> LibraryImageAsset {
        let wanted = stem.uppercased()
        if let asset = cachedAsset(kind: .original, sessionID: sessionID, stem: wanted) {
            return asset
        }
        let entry = try? store.cacheEntry(kind: .original, sessionID: sessionID, stem: wanted)
        let path = "/api/sessions/\(try Self.component(sessionID))/photos/"
            + "\(try Self.component(wanted))/original"
        let reply: HTTPReply
        do {
            reply = try await send("GET", path: path, ifNoneMatch: entry?.etag)
        } catch {
            throw LibraryClientError.imageUnavailable(sessionID: sessionID, stem: stem,
                                                      variant: .original)
        }
        if reply.status == 304, let entry, let destination = cacheFileURL(relPath: entry.relPath),
           let stamp = try? SyncHash.stamp(fileAt: destination.path) {
            try? store.recordCacheEntry(kind: .original, sessionID: sessionID, stem: wanted,
                                        relPath: entry.relPath, size: stamp.size,
                                        mtimeNS: stamp.mtimeNs, sha256: entry.sha256,
                                        etag: entry.etag)
            return LibraryImageAsset(url: destination, etag: entry.etag.isEmpty ? nil : entry.etag)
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

    private func evictOriginals() {
        guard let evicted = try? store.evictLRU(kind: .original, maxBytes: originalsCapBytes) else {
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
            guard retryTask == nil else { return true }
            retryTask = Task { [self] in
                var delay = Self.initialRetryDelay
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    if Task.isCancelled { break }
                    await flushAllPending()
                    let remaining = (try? store.pendingChanges()) ?? []
                    if remaining.isEmpty { break }
                    delay = min(delay * 2, Self.maxRetryDelay)
                }
                let more: Bool = withStateLock { () -> Bool in
                    retryTask = nil
                    return ((try? store.pendingChanges()) ?? []).isEmpty == false
                }
                // A row queued exactly as this task stopped still needs a drain.
                if more, !Task.isCancelled { scheduleOutboxRetry() }
            }
            return false
        }
        _ = alreadyRunning
    }

    private func flushAllPending() async {
        guard let pending = try? store.pendingChanges() else { return }
        var sessions: [String] = []
        for row in pending where !sessions.contains(row.sessionID) {
            sessions.append(row.sessionID)
        }
        for sessionID in sessions {
            guard let rows = try? store.pendingChanges(sessionID: sessionID), !rows.isEmpty else {
                continue
            }
            if case let .accepted(detail) = await flush(rows: rows, sessionID: sessionID) {
                remember(detail)
            }
        }
    }

    /// A connect (or reconnect) is the natural moment to drain the outbox: the
    /// host is obviously reachable, and the bus replays nothing.
    private func kickOutboxFlush() {
        Task { await self.flushAllPending() }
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
        while !Task.isCancelled {
            let connected: Bool
            do {
                connected = try await streamEvents(into: continuation)
            } catch {
                if Task.isCancelled { return }
                log("events: \(error.localizedDescription); reconnecting in \(Int(delay))s")
                connected = false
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

    /// Reads one connection until it ends: `true` once the host answered with a
    /// stream (however it ended), throws when no stream was had at all.
    private func streamEvents(into continuation: ChangeRelay) async throws -> Bool {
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
            // The host no longer serves its photos: drop what is cached for it.
            purgeSessionCaches(sessionID: id)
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
                      ifNoneMatch: String? = nil) async throws -> HTTPReply {
        var request = URLRequest(url: try Self.url(path: path, origin: origin))
        request.httpMethod = method
        request.httpBody = body
        if let ifNoneMatch, !ifNoneMatch.isEmpty {
            request.setValue(Self.quotedETag(ifNoneMatch), forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await session.data(for: request)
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

    /// Strips a weak marker and quotes so the stored ETag and the one a request
    /// sends are the same spelling.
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

    private static func quotedETag(_ value: String) -> String {
        "\"\(normalizedETag(value))\""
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
