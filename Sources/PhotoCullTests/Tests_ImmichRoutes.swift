import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import PhotoCullCore
import PhotoCullHost
import PhotoCullImmich
import PhotoCullServer

// Covers the Immich and live-sync routes of a host assembled the way
// `photocull-serve` assembles it (docs/ARCHITECTURE.md §3.1, §5): a real
// `CullServer` on loopback over a temp library, the same `CullEventBus`,
// `LibraryCullBackend`, `CoreUploadReceiver`, `CoreFinalizer` and
// `ImmichUploader` (`main.swift`'s wiring), and a stub Immich sender — so the
// wire contract, the routes' presence and the events they emit are exercised
// together without any test touching a real Immich.
//
// Every declared id and byte is synthetic, every root is a throwaway directory
// under the harness temp root, and the SSE client is a small POSIX socket so a
// missing event fails on its own deadline instead of hanging the suite.

// MARK: - Harness

private func asyncBlock(_ label: String, _ body: @escaping @Sendable () async throws -> Void) {
    let outcome = LockedBox<Result<Void, any Error>?>(nil)
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        let result: Result<Void, any Error>
        do {
            try await body()
            result = .success(())
        } catch {
            result = .failure(error)
        }
        outcome.update { $0 = result }
        done.signal()
    }
    done.wait()
    if case let .failure(error)? = outcome.snapshot() {
        check(false, "\(label) threw: \(error)")
    }
}

private func tempLibrary(_ tag: String) throws -> (root: URL, cfg: PCConfig) {
    let root = try makeTempDir("immich-routes-\(tag)")
    try FileManager.default.createDirectory(at: root.appendingPathComponent("inbox"),
                                            withIntermediateDirectories: true)
    let cfg = PCConfig(paths: PathsConfig(inbox: root.appendingPathComponent("inbox").path,
                                          archive: root.appendingPathComponent("archive").path,
                                          dump: root.appendingPathComponent("dump").path),
                       files: PCConfig.defaultConfig().files)
    return (root, cfg)
}

private func inboxFile(_ root: URL, _ folder: String, _ name: String) -> URL {
    root.appendingPathComponent("inbox").appendingPathComponent(folder)
        .appendingPathComponent(name)
}

private let captureDate = Date(timeIntervalSince1970: 1_700_000_000)

private func write(_ url: URL, _ data: Data) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try data.write(to: url)
    try FileManager.default.setAttributes([.modificationDate: captureDate],
                                          ofItemAtPath: url.path)
}

/// The uploader's Immich: records every asset it was handed and fails the stems a
/// test names. No HTTP, so no test can reach a real server.
private final class StubSender: ImmichAssetSender, @unchecked Sendable {
    struct Call: Sendable {
        var path: String
        var deviceAssetId: String
        var fileCreatedAt: Date
    }

    private let lock = NSLock()
    private var calls: [Call] = []
    private var stemErrors: [String: Error] = [:]

    func failAlways(_ error: Error, stem: String) {
        lock.lock(); defer { lock.unlock() }
        stemErrors[stem.uppercased()] = error
    }

    func uploaded() -> [Call] {
        lock.lock(); defer { lock.unlock() }
        return calls
    }

    func upload(fileAt file: URL, deviceAssetId: String,
                fileCreatedAt: Date, fileModifiedAt: Date,
                filename: String?) async throws -> String? {
        if let failure = record(file, deviceAssetId, fileCreatedAt) { throw failure }
        return nil
    }

    /// The lock is taken off the async context: `NSLock` is not async-safe.
    private func record(_ file: URL, _ deviceAssetId: String, _ created: Date) -> Error? {
        lock.lock()
        defer { lock.unlock() }
        let failure = stemErrors[deviceAssetId.uppercased()]
        if failure == nil {
            calls.append(Call(path: file.path, deviceAssetId: deviceAssetId,
                              fileCreatedAt: created))
        }
        return failure
    }
}

// MARK: - Loopback HTTP client

private struct APIResponse {
    var status: Int
    var body: Data

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: body)
    }
}

private struct ClientError: Error {
    let message: String
    static func noResponse() -> ClientError { ClientError(message: "the response is not HTTP") }
}

private final class LoopbackClient: @unchecked Sendable {
    private let base: URL
    private let session: URLSession

    init(port: Int, token: String) {
        self.base = URL(string: "http://127.0.0.1:\(port)")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpAdditionalHeaders = ["Authorization": "Bearer \(token)"]
        self.session = URLSession(configuration: config)
    }

    func request(_ method: String, _ path: String, body: Data? = nil) async throws -> APIResponse {
        var request = URLRequest(url: URL(string: base.absoluteString + path)!)
        request.httpMethod = method
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ClientError.noResponse() }
        return APIResponse(status: http.statusCode, body: data)
    }
}

// MARK: - SSE over a raw socket
//
// A streaming response has no `Content-Length`, so `URLSession.data(for:)` would
// wait for the server to close it. A POSIX client lets every read carry its own
// deadline: a missing event fails the check instead of hanging the suite, and
// closing the socket is how a disconnecting client is simulated.

private enum SSEError: Error, CustomStringConvertible {
    case socket(String)
    case closed(String)
    case timedOut(String)

    var description: String {
        switch self {
        case .socket(let message): return "sse socket: \(message)"
        case .closed(let seen): return "sse stream closed: \(seen)"
        case .timedOut(let seen): return "sse event never arrived: \(seen)"
        }
    }
}

private final class EventStream {
    private var fd: Int32
    private var buffer = ""
    private var consumed = 0

    init(port: Int, token: String) throws {
        #if canImport(Darwin)
        let streamType = SOCK_STREAM
        #else
        let streamType = Int32(SOCK_STREAM.rawValue)
        #endif
        let fd = socket(AF_INET, streamType, 0)
        guard fd >= 0 else { throw SSEError.socket(String(cString: strerror(errno))) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            let reason = String(cString: strerror(errno))
            _ = DarwinOrGlibc.close(fd)
            throw SSEError.socket(reason)
        }
        self.fd = fd
        let request = "GET /api/events HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port)\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Accept: text/event-stream\r\n"
            + "\r\n"
        try Self.writeAll(fd, Array(request.utf8))
    }

    deinit { close() }

    /// The response head, once the blank line that ends it has arrived.
    func readHeaders(within seconds: TimeInterval = 10) throws -> String {
        try read(until: "\r\n\r\n", within: seconds)
    }

    /// Reads until `needle` arrives and returns everything read so far. Every
    /// wait has a deadline, so a missing event is a failure, not a hang.
    func read(until needle: String, within seconds: TimeInterval = 10) throws -> String {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let rest = String(buffer.dropFirst(consumed))
            if let range = rest.range(of: needle) {
                let text = String(rest[..<range.upperBound])
                consumed += text.count
                return text
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { throw SSEError.timedOut(rest) }
            try fill(timeout: remaining)
        }
    }

    /// Everything still buffered (after the last `read`).
    var pending: String { String(buffer.dropFirst(consumed)) }

    /// Drops the connection, the way a client that closes its tab would. The
    /// descriptor is retired here so `deinit` cannot close a reused one.
    func close() {
        guard fd >= 0 else { return }
        _ = DarwinOrGlibc.close(fd)
        fd = -1
    }

    private func fill(timeout: TimeInterval) throws {
        guard fd >= 0 else { throw SSEError.closed(String(buffer.dropFirst(consumed))) }
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pfd, 1, Int32(max(1, timeout * 1000)))
        if ready == 0 { throw SSEError.timedOut(String(buffer.dropFirst(consumed))) }
        if ready < 0 {
            if errno == EINTR { return }
            throw SSEError.socket(String(cString: strerror(errno)))
        }
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = DarwinOrGlibc.read(fd, &bytes, bytes.count)
        if count <= 0 { throw SSEError.closed(String(buffer.dropFirst(consumed))) }
        buffer += String(decoding: bytes.prefix(count), as: UTF8.self)
    }

    private static func writeAll(_ fd: Int32, _ bytes: [UInt8]) throws {
        var written = 0
        while written < bytes.count {
            let count = bytes[written...].withUnsafeBytes {
                DarwinOrGlibc.write(fd, $0.baseAddress, $0.count)
            }
            if count <= 0 {
                if errno == EINTR { continue }
                throw SSEError.socket(String(cString: strerror(errno)))
            }
            written += count
        }
    }
}

/// The POSIX calls `EventStream`'s own method names would shadow (`close()`,
/// `read(until:)`), spelled through the platform module.
private enum DarwinOrGlibc {
    static func close(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.close(fd)
        #else
        return Glibc.close(fd)
        #endif
    }

    static func read(_ fd: Int32, _ buffer: inout [UInt8], _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.read(fd, &buffer, count)
        #else
        return Glibc.read(fd, &buffer, count)
        #endif
    }

    static func write(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.write(fd, buffer, count)
        #else
        return Glibc.write(fd, buffer, count)
        #endif
    }
}

// MARK: - The host, assembled like photocull-serve's main.swift

private final class ImmichHost: @unchecked Sendable {
    let token = "test-token-\(UUID().uuidString)"
    let bus = CullEventBus()
    let sender = StubSender()
    let uploader: ImmichUploader
    private(set) var port = 0
    private(set) var client: LoopbackClient
    private let server = CullServer()
    private let cfg: PCConfig

    init(root: URL, cfg: PCConfig) throws {
        self.cfg = cfg
        self.client = LoopbackClient(port: 0, token: token)
        // §5: the uploader is the queue's only consumer, and its own connection
        // to the same state.db. A loopback origin plus a stub sender means no
        // request ever leaves the process.
        self.uploader = try ImmichUploader(root: root,
                                          origin: URL(string: "http://127.0.0.1:2283")!,
                                          sender: sender, mode: .dev, events: bus)
    }

    /// `immich: false` assembles the Mac's embedded host: no uploader (so no
    /// `/api/immich/*`), no finalize route, no events bus.
    func start(immich: Bool) async throws {
        try await server.start(host: "127.0.0.1", port: 0, token: token,
                               backend: LibraryCullBackend(cfg: cfg, hostName: "immich-routes-test",
                                                           events: immich ? bus : nil),
                               upload: CoreUploadReceiver(cfg: cfg, events: immich ? bus : nil),
                               finalize: immich
                                   ? CoreFinalizer(cfg: cfg, immichConfigured: true, events: bus)
                                   : nil,
                               events: immich ? bus : nil,
                               immich: immich ? uploader : nil)
        port = await server.boundPort ?? 0
        client = LoopbackClient(port: port, token: token)
    }

    func stop() async {
        await uploader.stop()
        await server.stop()
    }
}

private func jsonBody<T: Encodable>(_ value: T) -> Data {
    (try? JSONEncoder().encode(value)) ?? Data()
}

/// Body of `POST /api/sessions/{id}/changes`, as the PWA sends it.
private struct ChangesBody: Encodable {
    struct Change: Encodable {
        var stem: String
        var field: String
        var value: String
        var at: Int64
    }

    var changes: [Change]
}

/// One SSE frame's `data:` JSON as a dictionary, so a check reads the fields the
/// contract names instead of a substring of the encoder's key order.
private func eventData(_ frame: String) throws -> [String: Any] {
    guard let line = frame.split(separator: "\n").first(where: { $0.hasPrefix("data: ") }) else {
        throw SSEError.socket("no data line in the frame")
    }
    let json = String(line.dropFirst("data: ".count))
    guard let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        as? [String: Any] else {
        throw SSEError.socket("data is not a JSON object")
    }
    return object
}

private func number(_ object: [String: Any], _ key: String) -> Int64? {
    (object[key] as? NSNumber)?.int64Value
}

// MARK: - Suite

func suiteImmichRoutes() throws {
    // MARK: events, health, status and retry on a configured host

    asyncBlock("routes") {
        let (root, cfg) = try tempLibrary("routes")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-07-08"
        try write(inboxFile(root, folder, "DSCF0001.JPG"), Data(repeating: 0x41, count: 32))
        try write(inboxFile(root, folder, "DSCF0002.JPG"), Data(repeating: 0x42, count: 32))
        let host = try ImmichHost(root: root, cfg: cfg)
        try await host.start(immich: true)
        do {
            let client = host.client

            // Listing opens and reconciles the folder, which is how the session
            // (and its id) comes into existence.
            let listed = try await client.request("GET", "/api/sessions")
            let sessions = try listed.decode(SessionsResponse.self).sessions
            checkEqual(sessions.count, 1, "the inbox folder is one open session")
            guard let id = sessions.first?.id else { return }
            let revAfterOpen = sessions[0].rev

            // MARK: GET /api/events

            let stream = try EventStream(port: host.port, token: host.token)
            let head = try stream.readHeaders()
            check(head.hasPrefix("HTTP/1.1 200"), "the event stream opens with 200")
            check(head.lowercased().contains("content-type: text/event-stream"),
                  "the event stream is served as text/event-stream")
            waitUntil("the bus has the connected client", within: 5) {
                host.bus.subscriberCount == 1
            }

            let changed = try await client.request(
                "POST", "/api/sessions/\(id)/changes",
                body: jsonBody(ChangesBody(changes: [
                    .init(stem: "DSCF0001", field: "decision", value: "keep",
                          at: LibraryStore.nowMilliseconds()),
                    .init(stem: "DSCF0002", field: "decision", value: "keep",
                          at: LibraryStore.nowMilliseconds()),
                ])))
            checkEqual(changed.status, 200, "the change is applied")
            let detail = try changed.decode(SessionDetail.self)
            let updated = try stream.read(until: "event: session_updated", within: 10)
            check(updated.contains("event: session_updated"), "a decision emits session_updated")
            let updateData = try eventData(stream.read(until: "\n\n", within: 10))
            checkEqual(updateData["id"] as? String, id, "the event names the session")
            checkEqual(number(updateData, "rev"), detail.rev,
                       "the event carries the store's new rev")
            check(detail.rev > revAfterOpen, "the write bumped the session's rev")

            // MARK: upload_progress from the upload receiver

            let bytes = Data(repeating: 0x43, count: 512)
            let manifest = UploadManifestBody(
                id: "shoot-2", date: "2026-07-09",
                photos: [UploadPhotoBody(stem: "DSCF0100", jpg: UploadFileBody(
                    name: "DSCF0100.JPG", size: Int64(bytes.count),
                    sha256: SyncHash.hex(bytes), mtimeNS: 1_700_000_000_000_000_000), raw: nil)])
            let declared = try await client.request("POST", "/api/uploads/sessions",
                                                    body: jsonBody(manifest))
            checkEqual(declared.status, 200, "the upload session is declared")
            let put = try await client.request("PUT", "/api/uploads/sessions/shoot-2/files/DSCF0100.JPG",
                                               body: bytes)
            checkEqual(put.status, 200, "the file lands")
            let progress = try stream.read(until: "event: upload_progress", within: 10)
            check(progress.contains("event: upload_progress"), "a landed file emits upload_progress")
            let progressData = try eventData(stream.read(until: "\n\n", within: 10))
            checkEqual(progressData["id"] as? String, "shoot-2",
                       "the event names the upload session")
            checkEqual(number(progressData, "verified"), 1, "the verified file is counted")
            checkEqual(number(progressData, "required"), 1, "against the one declared file")

            // MARK: finalize → session_finalized and immich_updated

            // The reviewed revision: only a whole JSON number is a rev, and a
            // stale one is refused before anything is claimed.
            for bad in [#"{"confirm":true,"rev":1.5}"#, #"{"confirm":true,"rev":"3"}"#,
                        #"{"confirm":true,"rev":-1}"#, #"{"confirm":true,"other":1}"#] {
                let refused = try await client.request(
                    "POST", "/api/sessions/\(id)/finalize", body: Data(bad.utf8))
                checkEqual(refused.status, 400, "finalize body \(bad) is a 400")
            }
            let current = try JSONSerialization.jsonObject(with: try await client.request(
                "GET", "/api/sessions/\(id)").body) as? [String: Any]
            let rev = (current?["rev"] as? NSNumber)?.int64Value ?? 0
            let stale = try await client.request(
                "POST", "/api/sessions/\(id)/finalize",
                body: Data(#"{"confirm":true,"rev":\#(rev - 1)}"#.utf8))
            checkEqual(stale.status, 409, "a stale reviewed rev is a 409")
            let finalized = try await client.request(
                "POST", "/api/sessions/\(id)/finalize",
                body: Data(#"{"confirm":true,"rev":\#(rev)}"#.utf8))
            checkEqual(finalized.status, 200, "the finalize route answers")
            let finalizedEvent = try stream.read(until: "event: session_finalized", within: 10)
            check(finalizedEvent.contains("event: session_finalized"),
                  "a finalize emits session_finalized")
            let finalizedData = try eventData(stream.read(until: "\n\n", within: 10))
            checkEqual(finalizedData["id"] as? String, id,
                       "the event names the finalized session")
            let immichEvent = try stream.read(until: "event: immich_updated", within: 10)
            check(immichEvent.contains("event: immich_updated"),
                  "the enqueued keepers emit immich_updated")
            let immichData = try eventData(stream.read(until: "\n\n", within: 10))
            checkEqual(number(immichData, "pending"), 2,
                       "the event reports the two queued keepers")
            checkEqual(number(immichData, "failed"), 0, "and nothing failed")

            // MARK: GET /api/health

            let health = try await client.request("GET", "/api/health")
            checkEqual(health.status, 200, "health answers")
            let body = try health.decode(HealthResponse.self)
            checkEqual(body.ok, true, "health is ok")
            checkEqual(body.immich, ImmichHealth(pending: 2, failed: 0),
                       "health reports the queue's depth")
            checkEqual(body.finalize, true, "a host with the finalize route says so")
            checkEqual(body.upload, true, "a host with upload routes says so")

            // MARK: GET /api/immich/status

            let status = try await client.request("GET", "/api/immich/status")
            checkEqual(status.status, 200, "the status route answers")
            let queue = try status.decode(ImmichStatusResponse.self)
            checkEqual(queue.pending, 2, "both keepers are pending")
            checkEqual(queue.done, 0, "nothing is uploaded yet")
            checkEqual(queue.items.count, 0, "there is no failure to report")

            // One photo's upload is refused for good: only its row fails.
            host.sender.failAlways(ImmichError.http(status: 400, message: "not allowed"),
                                   stem: "DSCF0001")
            let pass = try await host.uploader.uploadDue()
            checkEqual(pass.uploaded, 1, "the other keeper uploads")
            checkEqual(pass.failed, 1, "a permanent refusal fails only its own row")
            checkEqual(host.sender.uploaded().count, 1, "only the accepted asset was sent")
            checkEqual(host.sender.uploaded().first?.deviceAssetId, "DSCF0002",
                       "the uploaded asset keeps the legacy deviceAssetId (the stem)")

            let failedStatus = try await client.request("GET", "/api/immich/status")
            let failedQueue = try failedStatus.decode(ImmichStatusResponse.self)
            checkEqual(failedQueue.pending, 0, "nothing is left pending")
            checkEqual(failedQueue.done, 1, "one keeper is in Immich")
            checkEqual(failedQueue.failed, 1, "one keeper failed")
            checkEqual(failedQueue.items.count, 1, "the failed row is listed")
            checkEqual(failedQueue.items.first?.stem, "DSCF0001", "the failed row names its stem")
            checkEqual(failedQueue.items.first?.date, folder, "the failed row names its archive day")
            check(failedQueue.items.first?.lastError?.isEmpty == false,
                  "the failed row says why")

            // MARK: POST /api/immich/retry

            let retried = try await client.request("POST", "/api/immich/retry")
            checkEqual(retried.status, 200, "the retry route answers")
            let retry = try retried.decode(ImmichRetryResponse.self)
            checkEqual(retry.requeued, 1, "the failed row is requeued")
            checkEqual(retry.pending, 1, "and is pending again")
            checkEqual(retry.failed, 0, "nothing is failed after the retry")

            // MARK: a disconnected client is dropped

            stream.close()
            // Writes to the closed socket are what the server notices; a few
            // events give the transport room to see the peer is gone.
            for _ in 0..<4 {
                host.bus.publish(.sessionFinalized(id: "gone"))
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            waitUntil("the disconnected client is dropped", within: 10) {
                host.bus.subscriberCount == 0
            }

            // MARK: stop() with a client still connected

            let lingering = try EventStream(port: host.port, token: host.token)
            _ = try lingering.readHeaders()
            waitUntil("the lingering client is subscribed", within: 5) {
                host.bus.subscriberCount == 1
            }
            let stopped = LockedBox(false)
            Task { await host.stop(); stopped.update { $0 = true } }
            waitUntil("stop() ends a connected event stream instead of hanging", within: 10) {
                stopped.snapshot()
            }
        } catch {
            await host.stop()
            throw error
        }
        await host.stop()
    }

    // MARK: - routes exist only on a host with the features

    asyncBlock("routes absent") {
        let (root, cfg) = try tempLibrary("absent")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(inboxFile(root, "2026-07-10", "DSCF0003.JPG"), Data(repeating: 0x44, count: 32))
        let host = try ImmichHost(root: root, cfg: cfg)
        try await host.start(immich: false)
        do {
            checkEqual(try await host.client.request("GET", "/api/immich/status").status, 404,
                       "a host with no Immich target has no status route")
            checkEqual(try await host.client.request("POST", "/api/immich/retry").status, 404,
                       "a host with no Immich target has no retry route")
            checkEqual(try await host.client.request("GET", "/api/events").status, 404,
                       "a host with no event bus has no event route")
            let health = try await host.client.request("GET", "/api/health")
            checkEqual(try health.decode(HealthResponse.self).immich, nil,
                       "health omits the immich field without a target")
        } catch {
            await host.stop()
            throw error
        }
        await host.stop()
    }
}

/// Polls `condition` until it holds or `seconds` pass, so a state that never
/// arrives fails a check instead of hanging.
private func waitUntil(_ label: String, within seconds: TimeInterval,
                       _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { break }
        Thread.sleep(forTimeInterval: 0.05)
    }
    check(condition(), label)
}
