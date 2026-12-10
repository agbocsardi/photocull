import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// ImmichClient.swift — the Immich upload client (docs/REMOTE-CULL.md §9).
//
// Only the two calls a later Finalize hand-off needs: check the server is
// there, and upload one original. No decoding, no stacking, no metadata edits:
// a capture's JPG and RAW go up as two separate assets with the same capture
// timestamps. Immich v3 has no automatic RAW+JPG stacking (only the manual
// `/api/stacks` CRUD), so grouping — if wanted — belongs to the hand-off.
//
// Targeted at Immich v3's OpenAPI spec (v3.4.2, `open-api/immich-openapi-specs.json`
// in the Immich repository):
//   GET  /api/server/ping          -> {"res":"pong"}
//   POST /api/assets               multipart/form-data (AssetMediaCreateDto:
//                                  assetData, filename, fileCreatedAt,
//                                  fileModifiedAt); 201 + {"status":"created"},
//                                  or 200 + {"status":"duplicate"} when the
//                                  optional `x-immich-checksum` header already
//                                  matches an asset of this user.
// API keys travel in `x-api-key` (components.securitySchemes.api_key).
//
// The API key is always a parameter. Nothing here reads it from a file, an
// environment variable or a config, and no message ever includes it.

/// A failed Immich call, or a file that could not be prepared for upload.
public enum ImmichError: Error, CustomStringConvertible, Sendable, Equatable {
    /// No HTTP response at all: DNS, connection or timeout.
    case transport(String)
    /// Immich answered with a non-2xx status.
    case http(status: Int, message: String)
    /// The response was not the JSON the contract expects.
    case unexpectedResponse(String)
    /// The local file could not be streamed into the multipart body.
    case file(String)

    public var description: String {
        switch self {
        case .transport(let message): return "Immich is unreachable: \(message)"
        case .http(let status, let message): return "Immich answered HTTP \(status): \(message)"
        case .unexpectedResponse(let message): return "Unexpected Immich response: \(message)"
        case .file(let message): return message
        }
    }
}

/// Sendable client for Immich's upload API.
///
/// `baseURL` is the Immich server origin (`http://127.0.0.1:2283`); the client
/// adds `/api/...` itself. One client can be shared: uploads are capped at
/// `maxConcurrentUploads` inside it.
public struct ImmichClient: Sendable {
    /// Uploads in flight at once per client. Two is enough for Immich's
    /// importer and keeps a RAW+JPG pair from saturating the link.
    public static let maxConcurrentUploads = 2

    private let origin: URL
    private let apiKey: String
    private let spoolDirectory: URL
    private let http: SessionOwner
    private let uploads: UploadLimiter

    /// - Parameters:
    ///   - baseURL: the Immich server origin. A trailing `/api` is accepted.
    ///   - apiKey: an Immich API key with the `asset.upload` permission.
    ///   - spoolDirectory: where the multipart bodies are written before they
    ///     are streamed (docs/REMOTE-CULL.md §9). The system temp directory by
    ///     default; a host whose `TMPDIR` is RAM-backed passes one on disk.
    public init(baseURL: URL, apiKey: String,
                spoolDirectory: URL = FileManager.default.temporaryDirectory) {
        self.origin = Self.origin(baseURL)
        self.apiKey = apiKey
        self.spoolDirectory = spoolDirectory
        self.http = SessionOwner()
        self.uploads = UploadLimiter(limit: Self.maxConcurrentUploads)
    }

    /// `GET /api/server/ping`: `true` when Immich answers `pong`.
    ///
    /// Ping is unauthenticated in Immich, so this proves reachability and that
    /// the URL is an Immich server, not that the API key is valid. A wrong key
    /// surfaces as a 401 from `upload`.
    public func ping() async throws -> Bool {
        var request = URLRequest(url: url(["api", "server", "ping"]))
        request.httpMethod = "GET"
        let (data, response) = try await send(request)
        return try Self.decode(PingResponse.self, response: response, body: data).res == "pong"
    }

    /// Upload one original with `POST /api/assets`.
    ///
    /// Returns once Immich holds the asset: `created`, or `duplicate` when the
    /// user already has those exact bytes (HTTP 200). Repeating an upload is
    /// therefore safe.
    ///
    /// The multipart body is spooled to a private temporary file and streamed
    /// from disk by URLSession, so a RAW never sits in memory; the SHA-1
    /// Immich dedupes by is computed in the same pass.
    ///
    /// Cancelling the calling task cancels the transfer, drops the spool file
    /// and frees the slot at once (and throws `CancellationError`), whether the
    /// upload was streaming or still queued behind `maxConcurrentUploads`.
    ///
    /// `deviceAssetId` is PhotoCull's stable id for the photo (the session
    /// stem). It is accepted for the agreed signature and not sent — Immich v3
    /// has no such field (v3.0 removed it; dedupe is by checksum), so the value
    /// stays for the caller's retry bookkeeping only.
    ///
    /// `filename` is the name Immich stores the asset under. Nil, the default,
    /// keeps the file's own name; the hand-offs pass the original JPG's name for
    /// an edited keeper, so the edited bytes stand in for that photo's JPG
    /// instead of arriving as a second copy beside it (§9, §10).
    ///
    /// Returns the asset id Immich reports for the created or duplicate asset
    /// (nil if the server sent none).
    @discardableResult
    public func upload(fileAt file: URL, deviceAssetId: String,
                       fileCreatedAt: Date, fileModifiedAt: Date,
                       filename: String? = nil) async throws -> String? {
        try Task.checkCancellation()
        // `withSlot` takes a `@Sendable` closure, which keeps `sendUpload` off the
        // limiter's executor: the two spools are disk work and must not
        // serialise behind each other.
        return try await uploads.withSlot {
            try await sendUpload(file, filename: filename,
                                 createdAt: fileCreatedAt, modifiedAt: fileModifiedAt)
        }
    }

    private func sendUpload(_ file: URL, filename: String?, createdAt: Date,
                            modifiedAt: Date) async throws -> String? {
        let boundary = "photocull-\(UUID().uuidString)"
        let (created, modified) = (Self.iso8601(createdAt), Self.iso8601(modifiedAt))
        let body = try ImmichMultipart.spool(fileAt: file, filename: filename, boundary: boundary,
                                             createdAt: created, modifiedAt: modified,
                                             in: spoolDirectory)
        defer { try? FileManager.default.removeItem(at: body.folder) }

        var request = URLRequest(url: url(["api", "assets"]))
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        // Lets Immich answer `duplicate` without storing the bytes.
        request.setValue(body.sha1Base64, forHTTPHeaderField: "x-immich-checksum")
        // A whole RAW on a slow link may take minutes; the session's 60 s
        // default would cut it off on Linux, where this is a total timeout.
        request.timeoutInterval = 30 * 60

        let (data, response) = try await send(request, uploading: body.file)
        let result = try Self.decode(UploadResponse.self, response: response, body: data)
        guard result.status == "created" || result.status == "duplicate" else {
            throw ImmichError.unexpectedResponse("unknown upload status \(result.status)")
        }
        return result.id
    }

    // MARK: - HTTP

    private func url(_ path: [String]) -> URL {
        path.reduce(origin) { $0.appendingPathComponent($1) }
    }

    /// Immich serves its API under `/api`; accept the origin with or without it.
    private static func origin(_ baseURL: URL) -> URL {
        baseURL.pathComponents.last == "api" ? baseURL.deletingLastPathComponent() : baseURL
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await http.session.data(for: request)
        } catch {
            // A cancelled caller is not a transport failure: it must stop, not retry.
            try Task.checkCancellation()
            throw ImmichError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw ImmichError.unexpectedResponse("no HTTP response")
        }
        return (data, http)
    }

    /// Streams `body` from disk: URLSession reads the file itself, so neither the
    /// RAW nor the multipart copy is ever held in memory.
    ///
    /// The transfer follows the calling task: cancelling it cancels the
    /// URLSession task too, which a bare continuation cannot do. Without this a
    /// cancelled upload would hold its connection, spool file and limiter slot
    /// until the 30-minute timeout, and then report success.
    private func send(_ request: URLRequest, uploading body: URL) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let transfer = UploadTransfer()
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                transfer.start(http.session, request: request, file: body, continuation)
            }
        } onCancel: {
            transfer.cancel()
        }
        // Checked again after the wait: the transfer may have failed *because*
        // it was cancelled, or finished just as the caller gave up.
        try Task.checkCancellation()
        switch outcome {
        case .success(let (data, response)):
            guard let http = response as? HTTPURLResponse else {
                throw ImmichError.unexpectedResponse("no HTTP response")
            }
            return (data, http)
        case .failure(let error):
            throw (error as? ImmichError) ?? ImmichError.transport(error.localizedDescription)
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, response: HTTPURLResponse,
                                             body: Data) throws -> T {
        guard (200..<300).contains(response.statusCode) else {
            throw ImmichError.http(status: response.statusCode, message: message(from: body))
        }
        do {
            return try JSONDecoder().decode(type, from: body)
        } catch {
            throw ImmichError.unexpectedResponse("HTTP \(response.statusCode) without the expected JSON")
        }
    }

    /// Immich errors are `{"message": "..."}`, an array of messages for some
    /// validation failures, or `{"error": "..."}`.
    private static func message(from body: Data) -> String {
        struct StringError: Decodable { let message: String }
        struct ListError: Decodable { let message: [String] }
        struct CodeError: Decodable { let error: String }
        if let text = (try? JSONDecoder().decode(StringError.self, from: body))?.message { return text }
        if let list = (try? JSONDecoder().decode(ListError.self, from: body))?.message {
            return list.joined(separator: "; ")
        }
        if let code = (try? JSONDecoder().decode(CodeError.self, from: body))?.error { return code }
        let text = String(decoding: body.prefix(200), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "no details" : text
    }

    /// Immich's DTO examples use `2024-01-01T00:00:00.000Z`.
    private static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private struct PingResponse: Decodable { let res: String }
    private struct UploadResponse: Decodable { let status: String; let id: String? }
}

/// One in-flight upload: the handle that lets a calling task's cancellation
/// reach its URLSession task, which a bare continuation cannot do.
private final class UploadTransfer: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    func start(_ session: URLSession, request: URLRequest, file: URL,
               _ continuation: CheckedContinuation<Result<(Data, URLResponse), Error>, Never>) {
        lock.lock()
        // Cancellation can arrive before the task exists; answer it here rather
        // than start a transfer nobody will ever cancel.
        guard !cancelled else {
            lock.unlock()
            continuation.resume(returning: .failure(CancellationError()))
            return
        }
        let task = session.uploadTask(with: request, fromFile: file) { data, response, error in
            if let error {
                continuation.resume(returning: .failure(error))
            } else if let response {
                continuation.resume(returning: .success((data ?? Data(), response)))
            } else {
                continuation.resume(returning: .failure(ImmichError.unexpectedResponse("no HTTP response")))
            }
        }
        self.task = task
        lock.unlock()
        task.resume()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}

/// At most `limit` uploads in flight; a slot is held until the transfer ends.
///
/// Waiting for a slot is cancellable: a cancelled upload leaves the queue at
/// once instead of waiting for a transfer to finish, and it is never handed a
/// slot it will not use.
private actor UploadLimiter {
    private let limit: Int
    private var active = 0
    private var waiting: [Waiter] = []

    init(limit: Int) { self.limit = limit }

    /// Runs `operation` holding a slot. `operation` is `@Sendable`, so it runs
    /// off this actor: spooling a RAW is disk work that must not serialise the
    /// other upload (or anyone waiting on the limiter).
    func withSlot<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        let waiter = Waiter()
        try await withTaskCancellationHandler {
            try await acquire(waiter)
        } onCancel: {
            // Detached: the cancellation path must not queue behind the caller's
            // actor (a blocked MainActor would otherwise delay it).
            Task.detached { await self.cancel(waiter) }
        }
        defer { release() }
        return try await operation()
    }

    /// Takes a slot now, or queues `waiter` until one frees.
    private func acquire(_ waiter: Waiter) async throws {
        if Task.isCancelled { throw CancellationError() }
        if active < limit, waiting.isEmpty {
            active += 1
            return
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // The cancellation handler may already have run, found no waiter to
            // drop and left the flag set: never queue a cancelled upload.
            guard !waiter.cancelled else {
                continuation.resume(throwing: CancellationError())
                return
            }
            waiter.continuation = continuation
            waiting.append(waiter)
        }
    }

    /// Stops waiting: the caller was cancelled.
    private func cancel(_ waiter: Waiter) {
        waiter.cancelled = true
        guard let continuation = waiter.continuation else { return }
        waiter.continuation = nil
        waiting.removeAll { $0 === waiter }
        continuation.resume(throwing: CancellationError())
    }

    /// Frees a slot: the oldest live waiter inherits it, cancelled waiters are
    /// answered instead, and only an empty queue lowers the in-flight count.
    private func release() {
        while let waiter = waiting.first {
            waiting.removeFirst()
            guard let continuation = waiter.continuation else { continue }
            waiter.continuation = nil
            guard !waiter.cancelled else {
                continuation.resume(throwing: CancellationError())
                continue
            }
            continuation.resume()
            return
        }
        active -= 1
    }

    /// One queued upload's registration. Only this actor reads or writes it
    /// (`@unchecked Sendable` is the hand-off into the actor, not shared use);
    /// the flags make a cancellation and a freed slot mutually exclusive, so the
    /// continuation is resumed exactly once.
    private final class Waiter: @unchecked Sendable {
        var continuation: CheckedContinuation<Void, Error>?
        var cancelled = false
    }
}

/// Owns the one session a client uses, so its delegate and connections are
/// released with the last copy of the client.
private final class SessionOwner: @unchecked Sendable {
    let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        // Ping and error responses should fail fast; an upload raises its own
        // timeout, which Linux treats as a total transfer limit.
        configuration.timeoutIntervalForRequest = 60
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }
}

/// Never follow a redirect with the API key or a photo body.
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
