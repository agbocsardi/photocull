import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Hummingbird
import Logging
import ServiceLifecycle

/// Failures of the server itself (not of the culling host).
public enum CullServerError: Error, Sendable, Equatable {
    case alreadyRunning
    case emptyToken
    /// `start()` returned before the listener came up, for example because it was stopped immediately.
    case stoppedBeforeStart
}

/// Embedded HTTP API v1 (docs/REMOTE-CULL.md §3).
///
/// Binds one local host and port, serves the PWA from `staticRoot` without auth and
/// every `/api` route behind a bearer token, and forwards all data questions to a
/// `CullBackend`. Start and stop are async so a SwiftUI app can drive them from a `Task`.
public actor CullServer {
    /// Loopback only: remote access is `tailscale serve`'s job.
    public static let defaultHost = "127.0.0.1"
    /// Port the app uses for the phone bridge.
    public static let defaultPort = 8723
    /// Contract: at most ~1 MB per changes request.
    public static let maxBodyBytes = 1_048_576
    /// Contract: at most ~1000 changes per request.
    public static let maxChanges = 1000
    /// Contract: a client's `at` may not run further ahead of the server clock.
    public static let maxClockSkewMillis: Int64 = 60_000

    private struct Running {
        let group: ServiceGroup
        let task: Task<Void, Never>
        let port: Int
    }

    private var running: Running?
    private var starting = false

    public init() {}

    public var isRunning: Bool { self.running != nil }

    /// Port actually bound, once listening (useful when `port: 0` was requested).
    public var boundPort: Int? { self.running?.port }

    /// Callers must await `start()` before calling `stop()`; a `stop()` sent
    /// while a start is in flight is a no-op.
    public func start(host: String = CullServer.defaultHost,
                      port: Int,
                      token: String,
                      staticRoot: URL? = nil,
                      backend: some CullBackend,
                      sync: (any SyncReceiver)? = nil,
                      upload: (any UploadReceiver)? = nil,
                      finalize: (any SessionFinalizer)? = nil,
                      events: CullEventBus? = nil,
                      immich: (any ImmichQueueHost)? = nil) async throws {
        guard self.running == nil, !self.starting else { throw CullServerError.alreadyRunning }
        guard !token.isEmpty else { throw CullServerError.emptyToken }
        self.starting = true
        defer { self.starting = false }

        let logger = Logger(label: "photocull.server")
        let signal = StartupSignal()
        let backend: any CullBackend = backend
        let application = Self.makeApplication(host: host, port: port, token: token,
                                               staticRoot: staticRoot, backend: backend,
                                               sync: sync, upload: upload, finalize: finalize,
                                               events: events, immich: immich,
                                               signal: signal, logger: logger)
        let group = ServiceGroup(services: [application], logger: logger)
        let task = Task {
            do {
                try await group.run()
            } catch {
                signal.fail(error)
            }
            signal.fail(CullServerError.stoppedBeforeStart)
        }

        do {
            let boundPort = try await signal.wait()
            self.running = Running(group: group, task: task, port: boundPort)
        } catch {
            await group.triggerGracefulShutdown()
            _ = await task.value
            throw error
        }
    }

    /// Stops listening and waits for in-flight requests to finish. Safe to call when stopped.
    public func stop() async {
        guard let running = self.running else { return }
        self.running = nil
        await running.group.triggerGracefulShutdown()
        _ = await running.task.value
    }
}

// MARK: - Application assembly

extension CullServer {
    private static func makeApplication(host: String,
                                        port: Int,
                                        token: String,
                                        staticRoot: URL?,
                                        backend: any CullBackend,
                                        sync: (any SyncReceiver)?,
                                        upload: (any UploadReceiver)?,
                                        finalize: (any SessionFinalizer)?,
                                        events: CullEventBus?,
                                        immich: (any ImmichQueueHost)?,
                                        signal: StartupSignal,
                                        logger: Logger) -> Application<RouterResponder<BasicRequestContext>> {
        let router = Router<BasicRequestContext>()
        router.add(middleware: JSONErrorMiddleware())
        if let staticRoot {
            router.add(middleware: StaticFilesMiddleware(root: staticRoot.path, logger: logger))
        }
        router.add(middleware: BearerTokenMiddleware(token: token))
        // `upload` is true when this host accepts a client's library at all:
        // the legacy `/api/sync` routes or the v2 `/api/uploads` ones.
        addRoutes(to: router, backend: backend, upload: sync != nil || upload != nil,
                  finalize: finalize, events: events, immich: immich)
        if let sync {
            addSyncRoutes(to: router, sync: sync)
        }
        if let upload {
            addUploadRoutes(to: router, upload: upload)
        }

        return Application(
            router: router,
            configuration: .init(address: .hostname(host, port: port), serverName: "photocull"),
            onServerRunning: { channel in
                signal.succeed(channel.localAddress?.port ?? port)
            },
            logger: logger
        )
    }

    private static func addRoutes(to router: Router<BasicRequestContext>, backend: any CullBackend,
                                  upload: Bool, finalize: (any SessionFinalizer)?,
                                  events: CullEventBus?, immich: (any ImmichQueueHost)?) {
        router.get("api/health") { _, _ in
            // §3.1: only a host with a configured Immich target answers with the
            // queue's depth. §8: only a host with the finalize route says so
            // (`finalize: true`).
            var queue: ImmichHealth?
            if let immich, let status = try? await immich.immichStatus() {
                queue = ImmichHealth(pending: status.pending, failed: status.failed)
            }
            return try jsonResponse(HealthResponse(name: backend.hostName, mode: backend.libraryMode,
                                                   upload: upload, immich: queue,
                                                   finalize: finalize == nil ? nil : true))
        }

        router.get("api/sessions") { _, _ in
            let sessions = try await backend.listSessions()
            return try jsonResponse(SessionsResponse(sessions: sessions))
        }

        router.get("api/sessions/:id") { _, context in
            let id = try requiredParameter("id", context)
            let detail = try await backend.sessionDetail(id: id)
            return try jsonResponse(detail)
        }

        router.get("api/sessions/:id/photos/:stem/preview") { request, context in
            let id = try requiredParameter("id", context)
            let stem = try requiredParameter("stem", context)
            return try await imageResponse(request, asset: backend.preview(id: id, stem: stem))
        }

        // §3.1: the verified full-res JPG, for a client's 1:1 zoom. Same ETag,
        // `304` and `immutable` semantics as the preview: ingest is write-once.
        router.get("api/sessions/:id/photos/:stem/original") { request, context in
            let id = try requiredParameter("id", context)
            let stem = try requiredParameter("stem", context)
            return try await imageResponse(request, asset: backend.original(id: id, stem: stem))
        }

        router.post("api/sessions/:id/changes") { request, context in
            let id = try requiredParameter("id", context)
            let payload: ChangesBody = try decodeJSON(try await collectBody(request, maxBytes: maxBodyBytes))
            guard payload.changes.count <= maxChanges else {
                throw HTTPError(.badRequest, message: "too many changes (max \(maxChanges) per request)")
            }
            let changes = try payload.changes.map(validated)
            let detail = try await backend.applyChanges(id: id, changes: changes)
            return try jsonResponse(detail)
        }

        // §8: only a host that owns the photos registers this, so the Mac's
        // embedded API keeps answering 404 here. The host resolves the id to
        // its session record.
        if let finalize {
            router.post("api/sessions/:id/finalize") { request, context in
                let id = try requiredParameter("id", context)
                let expectedRev = try confirmFinalize(try await collectBody(request, maxBytes: maxBodyBytes))
                return try jsonResponse(try await finalize.finalize(sessionID: id, expectedRev: expectedRev))
            }
        }

        // §3.1: the live-sync stream. Registered on both hosts — the Mac's
        // embedded one publishes from the same backends — and only when the host
        // has a bus, so a bare server has no route here.
        if let events {
            router.get("api/events") { _, _ in
                eventStream(events)
            }
        }

        // §3.1/§5: the Immich queue's depth, its failed rows and a retry, for a
        // host that uploads at all. Without one these paths 404.
        if let immich {
            router.get("api/immich/status") { _, _ in
                try jsonResponse(try await immich.immichStatus())
            }

            router.post("api/immich/retry") { _, _ in
                let requeued = try await immich.retryFailedImmich()
                let status = try await immich.immichStatus()
                return try jsonResponse(ImmichRetryResponse(requeued: requeued,
                                                           pending: status.pending,
                                                           failed: status.failed))
            }
        }
    }

    /// `GET /api/events`: one SSE response whose body is this client's own event
    /// stream plus a comment heartbeat. Leaving the loop (a disconnected client,
    /// a shutdown) drops the subscription, so the bus never accumulates dead
    /// connections.
    private static func eventStream(_ bus: CullEventBus) -> Response {
        /// Comment frames tell a client (and anything in between) that the
        /// stream is alive while nothing happens.
        let heartbeatSeconds: Int64 = 15
        let (stream, continuation) = AsyncStream<ByteBuffer>.makeStream(
            bufferingPolicy: .bufferingNewest(256))
        let events = bus.subscribe()
        let producer = Task.detached {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await event in events {
                        continuation.yield(ByteBuffer(string: event.frame))
                    }
                }
                group.addTask {
                    while !Task.isCancelled {
                        do {
                            try await Task.sleep(nanoseconds: UInt64(heartbeatSeconds) * 1_000_000_000)
                        } catch {
                            return
                        }
                        continuation.yield(ByteBuffer(string: ": heartbeat\n\n"))
                    }
                }
                await group.next()
                group.cancelAll()
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in producer.cancel() }
        var headers = HTTPFields()
        headers[.contentType] = "text/event-stream"
        headers[.cacheControl] = "no-store"
        headers[.connection] = "keep-alive"
        return Response(status: .ok, headers: headers, body: .init(asyncSequence: stream))
    }

    /// One JPEG response with the shared cache contract: a quoted `ETag`,
    /// `If-None-Match` → `304`, and either `immutable` (content-addressed bytes:
    /// a preview, or an original whose hash the store recorded) or a
    /// revalidating cache entry when the validator had to be read from the file.
    private static func imageResponse(_ request: Request,
                                      asset: PreviewAsset) async throws -> Response {
        // An original with no recorded hash is validated by the descriptor its
        // bytes come from: one open, one stamp, one read.
        if let url = asset.fileURL, asset.etag == nil {
            let file = try OpenOriginal(url)
            defer { file.close() }
            return try jpegResponse(request, etag: file.etag, immutable: false) {
                try file.readAll()
            }
        }
        let etag = asset.etag ?? ""
        return try jpegResponse(request, etag: etag, immutable: true) {
            try bodyBytes(of: asset)
        }
    }

    private static func jpegResponse(_ request: Request, etag: String, immutable: Bool,
                                     bytes: () throws -> Data) throws -> Response {
        var headers = HTTPFields()
        headers[.eTag] = quotedETag(etag)
        headers[.cacheControl] = immutable
            ? "private, max-age=31536000, immutable"
            : "private, no-cache"
        if let ifNoneMatch = request.headers[.ifNoneMatch], etagMatches(ifNoneMatch, etag) {
            return Response(status: .notModified, headers: headers)
        }
        headers[.contentType] = "image/jpeg"
        return Response(status: .ok, headers: headers,
                        body: .init(byteBuffer: ByteBuffer(bytes: try bytes())))
    }
}

// MARK: - Mac → server upload (docs/REMOTE-CULL.md §7)

extension CullServer {
    /// Registered only for hosts that accept uploads; elsewhere these paths 404.
    private static func addSyncRoutes(to router: Router<BasicRequestContext>, sync: any SyncReceiver) {
        router.get("api/sync/sessions/:date") { _, context in
            let date = try requiredParameter("date", context)
            return try jsonResponse(try await sync.status(date: date))
        }

        router.put("api/sync/sessions/:date/manifest") { request, context in
            let date = try requiredParameter("date", context)
            let body = try await collectBody(request, maxBytes: sync.maxManifestBytes, overflow: .contentTooLarge)
            return try jsonResponse(try await sync.saveManifest(date: date, body: body))
        }

        router.put("api/sync/sessions/:date/previews/:stem") { request, context in
            let date = try requiredParameter("date", context)
            let stem = try requiredParameter("stem", context)
            let body = try await collectBody(request, maxBytes: sync.maxPreviewBytes, overflow: .contentTooLarge)
            try await sync.storePreview(date: date, stem: stem, jpeg: body)
            return Response(status: .noContent)
        }

        // Streams straight to the staging file: a RAW never sits in memory.
        router.put("api/sync/sessions/:date/files/:name") { request, context in
            let date = try requiredParameter("date", context)
            let name = try requiredParameter("name", context)
            let offset = try uploadOffset(request)
            if offset > sync.maxFileBytes ||
                request.headers[.contentLength].flatMap({ Int64($0) }).map({ $0 > sync.maxFileBytes - offset }) == true {
                throw SyncReceiverError.tooLarge("file body too large (max \(sync.maxFileBytes) bytes)")
            }
            let sink = try await sync.beginUpload(date: date, name: name, offset: offset)
            for try await part in request.body {
                try part.withUnsafeReadableBytes { try sink.write($0) }
            }
            // Hashing a large file blocks: keep it off the server's own threads.
            let status = try await Task.detached(priority: .utility) { try sink.finish() }.value
            return try jsonResponse(status)
        }
    }
}

// MARK: - v2 upload sessions (docs/ARCHITECTURE.md §3.2)

extension CullServer {
    /// Registered only on hosts that accept a client's library (`photocull-serve`).
    /// The legacy `/api/sync` routes above stay registered next to these until
    /// the Mac's `SyncClient` moves to this flow (docs/ARCHITECTURE.md Slice 4).
    private static func addUploadRoutes(to router: Router<BasicRequestContext>,
                                        upload: any UploadReceiver) {
        // Declare or resume a session. Idempotent, so a retried request is safe.
        router.post("api/uploads/sessions") { request, context in
            let body = try await collectBody(request, maxBytes: upload.maxManifestBytes,
                                             overflow: .contentTooLarge)
            let manifest: UploadManifestBody = try decodeJSON(body)
            return try jsonResponse(try await upload.declare(manifest))
        }

        router.get("api/uploads/sessions/:id") { _, context in
            let id = try requiredParameter("id", context)
            return try jsonResponse(try await upload.uploadStatus(sessionID: id))
        }

        // A preview can arrive before its original, so the phone can start
        // culling while a slow travel Wi-Fi is still sending RAW bytes.
        router.put("api/uploads/sessions/:id/previews/:stem") { request, context in
            let id = try requiredParameter("id", context)
            let stem = try requiredParameter("stem", context)
            let body = try await collectBody(request, maxBytes: upload.maxPreviewBytes,
                                             overflow: .contentTooLarge)
            try await upload.storePreview(sessionID: id, stem: stem, jpeg: body)
            return Response(status: .noContent)
        }

        // Streams straight to the staging file: a RAW never sits in memory.
        router.put("api/uploads/sessions/:id/files/:name") { request, context in
            let id = try requiredParameter("id", context)
            let name = try requiredParameter("name", context)
            let offset = try uploadOffset(request)
            if offset > upload.maxFileBytes ||
                request.headers[.contentLength].flatMap({ Int64($0) }).map({ $0 > upload.maxFileBytes - offset }) == true {
                throw SyncReceiverError.tooLarge("file body too large (max \(upload.maxFileBytes) bytes)")
            }
            let sink = try await upload.beginUpload(sessionID: id, name: name, offset: offset)
            for try await part in request.body {
                try part.withUnsafeReadableBytes { try sink.write($0) }
            }
            // Hashing a large file blocks: keep it off the server's own threads.
            let status = try await Task.detached(priority: .utility) { try sink.finish() }.value
            return try jsonResponse(status)
        }
    }

    /// `?offset=N`, defaulting to 0: the number of bytes the client believes are staged.
    private static func uploadOffset(_ request: Request) throws -> Int64 {
        let raw = request.uri.queryParameters["offset"].map(String.init) ?? "0"
        guard let offset = Int64(raw), offset >= 0 else {
            throw HTTPError(.badRequest, message: "offset must be a non-negative integer")
        }
        return offset
    }
}

// MARK: - Request handling helpers

private func requiredParameter(_ name: String, _ context: BasicRequestContext) throws -> String {
    // Hummingbird matches the raw URI path. Decode exactly once, then let
    // the backend check the decoded component before it can form a path.
    guard let raw = context.parameters.get(name), let value = raw.removingPercentEncoding, !value.isEmpty else {
        throw HTTPError(.badRequest, message: "invalid path parameter '\(name)'")
    }
    return value
}

private func jsonResponse<T: Encodable>(_ value: T,
                                        status: HTTPResponse.Status = .ok) throws -> Response {
    var headers = HTTPFields()
    headers[.contentType] = "application/json; charset=utf-8"
    headers[.cacheControl] = "no-store"
    let encoded = try JSONEncoder().encode(value)
    return Response(status: status, headers: headers,
                    body: .init(byteBuffer: ByteBuffer(bytes: encoded)))
}

/// The §3 error body. `finalized` is additive and only present when a 409 is
/// about a date a server-side Finalize already moved (§7/§8).
private struct ErrorBody: Encodable {
    let error: String
    var finalized: Bool?
}

private func errorResponse(_ status: HTTPResponse.Status, _ message: String,
                           finalized: Bool = false) throws -> Response {
    try jsonResponse(ErrorBody(error: message, finalized: finalized ? true : nil), status: status)
}

// MARK: - Request body decoding and validation

private struct ChangesBody: Decodable {
    var changes: [ChangePayload]
}

private struct ChangePayload: Decodable {
    enum Field: String, Decodable {
        case decision
        case rotation
        case crop
        case tilt
    }

    enum Value: Decodable {
        case string(String)
        case number(Double)
        case crop(CropRect)
        case null

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .null
            } else if let number = try? container.decode(Double.self) {
                self = .number(number)
            } else if let string = try? container.decode(String.self) {
                self = .string(string)
            } else if let crop = try? container.decode(CropRect.self) {
                self = .crop(crop)
            } else {
                throw DecodingError.dataCorruptedError(in: container,
                                                       debugDescription: "value must be a string, "
                                                       + "a number, a crop rectangle or null")
            }
        }
    }

    var stem: String
    var field: Field
    var value: Value
    var at: Int64
}

private func collectBody(_ request: Request, maxBytes: Int,
                         overflow: HTTPResponse.Status = .badRequest) async throws -> Data {
    var total = 0
    var buffer = ByteBufferAllocator().buffer(capacity: 4096)
    for try await part in request.body {
        total += part.readableBytes
        guard total <= maxBytes else {
            throw HTTPError(overflow, message: "request body too large (max \(maxBytes) bytes)")
        }
        buffer.writeImmutableBuffer(part)
    }
    return Data(buffer.readableBytesView)
}

private func decodeJSON<T: Decodable>(_ data: Data) throws -> T {
    do {
        return try JSONDecoder().decode(T.self, from: data)
    } catch let error as DecodingError {
        throw HTTPError(.badRequest, message: decodingMessage(error))
    }
}

/// `POST /api/sessions/{id}/finalize`: the body is absent, `{"confirm": true}`
/// (§8), or `{"confirm": true, "rev": N}` — the session revision the client
/// reviewed, which the host checks in the same transaction that claims the
/// session, so an edit made after the review refuses the finalize instead of
/// being archived unseen. Strict on purpose: an unknown field would be a client
/// that expects something this route does not do. Returns the expected rev.
private func confirmFinalize(_ data: Data) throws -> Int64? {
    guard !data.isEmpty else { return nil }
    let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    let rev = object?["rev"] as? NSNumber
    let allowed = rev == nil ? 1 : 2
    guard object?.count == allowed, object?["confirm"] as? Bool == true,
          rev.map({ CFNumberIsFloatType($0) == false && $0.int64Value >= 0 }) ?? true else {
        throw HTTPError(.badRequest,
                        message: "finalize body must be {\"confirm\": true[, \"rev\": N]} or no body at all")
    }
    return rev?.int64Value
}

private func decodingMessage(_ error: DecodingError) -> String {
    switch error {
    case let .keyNotFound(key, _):
        return "missing field '\(key.stringValue)'"
    case let .valueNotFound(_, context):
        return "missing value at '\(context.codingPath.pathDescription)'"
    case let .typeMismatch(_, context):
        return "wrong type at '\(context.codingPath.pathDescription)'"
    case let .dataCorrupted(context):
        return "invalid JSON: \(context.debugDescription)"
    @unknown default:
        return "invalid JSON"
    }
}

private extension Array where Element == any CodingKey {
    var pathDescription: String {
        self.map(\.stringValue).joined(separator: ".")
    }
}

/// Turns one wire change into a typed, clock-clamped change, or throws a 400.
private func validated(_ payload: ChangePayload) throws -> SessionChange {
    guard !payload.stem.isEmpty else {
        throw HTTPError(.badRequest, message: "change stem must not be empty")
    }
    guard payload.at > 0 else {
        throw HTTPError(.badRequest, message: "at must be a positive Unix millisecond timestamp")
    }

    let value: SessionChange.Value
    switch payload.field {
    case .decision:
        guard case let .string(raw) = payload.value, let decision = DecisionValue(rawValue: raw) else {
            throw HTTPError(.badRequest, message: "decision value must be one of keep, reject, undecided")
        }
        value = .decision(decision)
    case .rotation:
        guard case let .number(degrees) = payload.value, degrees == degrees.rounded() else {
            throw HTTPError(.badRequest, message: "rotation value must be an integer")
        }
        guard (0...3).contains(degrees) else {
            throw HTTPError(.badRequest, message: "rotation value must be 0, 1, 2 or 3")
        }
        value = .rotation(Int(degrees))
    case .crop:
        switch payload.value {
        case .null:
            value = .crop(nil)
        case .crop(let rect):
            value = .crop(try normalizedCrop(rect))
        default:
            throw HTTPError(.badRequest, message: "crop value must be {x,y,w,h} or null")
        }
    case .tilt:
        guard case let .number(degrees) = payload.value else {
            throw HTTPError(.badRequest, message: "tilt value must be a number of degrees")
        }
        guard degrees.isFinite, abs(degrees) <= 45 else {
            throw HTTPError(.badRequest, message: "tilt value must be a finite number between -45 and 45")
        }
        // The Mac's slider lands on a 0.25° grid and clears below 0.05
        // (`AppState.nudgeTilt`/`commitCrop`); the sidecar stores what the Mac
        // would store, so a phone value is put on the same grid.
        let rounded = (degrees * 4).rounded() / 4
        value = .tilt(abs(rounded) < 0.05 ? 0 : rounded)
    }

    let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
    let at = min(payload.at, now + CullServer.maxClockSkewMillis)
    return SessionChange(stem: payload.stem, value: value, at: at)
}

/// The Mac's own crop rule (`AppState.commitCrop`): four finite fractions in
/// 0…1, clamped with `CropRect.clamped(minSize: 0.02)` and the sidecar's 0.005
/// full-frame tolerance, where a full-frame rect clears the crop instead of
/// being stored. `PhotoCullServer` cannot import `PhotoCullCore`, so the few
/// lines of arithmetic live here too — the two must stay identical.
private func normalizedCrop(_ rect: CropRect) throws -> CropRect? {
    for value in [rect.x, rect.y, rect.w, rect.h] where !value.isFinite {
        throw HTTPError(.badRequest, message: "crop values must be finite numbers")
    }
    guard rect.w > 0, rect.h > 0 else {
        throw HTTPError(.badRequest, message: "crop width and height must be greater than 0")
    }
    // Clamp like Core (`CropRect.clamped`) and the PWA (`normalizeCrop`) so
    // tiny floating-point overshoots (e.g. -1e-12 or 1.0000001) never 400.
    let w = min(max(rect.w, 0.02), 1)
    let h = min(max(rect.h, 0.02), 1)
    let x = min(max(rect.x, 0), 1 - w)
    let y = min(max(rect.y, 0), 1 - h)
    let tolerance = 0.005
    let fullFrame = abs(x) <= tolerance && abs(y) <= tolerance
        && abs(w - 1) <= tolerance && abs(h - 1) <= tolerance
    return fullFrame ? nil : CropRect(x: x, y: y, w: w, h: h)
}

// MARK: - Preview bytes and ETags

/// An original opened once, so the ETag it answers with is the stamp of the very
/// descriptor its bytes are read from: a `304` can never describe other bytes,
/// and a file replaced between a stat and a read is impossible.
private struct OpenOriginal {
    let fd: Int32
    let etag: String

    init(_ url: URL) throws {
        let opened = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard opened >= 0 else {
            throw CullBackendError.failure("original could not be read")
        }
        var st = stat()
        guard fstat(opened, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            _ = Self.sysClose(opened)
            throw CullBackendError.failure("original could not be read")
        }
        fd = opened
        etag = "live-\(st.st_size)-\(Self.modificationTime(st))"
    }

    func readAll() throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Self.sysRead(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw CullBackendError.failure("original could not be read")
            }
            if n == 0 { break }
            data.append(contentsOf: buffer.prefix(n))
        }
        return data
    }

    func close() {
        _ = Self.sysClose(fd)
    }

    // Spelled through the platform module so the methods above cannot shadow the
    // POSIX calls.
    private static func sysClose(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.close(fd)
        #else
        return Glibc.close(fd)
        #endif
    }

    private static func sysRead(_ fd: Int32, _ buffer: inout [UInt8], _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.read(fd, &buffer, count)
        #else
        return Glibc.read(fd, &buffer, count)
        #endif
    }

    private static func modificationTime(_ st: stat) -> UInt64 {
        #if canImport(Darwin)
        let seconds = Int64(st.st_mtimespec.tv_sec), nanos = Int64(st.st_mtimespec.tv_nsec)
        #else
        let seconds = Int64(st.st_mtim.tv_sec), nanos = Int64(st.st_mtim.tv_nsec)
        #endif
        return UInt64(max(seconds, 0)) &* 1_000_000_000 &+ UInt64(max(nanos, 0))
    }
}

private func bodyBytes(of asset: PreviewAsset) throws -> Data {
    if let data = asset.data { return data }
    guard let url = asset.fileURL else {
        throw CullBackendError.failure("preview has no data")
    }
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else {
        throw CullBackendError.failure("preview could not be read")
    }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
        throw CullBackendError.failure("preview could not be read")
    }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16384)
    while true {
        let n = read(fd, &buffer, buffer.count)
        if n < 0 {
            if errno == EINTR { continue }
            throw CullBackendError.failure("preview could not be read")
        }
        if n == 0 { break }
        data.append(contentsOf: buffer.prefix(n))
    }
    return data
}

/// Strips weak markers and quotes so callers may hand over either form.
private func normalizedETag(_ value: String) -> String {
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

private func quotedETag(_ value: String) -> String {
    "\"\(normalizedETag(value))\""
}

private func etagMatches(_ ifNoneMatch: String, _ etag: String) -> Bool {
    let wanted = normalizedETag(etag)
    return ifNoneMatch.split(separator: ",").contains { candidate in
        let tag = normalizedETag(String(candidate))
        return tag == "*" || tag == wanted
    }
}

/// Compares byte-by-byte without an early exit so a token cannot be guessed by timing.
private func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
    let a = Array(lhs.utf8)
    let b = Array(rhs.utf8)
    guard a.count == b.count else { return false }
    var difference: UInt8 = 0
    for index in a.indices {
        difference |= a[index] ^ b[index]
    }
    return difference == 0
}

// MARK: - Middleware

/// Converts every thrown error into the contract's `{"error": "..."}` body.
private struct JSONErrorMiddleware: RouterMiddleware {
    typealias Context = BasicRequestContext

    func handle(_ request: Request, context: BasicRequestContext,
                next: (Request, BasicRequestContext) async throws -> Response) async throws -> Response {
        do {
            return try await next(request, context)
        } catch {
            let described = Self.describe(error, logger: context.logger)
            return try errorResponse(described.status, described.message, finalized: described.finalized)
        }
    }

    private struct Described {
        let status: HTTPResponse.Status
        let message: String
        var finalized = false
    }

    private static func describe(_ error: any Error, logger: Logger) -> Described {
        switch error {
        case let error as CullBackendError:
            switch error {
            case let .badRequest(message): return Described(status: .badRequest, message: message)
            case let .notFound(message): return Described(status: .notFound, message: message)
            case let .locked(message): return Described(status: .conflict, message: message)
            case let .conflict(message): return Described(status: .conflict, message: message)
            case let .finalized(message):
                return Described(status: .conflict, message: message, finalized: true)
            case let .gone(message): return Described(status: .gone, message: message)
            case let .failure(message): return Described(status: .internalServerError, message: message)
            }
        case let error as SyncReceiverError:
            switch error {
            case let .tooLarge(message): return Described(status: .contentTooLarge, message: message)
            case let .hashMismatch(message):
                return Described(status: .unprocessableContent, message: message)
            }
        case let error as HTTPError:
            return Described(status: error.status, message: error.body ?? error.status.reasonPhrase)
        case let error as any HTTPResponseError:
            return Described(status: error.status, message: error.status.reasonPhrase)
        case is DecodingError:
            return Described(status: .badRequest, message: "invalid JSON body")
        default:
            logger.error("unhandled API error: \(error)")
            return Described(status: .internalServerError, message: "internal error")
        }
    }
}

/// Static PWA files are public; every `/api` path needs the bearer token.
private struct BearerTokenMiddleware: RouterMiddleware {
    typealias Context = BasicRequestContext
    let token: String

    func handle(_ request: Request, context: BasicRequestContext,
                next: (Request, BasicRequestContext) async throws -> Response) async throws -> Response {
        guard isAPIPath(request.uri.path) else {
            return try await next(request, context)
        }
        guard let header = request.headers[.authorization],
              let supplied = Self.bearerToken(header),
              constantTimeEquals(supplied, self.token) else {
            return try errorResponse(.unauthorized, "missing or invalid bearer token")
        }
        return try await next(request, context)
    }

    private static func bearerToken(_ header: String) -> String? {
        let parts = header.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        let token = parts[1].trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }
}

/// Serves `staticRoot` for non-`/api` paths without auth; `/api` paths fall through.
private struct StaticFilesMiddleware: RouterMiddleware {
    typealias Context = BasicRequestContext
    let files: FileMiddleware<BasicRequestContext, LocalFileSystem>
    let root: String

    init(root: String, logger: Logger) {
        self.files = FileMiddleware(root, searchForIndexHtml: true, logger: logger)
        self.root = URL(fileURLWithPath: root).standardized.resolvingSymlinksInPath().path
    }

    /// FileMiddleware follows symlinked directories mid-path and truncates at
    /// a decoded NUL; keep every request inside the resolved root.
    private func contained(_ path: String) -> Bool {
        guard let decoded = path.removingPercentEncoding, !decoded.utf8.contains(0) else { return false }
        let resolved = URL(fileURLWithPath: self.root + "/" + decoded)
            .standardized.resolvingSymlinksInPath().path
        return resolved == self.root || resolved.hasPrefix(self.root + "/")
    }

    func handle(_ request: Request, context: BasicRequestContext,
                next: (Request, BasicRequestContext) async throws -> Response) async throws -> Response {
        guard !isAPIPath(request.uri.path) else {
            return try await next(request, context)
        }
        guard contained(request.uri.path) else { throw HTTPError(.notFound) }
        // Terminal: static files never fall through to routes.
        return try await self.files.handle(request, context: context) { _, _ in
            throw HTTPError(.notFound)
        }
    }
}

/// `/api` and everything below it; `/apiconfig.js` is a static file.
private func isAPIPath(_ path: String) -> Bool {
    path == "/api" || path.hasPrefix("/api/")
}

// MARK: - Startup handshake

/// Bridges "the listener is up" (or "startup failed") to an awaiting `start()`.
private final class StartupSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Int, any Error>?
    private var waiter: CheckedContinuation<Int, any Error>?

    func wait() async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            self.lock.lock()
            if let result = self.result {
                self.lock.unlock()
                continuation.resume(with: result)
                return
            }
            self.waiter = continuation
            self.lock.unlock()
        }
    }

    func succeed(_ port: Int) {
        self.resolve(.success(port))
    }

    func fail(_ error: any Error) {
        self.resolve(.failure(error))
    }

    private func resolve(_ outcome: Result<Int, any Error>) {
        self.lock.lock()
        guard self.result == nil else {
            self.lock.unlock()
            return
        }
        self.result = outcome
        let waiter = self.waiter
        self.waiter = nil
        self.lock.unlock()
        waiter?.resume(with: outcome)
    }
}
