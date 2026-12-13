#if canImport(Darwin)
import Darwin
import Foundation
import PhotoCullServer

// RemoteHTTPTransport.swift — the Home Server client's one URLSession
// (docs/ARCHITECTURE.md §4.2).
//
// Deliberately boring: ephemeral, the bearer token as a header, no cookie or URL
// cache (the client's caches are files it owns and indexes itself), and no
// redirects — a redirect would carry the token and a photo body somewhere the
// origin check never approved. `invalidate()` is final: it cancels whatever is
// in flight and releases the session's delegate.

final class RemoteHTTPTransport: @unchecked Sendable {
    struct Reply {
        var status: Int
        var body: Data
        var eTag: String?
    }

    let origin: URL
    private let session: URLSession
    /// Guards `closed`, `tasks` and `streams`: a request is created and
    /// registered under it, and `invalidate()` flips `closed` under it, so no
    /// request is ever started on an invalidated session (that raises an
    /// Objective-C exception, not a Swift error).
    private let lock = NSLock()
    private var closed = false
    private var tasks: [Int: URLSessionTask] = [:]
    /// Event streams being read. They are cancelled through their Swift task;
    /// the session is invalidated once the last one has left.
    private var streams = 0

    init(origin: URL, token: String) {
        self.origin = origin
        let config = URLSessionConfiguration.ephemeral
        // One request is one small answer or one JPEG: a stalled request is
        // retried, not waited on. No resource timeout, because the event stream
        // is deliberately long-lived; a file upload sets its own, longer one.
        config.timeoutIntervalForRequest = 20
        config.urlCache = nil
        config.httpAdditionalHeaders = ["Authorization": "Bearer \(token)"]
        session = URLSession(configuration: config, delegate: RemoteNoRedirect(),
                             delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// Final: refuses every later request with `RemoteLibraryError.stopped`,
    /// cancels the ones in flight, and invalidates the session (which releases
    /// its delegate) — at once, or when the last event stream has left.
    func invalidate() {
        let (inFlight, now): ([URLSessionTask], Bool) = lock.withLock {
            closed = true
            let inFlight = Array(tasks.values)
            tasks = [:]
            return (inFlight, streams == 0)
        }
        for task in inFlight { task.cancel() }
        if now { session.invalidateAndCancel() }
    }

    /// One request. `bodyStream` (with its `length`) streams a file from disk
    /// instead of holding it in memory; `timeout` overrides the 20 s default.
    /// Cancelling the calling task cancels the request.
    func send(_ method: String, path: String, body: Data? = nil,
              bodyStream: InputStream? = nil, length: Int64 = 0,
              timeout: Double? = nil) async throws -> Reply {
        var request = URLRequest(url: try url(path: path))
        request.httpMethod = method
        if let bodyStream {
            request.httpBodyStream = bodyStream
            request.setValue(String(length), forHTTPHeaderField: "Content-Length")
        } else {
            request.httpBody = body
        }
        if let timeout { request.timeoutInterval = timeout }
        let handle = TaskHandle()
        let (data, response): (Data, URLResponse) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task: URLSessionDataTask? = lock.withLock {
                    guard !closed else { return nil }
                    let task = session.dataTask(with: request) { [weak self] data, response, error in
                        self?.finished(handle.identifier)
                        if let error {
                            continuation.resume(throwing: error)
                        } else if let data, let response {
                            continuation.resume(returning: (data, response))
                        } else {
                            continuation.resume(throwing: URLError(.badServerResponse))
                        }
                    }
                    handle.identifier = task.taskIdentifier
                    tasks[task.taskIdentifier] = task
                    return task
                }
                guard let task else {
                    continuation.resume(throwing: RemoteLibraryError.stopped)
                    return
                }
                handle.start(task)
            }
        } onCancel: {
            handle.cancel()
        }
        guard let http = response as? HTTPURLResponse else {
            throw RemoteLibraryError.serverError(status: 0, message: "the response is not HTTP")
        }
        return Reply(status: http.statusCode, body: data,
                     eTag: http.value(forHTTPHeaderField: "ETag").map(Self.normalizedETag))
    }

    /// A long-lived `GET` read as bytes (the event stream), handed to `body`
    /// for as long as it reads. The session stays valid until `body` returns.
    func stream<T>(path: String,
                   _ body: (URLSession.AsyncBytes, URLResponse) async throws -> T) async throws -> T {
        var request = URLRequest(url: try url(path: path))
        request.httpMethod = "GET"
        let admitted: Bool = lock.withLock {
            guard !closed else { return false }
            streams += 1
            return true
        }
        guard admitted else { throw RemoteLibraryError.stopped }
        defer {
            let last: Bool = lock.withLock {
                streams -= 1
                return closed && streams == 0
            }
            if last { session.invalidateAndCancel() }
        }
        let (bytes, response) = try await session.bytes(for: request)
        return try await body(bytes, response)
    }

    private func finished(_ identifier: Int?) {
        guard let identifier else { return }
        lock.withLock { _ = tasks.removeValue(forKey: identifier) }
    }

    /// The task behind one `send`, so a cancellation that races its creation
    /// still reaches it.
    private final class TaskHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var cancelled = false
        var identifier: Int?

        func start(_ task: URLSessionTask) {
            let cancelNow: Bool = lock.withLock {
                self.task = task
                return cancelled
            }
            task.resume()
            if cancelNow { task.cancel() }
        }

        func cancel() {
            let task: URLSessionTask? = lock.withLock {
                cancelled = true
                return self.task
            }
            task?.cancel()
        }
    }

    private func url(path: String) throws -> URL {
        guard let url = URL(string: path, relativeTo: origin)?.absoluteURL else {
            throw RemoteLibraryError.invalidServer("Could not build a request URL for \(path).")
        }
        return url
    }

    /// Strips a weak marker and quotes so a stored ETag has one spelling.
    static func normalizedETag(_ value: String) -> String {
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

// MARK: - The client's side of the wire

extension RemoteLibraryClient {
    typealias HTTPReply = RemoteHTTPTransport.Reply

    /// Every API request goes through the health gate first (`requireHealth`);
    /// a transport failure forgets the verdict, so whatever answers next at
    /// this origin is checked again before anything is sent.
    func send(_ method: String, path: String, body: Data? = nil,
              bodyStream: InputStream? = nil, length: Int64 = 0,
              timeout: Double? = nil) async throws -> HTTPReply {
        try await requireHealth()
        return try await sendUnchecked(method, path: path, body: body, bodyStream: bodyStream,
                                       length: length, timeout: timeout)
    }

    func sendUnchecked(_ method: String, path: String, body: Data? = nil,
                       bodyStream: InputStream? = nil, length: Int64 = 0,
                       timeout: Double? = nil) async throws -> HTTPReply {
        do {
            return try await transport.send(method, path: path, body: body,
                                            bodyStream: bodyStream, length: length,
                                            timeout: timeout)
        } catch {
            let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
            if !cancelled { forgetHealth() }
            throw error
        }
    }

    /// The host's `{"error": "…"}` body when it sent one.
    static func message(_ reply: HTTPReply) -> String? {
        struct ErrorBody: Decodable { var error: String }
        guard let body = try? JSONDecoder().decode(ErrorBody.self, from: reply.body),
              !body.error.isEmpty else { return nil }
        return body.error
    }

    static func remoteError(_ reply: HTTPReply, context: String) -> RemoteLibraryError {
        .serverError(status: reply.status,
                     message: message(reply) ?? "\(context) answered HTTP \(reply.status).")
    }

    /// A session id or stem used as one cache path component: a plain, single
    /// component (what the host's own rows always are).
    static func component(_ value: String) throws -> String {
        try requireComponent(value)
        return value
    }

    /// The check alone, for a caller that does not need the value back.
    static func requireComponent(_ value: String) throws {
        guard !value.isEmpty, value != ".", value != "..",
              !value.contains("/"), !value.contains("\\"), !value.contains("\0"),
              !value.utf8.contains(where: { $0 < 0x20 }) else {
            throw RemoteLibraryError.invalidComponent(value)
        }
    }

    static func isOffline(_ error: any Error) -> Bool {
        if error is URLError { return true }
        if case let RemoteLibraryError.serverError(status, _) = error, status == 0 { return true }
        return false
    }
}
#endif
