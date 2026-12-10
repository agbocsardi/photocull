import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PhotoCullCore
import PhotoCullHost
import PhotoCullServer

// Covers the v2 upload routes (docs/ARCHITECTURE.md §3.2) end to end: a real
// `CullServer` on loopback, a temp library, and HTTP requests, so the wire
// contract, the routes' status codes and the host adapter over
// `LibraryUploads` are all exercised together.
//
// The declared ids, stems and bytes are synthetic; every root is a throwaway
// directory under the harness temp root, and nothing outside /tmp is written.

/// A 32×24 JPEG, rendered once and embedded, so the preview route runs on macOS
/// and on Linux without ImageIO or a fixture folder.
private let tinyJPEG = Data(base64Encoded: """
    /9j/4AAQSkZJRgABAQAASABIAAD/4QBARXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAAIKADAAQAAAABAAAAGAAAAAD/wAARCAAYACADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9sAQwACAgICAgIDAgIDBQMDAwUGBQUFBQYIBgYGBgYICggICAgICAoKCgoKCgoKDAwMDAwMDg4ODg4PDw8PDw8PDw8P/9sAQwECAgIEBAQHBAQHEAsJCxAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ/90ABAAC/9oADAMBAAIRAxEAPwD0Siiiv7MP4PCiiigD/9D0Siiiv7MP4PCiiigD/9k=
    """.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: " ", with: ""), options: [])!

// MARK: - Fixtures

/// Runs one async test block on its own thread and waits for it. `check` calls
/// inside the block run while this thread is parked, so the counters stay
/// consistent; a thrown error becomes one failed check.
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
    let root = try makeTempDir("upload-routes-\(tag)")
    try FileManager.default.createDirectory(at: root.appendingPathComponent("inbox"),
                                            withIntermediateDirectories: true)
    let cfg = PCConfig(paths: PathsConfig(inbox: root.appendingPathComponent("inbox").path,
                                          archive: root.appendingPathComponent("archive").path,
                                          dump: root.appendingPathComponent("dump").path),
                       files: PCConfig.defaultConfig().files)
    return (root, cfg)
}

private func sha(_ data: Data) -> String { SyncHash.hex(data) }

/// Deterministic pseudo-photo bytes; `seed` makes two contents differ.
private func bytes(_ count: Int, seed: UInt8 = 0x42) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
}

private func jsonData<T: Encodable>(_ value: T) -> Data {
    (try? JSONEncoder().encode(value)) ?? Data()
}

/// A RAF container whose fixed header fields (big-endian u32 at 84 and 88) point
/// at the embedded JPEG, the shape image-core's preview extraction reads.
private func rafContainer(preview: Data) -> Data {
    let start = 128
    var out = Data(repeating: 0, count: start)
    out.replaceSubrange(0..<15, with: Data("FUJIFILMCCD-RAW".utf8))
    out.replaceSubrange(16..<20, with: Data("0201".utf8))
    withUnsafeBytes(of: UInt32(start).bigEndian) { out.replaceSubrange(84..<88, with: $0) }
    withUnsafeBytes(of: UInt32(preview.count).bigEndian) { out.replaceSubrange(88..<92, with: $0) }
    return out + preview
}

// MARK: - Loopback client

private struct APIResponse {
    var status: Int
    var body: Data
    var headers: [String: String]

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: body)
    }
}

private struct ClientError: Error {
    let message: String
    static func noResponse() -> ClientError { ClientError(message: "the response is not HTTP") }
}

/// One server process's worth of state: a real `CullServer` on a loopback port,
/// a bearer token, and the library it serves.
private final class RoutesServer: @unchecked Sendable {
    let token = "test-token-\(UUID().uuidString)"
    private(set) var port = 0
    private(set) var client: LoopbackClient
    private let server = CullServer()
    private let cfg: PCConfig

    init(cfg: PCConfig) {
        self.cfg = cfg
        self.client = LoopbackClient(port: 0, token: token)
    }

    /// Starts (or restarts) the listener. `upload: false` starts the host the way
    /// the Mac's embedded API would: no upload routes.
    func start(upload: Bool = true) async throws {
        try await server.start(host: "127.0.0.1", port: 0, token: token,
                               backend: LibraryCullBackend(cfg: cfg, hostName: "upload-test"),
                               upload: upload ? CoreUploadReceiver(cfg: cfg) : nil)
        port = await server.boundPort ?? 0
        client = LoopbackClient(port: port, token: token)
    }

    func stop() async {
        await server.stop()
    }

    /// A restart is how a client's resume actually happens: the staging bytes,
    /// not the connection, are the progress.
    func restart() async throws {
        await stop()
        try await start()
    }
}

/// Minimal HTTP over URLSession: the same client stack the shipping host uses
/// (FoundationNetworking on Linux).
private final class LoopbackClient: @unchecked Sendable {
    private let base: URL
    private let session: URLSession

    init(port: Int, token: String) {
        self.base = URL(string: "http://127.0.0.1:\(port)")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        // The preview routes answer `immutable`: a client-side cache would replay
        // a served preview instead of exercising the server's If-None-Match path.
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpAdditionalHeaders = ["Authorization": "Bearer \(token)"]
        self.session = URLSession(configuration: config)
    }

    func request(_ method: String, _ path: String, body: Data? = nil,
                 headers: [String: String] = [:]) async throws -> APIResponse {
        var request = URLRequest(url: URL(string: base.absoluteString + path)!)
        request.httpMethod = method
        request.httpBody = body
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ClientError.noResponse() }
        var fields: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String { fields[name.lowercased()] = value }
        }
        return APIResponse(status: http.statusCode, body: data, headers: fields)
    }
}

/// A temp library, a live server and cleanup for one async test block.
private func withServer(_ tag: String, upload: Bool = true,
                        _ body: @escaping @Sendable (URL, PCConfig, RoutesServer) async throws -> Void) async throws {
    let (root, cfg) = try tempLibrary(tag)
    defer { try? FileManager.default.removeItem(at: root) }
    let server = RoutesServer(cfg: cfg)
    try await server.start(upload: upload)
    do {
        try await body(root, cfg, server)
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
}

// MARK: - Manifest helpers

private func declaredFile(_ name: String, _ data: Data, mtime: Int64) -> UploadFileBody {
    UploadFileBody(name: name, size: Int64(data.count), sha256: sha(data), mtimeNS: mtime)
}

private func photo(_ stem: String, jpg: Data?, raw: Data?,
                   jpgMTime: Int64 = 1_760_000_000_123_456_789,
                   rawMTime: Int64 = 1_760_000_000_987_654_321) -> UploadPhotoBody {
    UploadPhotoBody(stem: stem,
                    jpg: jpg.map { declaredFile("\(stem).JPG", $0, mtime: jpgMTime) },
                    raw: raw.map { declaredFile("\(stem).RAF", $0, mtime: rawMTime) })
}

private func jsonBody(_ response: APIResponse) -> String {
    String(data: response.body, encoding: .utf8) ?? ""
}

private func status(_ response: APIResponse) -> Int { response.status }

// MARK: - Suite

func suiteUploadRoutes() throws {
    let jpegBytes = bytes(300_000, seed: 3)
    let rawBytes = bytes(120_000, seed: 9)

    // MARK: declare → resume → partial PUT → resume at offset → complete → status

    asyncBlock("declare, resume and stream a file") {
        try await withServer("stream") { root, _, server in
            let client = server.client
            let folder = root.appendingPathComponent("inbox").appendingPathComponent("shoot-1")
            let manifest = UploadManifestBody(id: "shoot-1", date: "2026-04-05",
                                              photos: [photo("DSCF1000", jpg: jpegBytes, raw: rawBytes)])

            let declared = try await client.request("POST", "/api/uploads/sessions",
                                                    body: jsonData(manifest))
            checkEqual(status(declared), 200, "declare answers 200")
            let first = try declared.decode(UploadSessionResponse.self)
            checkEqual(first.id, "shoot-1", "the session keeps the client's id")
            checkEqual(first.date, "2026-04-05", "the session keeps the client's date")
            checkEqual(first.status, "open", "a declared session is open")
            checkEqual(first.photos.count, 1, "one declared stem")
            checkEqual(first.photos[0].stem, "DSCF1000", "the stem is uppercased as declared")
            checkEqual(first.photos[0].jpg?.name, "DSCF1000.JPG", "the JPG keeps its declared name")
            checkEqual(first.photos[0].jpg?.state ?? "", "missing", "nothing is staged yet")
            checkEqual(first.photos[0].jpg?.received ?? -1, 0, "no bytes are staged yet")
            checkEqual(first.photos[0].raw?.state ?? "", "missing", "the RAW is missing too")
            check(first.previews.isEmpty, "nothing has a preview yet")
            check(FileManager.default.fileExists(atPath: folder.path),
                  "declaring creates the session folder the files land in")

            // A declared stem is cullable before any bytes arrive.
            let detailResponse = try await client.request("GET", "/api/sessions/shoot-1")
            checkEqual(status(detailResponse), 200, "the culling detail answers for the session")
            let detail = try detailResponse.decode(SessionDetail.self)
            checkEqual(detail.photos.map(\.stem), ["DSCF1000"], "the declared stem is listed")
            check(detail.photos[0].preview.contains("/api/sessions/shoot-1/photos/DSCF1000/preview?v="),
                  "the declared stem has a preview URL")
            check(detail.photos[0].original == nil, "a JPG that has not arrived has no original URL")

            // Re-declaring is a retry, not a change.
            let again = try await client.request("POST", "/api/uploads/sessions",
                                                 body: jsonData(manifest))
            checkEqual(status(again), 200, "a retried declaration answers 200")
            let resumed = try again.decode(UploadSessionResponse.self)
            checkEqual(resumed.rev, first.rev, "a retried declaration bumps no rev")
            checkEqual(resumed.photos[0].jpg?.state ?? "", "missing",
                       "a retried declaration stages nothing")

            // The first half of the JPG. Progress is the staged bytes.
            let half = jpegBytes.count / 2
            let part1 = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-1/files/DSCF1000.JPG?offset=0",
                body: jpegBytes.prefix(half))
            checkEqual(status(part1), 200, "a partial PUT answers 200")
            let part1Body = try part1.decode(UploadFileStatusResponse.self)
            checkEqual(part1Body.state, "partial", "a short file is reported partial")
            checkEqual(part1Body.received, Int64(half), "the partial response reports the bytes held")
            check(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("DSCF1000.JPG").path),
                  "a partial upload stays out of the session folder")

            let midway = try await client.request("GET", "/api/uploads/sessions/shoot-1")
            let midwayBody = try midway.decode(UploadSessionResponse.self)
            checkEqual(midwayBody.photos[0].jpg?.state ?? "", "partial", "status reports partial")
            checkEqual(midwayBody.photos[0].jpg?.received ?? -1, Int64(half),
                       "status reports where a resume starts")

            // The server restart is the resume a client actually sees.
            try await server.restart()
            let resumedClient = server.client
            let afterRestart = try await resumedClient.request("GET", "/api/uploads/sessions/shoot-1")
            checkEqual(status(afterRestart), 200, "status answers after a restart")
            let staged = try afterRestart.decode(UploadSessionResponse.self)
            checkEqual(staged.photos[0].jpg?.state ?? "", "partial",
                       "the staged bytes survive a restart")
            checkEqual(staged.photos[0].jpg?.received ?? -1, Int64(half),
                       "the resume offset survives too")

            // A stale offset is refused rather than trusted.
            let stale = try await resumedClient.request(
                "PUT", "/api/uploads/sessions/shoot-1/files/DSCF1000.JPG?offset=0",
                body: jpegBytes.prefix(half))
            checkEqual(status(stale), 409, "an offset that disagrees with the staged bytes is 409")

            // Resume exactly where the bytes stopped.
            let part2 = try await resumedClient.request(
                "PUT", "/api/uploads/sessions/shoot-1/files/DSCF1000.JPG?offset=\(half)",
                body: jpegBytes.suffix(from: half))
            checkEqual(status(part2), 200, "the resumed PUT answers 200")
            let complete = try part2.decode(UploadFileStatusResponse.self)
            checkEqual(complete.state, "complete", "the final byte completes the file")
            checkEqual(complete.received, Int64(jpegBytes.count), "a complete file received its size")

            let landed = folder.appendingPathComponent("DSCF1000.JPG")
            checkEqual(try Data(contentsOf: landed), jpegBytes, "the declared bytes land in the inbox")
            checkEqual(try SyncHash.stamp(fileAt: landed.path).mtimeNs, 1_760_000_000_123_456_789,
                       "the declared mtime is applied to the landed file")

            let final = try await resumedClient.request("GET", "/api/uploads/sessions/shoot-1")
            let finalBody = try final.decode(UploadSessionResponse.self)
            checkEqual(finalBody.photos[0].jpg?.state ?? "", "complete",
                       "status reports the file complete")
            checkEqual(finalBody.photos[0].raw?.state ?? "", "missing", "the RAW is still missing")
            check(finalBody.status == "open", "a session with a missing file is still open")
            check(finalBody.rev > staged.rev, "completing a file bumps the session rev")

            // Write-once: no second byte for a complete file.
            let rewrite = try await resumedClient.request(
                "PUT", "/api/uploads/sessions/shoot-1/files/DSCF1000.JPG?offset=0", body: Data())
            checkEqual(status(rewrite), 409, "a complete file is write-once (409)")

            // The RAW takes the same path independently.
            let rawPut = try await resumedClient.request(
                "PUT", "/api/uploads/sessions/shoot-1/files/DSCF1000.RAF?offset=0", body: rawBytes)
            checkEqual(status(rawPut), 200, "the RAW uploads after the JPG")
            checkEqual(try rawPut.decode(UploadFileStatusResponse.self).state, "complete",
                       "the RAW completes")
            checkEqual(try Data(contentsOf: folder.appendingPathComponent("DSCF1000.RAF")), rawBytes,
                       "the RAW bytes land untouched")

            // §3.1: the session list carries per-file upload progress, and the
            // detail carries each declared slot's state.
            let listResponse = try await resumedClient.request("GET", "/api/sessions")
            let list = try listResponse.decode(SessionsResponse.self).sessions
                .first { $0.id == "shoot-1" }
            checkEqual(list?.verified ?? -1, 2, "both declared files are verified")
            checkEqual(list?.required ?? -1, 2, "both declared files are required")
            let finalDetailResponse = try await resumedClient.request("GET", "/api/sessions/shoot-1")
            let finalDetail = try finalDetailResponse.decode(SessionDetail.self)
            checkEqual(finalDetail.photos[0].jpgState ?? "", "complete",
                       "the detail reports the JPG slot complete")
            checkEqual(finalDetail.photos[0].rawState ?? "", "complete",
                       "the detail reports the RAW slot complete")
        }
    }

    // MARK: the error codes

    asyncBlock("upload refusals map onto their status codes") {
        try await withServer("errors") { root, _, server in
            let client = server.client
            let small = bytes(50, seed: 5)
            let manifest = UploadManifestBody(id: "shoot-2", date: "2026-04-06",
                                              photos: [photo("DSCF2000", jpg: small, raw: nil)])

            // 400 — a declaration the flow cannot carry out (hash not lowercase hex).
            var invalid = manifest
            invalid.photos[0].jpg?.sha256 = "NOT-A-HASH"
            let badDeclaration = try await client.request("POST", "/api/uploads/sessions",
                                                          body: jsonData(invalid))
            checkEqual(status(badDeclaration), 400, "an invalid declaration is 400")

            // 400 — a body that is not the manifest at all.
            let badJSON = try await client.request("POST", "/api/uploads/sessions",
                                                   body: Data("{\"photos\": 1}".utf8))
            checkEqual(status(badJSON), 400, "malformed manifest JSON is 400")

            // 404 — the session was never declared (the 400 wrote nothing).
            let unknownSession = try await client.request("GET", "/api/uploads/sessions/nope")
            checkEqual(status(unknownSession), 404, "an unknown session is 404")
            let unknownPut = try await client.request(
                "PUT", "/api/uploads/sessions/nope/files/X.JPG?offset=0", body: Data())
            checkEqual(status(unknownPut), 404, "a write to an unknown session is 404")

            // Declare it properly, then refuse the rest.
            let declared = try await client.request("POST", "/api/uploads/sessions",
                                                    body: jsonData(manifest))
            checkEqual(status(declared), 200, "the valid declaration answers 200")

            // 400 — a negative offset.
            let badOffset = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-2/files/DSCF2000.JPG?offset=-1", body: Data())
            checkEqual(status(badOffset), 400, "a negative offset is 400")

            // 404 — a name this manifest never declared.
            let unknownFile = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-2/files/OTHER.JPG?offset=0", body: Data())
            checkEqual(status(unknownFile), 404, "an undeclared file is 404")

            // 409 — an offset that claims bytes the server does not hold.
            let mismatch = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-2/files/DSCF2000.JPG?offset=10",
                body: small.prefix(small.count - 10))
            checkEqual(status(mismatch), 409, "an offset mismatch is 409")

            // 413 — a write past the declared size, and an offset past it.
            let tooMuch = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-2/files/DSCF2000.JPG?offset=0",
                body: small + Data([0x00]))
            checkEqual(status(tooMuch), 413, "a body past the declared size is 413")
            let pastEnd = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-2/files/DSCF2000.JPG?offset=\(small.count + 1)",
                body: Data())
            checkEqual(status(pastEnd), 413, "an offset past the declared size is 413")
            let pastLimit = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-2/files/DSCF2000.JPG?offset=\((1 << 30) + 1)",
                body: Data())
            checkEqual(status(pastLimit), 413, "an offset past the route's limit is 413")

            // The refusals wrote nothing: the file is still missing.
            let afterRefusals = try await client.request("GET", "/api/uploads/sessions/shoot-2")
            checkEqual(try afterRefusals.decode(UploadSessionResponse.self).photos[0].jpg?.state ?? "",
                       "missing", "the refused writes staged nothing")

            // 422 — complete bytes whose SHA-256 is not the declared one.
            var wrongHash = manifest
            wrongHash.photos[0].jpg?.sha256 = String(repeating: "0", count: 64)
            let declaredWrong = try await client.request("POST", "/api/uploads/sessions",
                                                         body: jsonData(wrongHash))
            checkEqual(status(declaredWrong), 409,
                       "re-declaring the same file with another hash is 409")
            // A declaration may carry a hash the client cannot yet prove; the
            // final byte is what checks it.
            var lieSession = UploadManifestBody(id: "shoot-4", date: "2026-04-06",
                                                photos: [photo("DSCF4000", jpg: small, raw: nil)])
            lieSession.photos[0].jpg?.sha256 = String(repeating: "0", count: 64)
            let lieDeclare = try await client.request("POST", "/api/uploads/sessions",
                                                      body: jsonData(lieSession))
            checkEqual(status(lieDeclare), 200, "a declaration may not know the real hash yet")
            let mismatchPut = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-4/files/DSCF4000.JPG?offset=0", body: small)
            checkEqual(status(mismatchPut), 422, "a SHA-256 mismatch is 422")
            let discarded = try await client.request("GET", "/api/uploads/sessions/shoot-4")
            let discardedBody = try discarded.decode(UploadSessionResponse.self)
            checkEqual(discardedBody.photos[0].jpg?.state ?? "", "missing",
                       "the mismatched bytes are discarded")
            checkEqual(discardedBody.photos[0].jpg?.received ?? -1, 0, "nothing is left to resume")

            // 401 — the routes stay behind the token.
            let anonymous = LoopbackClient(port: server.port, token: "wrong-token")
            let noAuth = try await anonymous.request("GET", "/api/uploads/sessions/shoot-2")
            checkEqual(status(noAuth), 401, "the upload routes need the bearer token")
            // The router drops empty path components; the token check must too.
            let slashed = try await anonymous.request("GET", "//api/uploads/sessions/shoot-2")
            checkEqual(status(slashed), 401, "a doubled leading slash still needs the token")

            // 500 — a storage step that cannot run, with no host path in the body.
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".photocull"),
                                                    withIntermediateDirectories: true)
            // A staging path that cannot be a directory: the write has nowhere to
            // stage, which is the host's 500 case.
            let staging = root.appendingPathComponent(".photocull").appendingPathComponent("staging")
            try? FileManager.default.removeItem(at: staging)
            try Data("not a directory".utf8).write(to: staging)
            let storage = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-2/files/DSCF2000.JPG?offset=0", body: Data())
            checkEqual(status(storage), 500, "a filesystem failure is 500")
            check(!jsonBody(storage).contains(root.path), "a 500 does not leak the host's path")
        }
    }

    // MARK: session state: 409 while finalizing, 410 once finalized

    asyncBlock("only an open session accepts uploads") {
        try await withServer("state") { root, cfg, server in
            let client = server.client
            let manifest = UploadManifestBody(id: "shoot-5", date: "2026-04-07",
                                              photos: [photo("DSCF5000", jpg: bytes(20, seed: 2), raw: nil)])
            let declared = try await client.request("POST", "/api/uploads/sessions",
                                                    body: jsonData(manifest))
            checkEqual(status(declared), 200, "the session declares")

            let store = try LibraryStore(root: root)
            defer { store.close() }
            _ = try store.beginFinalize(sessionID: "shoot-5")

            // A finalize in flight claims the session: reads still answer, writes
            // are refused with 409 and nothing lands.
            let statusWhileFinalizing = try await client.request("GET", "/api/uploads/sessions/shoot-5")
            checkEqual(status(statusWhileFinalizing), 200,
                       "status is read-only, so it answers while finalizing")
            checkEqual(try statusWhileFinalizing.decode(UploadSessionResponse.self).status,
                       "finalizing", "status names the state that refuses writes")
            let fileWhileFinalizing = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-5/files/DSCF5000.JPG?offset=0",
                body: bytes(20, seed: 2))
            checkEqual(status(fileWhileFinalizing), 409, "a write while finalizing is 409")
            let previewWhileFinalizing = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-5/previews/DSCF5000", body: tinyJPEG)
            checkEqual(status(previewWhileFinalizing), 409, "a preview while finalizing is 409")
            let redeclareWhileFinalizing = try await client.request(
                "POST", "/api/uploads/sessions", body: jsonData(manifest))
            checkEqual(status(redeclareWhileFinalizing), 409,
                       "re-declaring a finalizing session is 409")

            _ = try store.finalize(sessionID: "shoot-5")

            // A finalized session is gone: its folder and photos are history.
            let statusFinalized = try await client.request("GET", "/api/uploads/sessions/shoot-5")
            checkEqual(status(statusFinalized), 410, "status of a finalized session is 410")
            let putFinalized = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-5/files/DSCF5000.JPG?offset=0", body: Data())
            checkEqual(status(putFinalized), 410, "a write to a finalized session is 410")
            let declareFinalized = try await client.request("POST", "/api/uploads/sessions",
                                                            body: jsonData(manifest))
            checkEqual(status(declareFinalized), 410, "re-declaring a finalized session is 410")
        }
    }

    // MARK: previews ahead of the original

    asyncBlock("a preview uploaded first is served, and survives its original") {
        try await withServer("previews") { root, _, server in
            let client = server.client
            let laterJPEG = bytes(400, seed: 6)
            let manifest = UploadManifestBody(id: "shoot-6", date: "2026-04-08",
                                              photos: [photo("DSCF6000", jpg: laterJPEG, raw: nil)])
            _ = try await client.request("POST", "/api/uploads/sessions", body: jsonData(manifest))

            // Nothing can be previewed before the original has arrived.
            let early = try await client.request("GET", "/api/sessions/shoot-6/photos/DSCF6000/preview")
            checkEqual(status(early), 404, "a preview with no source and no upload is 404")

            let stored = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-6/previews/DSCF6000", body: tinyJPEG)
            checkEqual(status(stored), 204, "storing a preview answers 204")
            checkEqual(stored.body.count, 0, "storing a preview has no body")

            let statusAfter = try await client.request("GET", "/api/uploads/sessions/shoot-6")
            let statusBody = try statusAfter.decode(UploadSessionResponse.self)
            checkEqual(statusBody.previews, ["DSCF6000"], "status reports the preview ready")
            checkEqual(statusBody.photos[0].jpg?.state ?? "", "missing",
                       "the preview arrives before the original")

            let served = try await client.request("GET", "/api/sessions/shoot-6/photos/DSCF6000/preview")
            checkEqual(status(served), 200, "the uploaded preview is served")
            checkEqual(served.headers["content-type"], "image/jpeg", "the preview is a JPEG")
            checkEqual(served.body, tinyJPEG, "the served bytes are the Mac's render")
            guard let etag = served.headers["etag"], !etag.isEmpty else {
                check(false, "the preview answers with an ETag")
                return
            }
            check(true, "the preview answers with an ETag")
            let revalidated = try await client.request(
                "GET", "/api/sessions/shoot-6/photos/DSCF6000/preview",
                headers: ["If-None-Match": etag])
            checkEqual(status(revalidated), 304, "a matching If-None-Match is 304")

            // The original lands with its declared (size, mtime): the uploaded
            // render is still the current preview, not superseded by a re-render.
            let put = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-6/files/DSCF6000.JPG?offset=0", body: laterJPEG)
            checkEqual(status(put), 200, "the original lands")
            let afterOriginal = try await client.request(
                "GET", "/api/sessions/shoot-6/photos/DSCF6000/preview")
            checkEqual(status(afterOriginal), 200, "the preview is still served")
            checkEqual(afterOriginal.body, tinyJPEG,
                       "the uploaded preview stays current once its original arrives")

            // A preview for a stem this session never declared is 404.
            let unknownStem = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-6/previews/DSCF9999", body: tinyJPEG)
            checkEqual(status(unknownStem), 404, "a preview for an unknown stem is 404")
            let unknownSession = try await client.request(
                "PUT", "/api/uploads/sessions/nope/previews/DSCF6000", body: tinyJPEG)
            checkEqual(status(unknownSession), 404, "a preview for an unknown session is 404")

            // A body that is not a JPEG is refused before anything is written.
            let notJPEG = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-6/previews/DSCF6000",
                body: Data("not a JPEG".utf8))
            checkEqual(status(notJPEG), 400, "a preview that is not a JPEG is 400")

            // The cache lives under the library's own state folder, outside the
            // inbox, keyed by the session folder.
            let cached = root.appendingPathComponent(".photocull")
                .appendingPathComponent("previews")
                .appendingPathComponent("shoot-6").appendingPathComponent("DSCF6000.jpg")
            check(FileManager.default.fileExists(atPath: cached.path),
                  "the preview is cached under .photocull/previews, keyed by the session folder")
        }
    }

    // MARK: the RAW may arrive before the JPG it is paired with

    asyncBlock("a landed RAW previews a stem whose declared JPG has not arrived") {
        try await withServer("raw-first") { _, _, server in
            let client = server.client
            let rawBytes = rafContainer(preview: tinyJPEG)
            let manifest = UploadManifestBody(
                id: "shoot-7", date: "2026-04-09",
                photos: [photo("DSCF7000", jpg: bytes(500, seed: 4), raw: rawBytes)])
            _ = try await client.request("POST", "/api/uploads/sessions", body: jsonData(manifest))

            // Only the RAW lands, and no preview was uploaded: the declaration
            // of the missing JPG must not shadow the RAW's embedded JPEG.
            let put = try await client.request(
                "PUT", "/api/uploads/sessions/shoot-7/files/DSCF7000.RAF?offset=0", body: rawBytes)
            checkEqual(status(put), 200, "the RAW lands while the JPG is still declared only")
            let preview = try await client.request("GET", "/api/sessions/shoot-7/photos/DSCF7000/preview")
            checkEqual(status(preview), 200, "the RAW's embedded JPEG serves the preview")
            checkEqual(preview.headers["content-type"], "image/jpeg", "the preview is a JPEG")
            check(!preview.body.isEmpty, "the embedded JPEG was rendered")

            let statusAfter = try await client.request("GET", "/api/uploads/sessions/shoot-7")
            let body = try statusAfter.decode(UploadSessionResponse.self)
            checkEqual(body.photos[0].jpg?.state ?? "", "missing", "the JPG is still missing")
            checkEqual(body.photos[0].raw?.state ?? "", "complete", "the RAW is complete")
            checkEqual(body.previews, ["DSCF7000"], "status reports the RAW-backed preview ready")
        }
    }

    // MARK: health

    asyncBlock("health advertises uploads only where the routes exist") {
        try await withServer("health-on", upload: true) { _, _, server in
            let response = try await server.client.request("GET", "/api/health")
            checkEqual(status(response), 200, "health answers")
            let health = try response.decode(HealthResponse.self)
            checkEqual(health.api, 2, "health reports the API generation (docs/ARCHITECTURE.md §3.1)")
            check(health.upload, "a host with upload routes advertises upload: true")
            // The legacy date-addressed upload protocol is deleted: the host
            // that used to register `/api/sync/*` now answers 404 there.
            let legacy = try await server.client.request("GET", "/api/sync/sessions/2026-04-05")
            checkEqual(status(legacy), 404, "the retired /api/sync routes answer 404")
            check(["dev", "real", "fixture"].contains(health.mode),
                  "health reports the library mode")
        }
        try await withServer("health-off", upload: false) { _, _, server in
            // The Mac's embedded API: culling routes, no upload routes.
            let healthResponse = try await server.client.request("GET", "/api/health")
            let health = try healthResponse.decode(HealthResponse.self)
            check(!health.upload, "the embedded host advertises upload: false")
            let upload = try await server.client.request("GET", "/api/uploads/sessions/x")
            checkEqual(status(upload), 404, "the embedded host has no upload status route")
            let legacySync = try await server.client.request("GET", "/api/sync/sessions/x")
            checkEqual(status(legacySync), 404, "the legacy /api/sync routes are gone")
        }
    }
}
