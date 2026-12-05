import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// ImmichClient.swift — the Immich upload client (docs/REMOTE-CULL.md §8).
//
// Only the two calls a later Finalize hand-off needs: check the server is
// there, and upload one original. No decoding, no stacking, no metadata edits:
// Immich's own RAW+JPG auto-stacker groups the two assets of one capture, so
// both go up separately with the same capture timestamps.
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
    /// Uploads in flight at once. Two is enough for Immich's importer and keeps
    /// a RAW+JPG pair from saturating the link.
    public static let maxConcurrentUploads = 2

    private let origin: URL
    private let apiKey: String
    private let http: SessionOwner
    private let uploads: UploadLimiter

    /// - Parameters:
    ///   - baseURL: the Immich server origin. A trailing `/api` is accepted.
    ///   - apiKey: an Immich API key with the `asset.upload` permission.
    public init(baseURL: URL, apiKey: String) {
        self.origin = Self.origin(baseURL)
        self.apiKey = apiKey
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
    /// `deviceAssetId` is PhotoCull's stable id for the photo. Immich v2 removed
    /// `deviceAssetId` from its upload DTO — dedupe is by checksum now — so it
    /// is not sent; the parameter stays for the caller's retry bookkeeping.
    public func upload(fileAt file: URL, deviceAssetId: String,
                       fileCreatedAt: Date, fileModifiedAt: Date) async throws {
        try Task.checkCancellation()
        try await uploads.withSlot {
            try await sendUpload(file, createdAt: fileCreatedAt, modifiedAt: fileModifiedAt)
        }
    }

    private func sendUpload(_ file: URL, createdAt: Date, modifiedAt: Date) async throws {
        let boundary = "photocull-\(UUID().uuidString)"
        let (created, modified) = (Self.iso8601(createdAt), Self.iso8601(modifiedAt))
        let body = try ImmichMultipart.spool(fileAt: file, boundary: boundary,
                                             createdAt: created, modifiedAt: modified)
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
            throw ImmichError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw ImmichError.unexpectedResponse("no HTTP response")
        }
        return (data, http)
    }

    /// Streams `body` from disk: URLSession reads the file itself, so neither the
    /// RAW nor the multipart copy is ever held in memory.
    private func send(_ request: URLRequest, uploading body: URL) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            http.session.uploadTask(with: request, fromFile: body) { data, response, error in
                if let error {
                    continuation.resume(throwing: ImmichError.transport(error.localizedDescription))
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    continuation.resume(throwing: ImmichError.unexpectedResponse("no HTTP response"))
                    return
                }
                continuation.resume(returning: (data ?? Data(), http))
            }.resume()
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
    private struct UploadResponse: Decodable { let status: String }
}

/// At most `limit` uploads in flight; a slot is held until the transfer ends.
private actor UploadLimiter {
    private let limit: Int
    private var active = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func withSlot<T>(_ operation: () async throws -> T) async throws -> T {
        if active == limit {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiting.append(continuation)
            }
        } else {
            active += 1
        }
        defer { release() }
        return try await operation()
    }

    private func release() {
        if waiting.isEmpty {
            active -= 1
        } else {
            // Hand the slot straight to the oldest waiter.
            waiting.removeFirst().resume()
        }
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
