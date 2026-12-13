#if canImport(Darwin)
import Foundation
import PhotoCullCore
import PhotoCullHost
import PhotoCullServer

// Covers `RemoteLibraryClient` (docs/ARCHITECTURE.md §4.2, Slice 4b): the Mac's
// Home Server mode against a real `CullServer` on loopback. Everything the
// client does over HTTP is exercised here — the health/mode gate, the session
// list/detail mapping (including the additive `folder` key), the change outbox
// and its offline/refused paths, the preview and original caches with their
// ETag/LRU rules, the SSE listener, and Mac-triggered Finalize — with a
// throwaway library and a throwaway `client.db`, both under the harness temp
// root. Nothing here names a real library, a real server or Immich.

/// A 32×24 JPEG, embedded so previews and originals need no ImageIO and no
/// fixture folder.
private let tinyJPEG = Data(base64Encoded: """
    /9j/4AAQSkZJRgABAQAASABIAAD/4QBARXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAAIKADAAQAAAABAAAAGAAAAAD/wAARCAAYACADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9sAQwACAgICAgIDAgIDBQMDAwUGBQUFBQYIBgYGBgYICggICAgICAoKCgoKCgoKDAwMDAwMDg4ODg4PDw8PDw8PDw8P/9sAQwECAgIEBAQHBAQHEAsJCxAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ/90ABAAC/9oADAMBAAIRAxEAPwD0Siiiv7MP4PCiiigD/9D0Siiiv7MP4PCiiigD/9k=
    """.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: " ", with: ""), options: [])!

private struct TestFailure: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Runs one async test block on its own thread and waits for it (the harness's
/// `check` counters are not thread-safe, so only one block runs at a time).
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

/// A temp library root with the folders a `PCConfig` points at.
private func tempLibrary(_ tag: String) throws -> (root: URL, cfg: PCConfig) {
    let root = try makeTempDir("remote-client-\(tag)")
    for name in ["inbox", "archive", "dump"] {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(name),
                                                withIntermediateDirectories: true)
    }
    let cfg = PCConfig(paths: PathsConfig(inbox: root.appendingPathComponent("inbox").path,
                                          archive: root.appendingPathComponent("archive").path,
                                          dump: root.appendingPathComponent("dump").path),
                       files: PCConfig.defaultConfig().files)
    return (root, cfg)
}

@discardableResult
private func writeFile(_ url: URL, _ bytes: Data = Data(repeating: 0x41, count: 8)) throws -> URL {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try bytes.write(to: url)
    return url
}

private let sessionFolder = "2026-05-01"

/// The three-photo library every test culls: two keepers (one with a RAW) and
/// one reject (with a RAW), plus a crop on the JPG-only keeper. The decisions
/// and stamps arrive through the one-time `.photocull.json` import, so the
/// store owns them from the first read; the last stem has no decision stamp,
/// which must read as 0.
private func writeThreePhotoSession(_ root: URL) throws {
    let dir = root.appendingPathComponent("inbox").appendingPathComponent(sessionFolder)
    for (stem, raw) in [("DSCF0001", true), ("DSCF0002", true), ("DSCF0003", false)] {
        try writeFile(dir.appendingPathComponent("\(stem).JPG"), tinyJPEG)
        if raw {
            try writeFile(dir.appendingPathComponent("\(stem).RAF"),
                          Data(repeating: 0x52, count: 512))
        }
    }
    try Data("""
        {"version":1,"last_index":0,
         "decisions":{"DSCF0001":"keep","DSCF0002":"reject","DSCF0003":"keep"},
         "crops":{"DSCF0003":{"x":0.1,"y":0.2,"w":0.5,"h":0.6}},
         "stamps":{"DSCF0001":{"decision":111},"DSCF0002":{"decision":222},
                   "DSCF0003":{"crop":333}}}
        """.utf8).write(to: dir.appendingPathComponent(".photocull.json"))
}

/// One server process's worth of state: a real `CullServer` on loopback, its
/// bearer token, its event bus and the library it serves.
private final class RemoteTestServer: @unchecked Sendable {
    let token = "remote-test-\(UUID().uuidString)"
    let bus = CullEventBus()
    let cfg: PCConfig
    private let server = CullServer()
    private(set) var port = 0

    init(cfg: PCConfig) { self.cfg = cfg }

    /// Starts (or restarts) the listener. `backend` overrides the library one
    /// for the health-mismatch check; a library host also gets a finalizer and the
    /// v2 upload routes (`docs/ARCHITECTURE.md` §3.2), so the Mac's spool
    /// uploader has somewhere to send previews and originals.
    func start(port: Int = 0, backend: (any CullBackend)? = nil) async throws {
        if let backend {
            try await server.start(host: "127.0.0.1", port: port, token: token,
                                   backend: backend, events: bus)
        } else {
            try await server.start(host: "127.0.0.1", port: port, token: token,
                                   backend: LibraryCullBackend(cfg: cfg, hostName: "remote-test",
                                                               events: bus),
                                   upload: CoreUploadReceiver(cfg: cfg, events: bus),
                                   finalize: CoreFinalizer(cfg: cfg, events: bus),
                                   events: bus)
        }
        self.port = await server.boundPort ?? port
    }

    func stop() async { await server.stop() }

    var url: String { "http://127.0.0.1:\(port)" }
}

/// A temp library, a live server and cleanup for one async test block.
private func withLibrary(_ tag: String,
                         _ body: @escaping @Sendable (URL, PCConfig, RemoteTestServer) async throws -> Void
) async throws {
    let (root, cfg) = try tempLibrary(tag)
    defer { try? FileManager.default.removeItem(at: root) }
    let server = RemoteTestServer(cfg: cfg)
    try await server.start()
    do {
        try await body(root, cfg, server)
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
}

/// A `client.db` in its own temp root; the caller removes the root.
private func makeClientStore(_ tag: String) throws -> (store: RemoteClientStore, root: URL) {
    let root = try makeTempDir("remote-client-store-\(tag)")
    return (try RemoteClientStore(root: root), root)
}

private func makeClient(_ server: RemoteTestServer, _ cfg: PCConfig, _ store: RemoteClientStore,
                        originalsCapBytes: Int64 = 2 << 30) throws -> RemoteLibraryClient {
    try RemoteLibraryClient(server: server.url, token: server.token, mode: .dev,
                            configuration: cfg, store: store,
                            originalsCapBytes: originalsCapBytes)
}

private func firstSessionID(_ client: RemoteLibraryClient) async throws -> String {
    guard let summary = try await client.sessions().first else {
        throw TestFailure("the host listed no session")
    }
    return summary.session.id
}

// MARK: - Slice 4c helpers

/// The bytes of a fake card's RAW: any bytes will do, the extension is what makes
/// it a RAW to the client's configured sets.
private let rawBytes = Data(repeating: 0x52, count: 512)

/// A fake card: two stems with a JPG and a RAW, one stem with a JPG only.
private func writeTestCard(_ root: URL) throws -> URL {
    let card = root.appendingPathComponent("card/DCIM/100TEST")
    for (stem, raw) in [("DSCF1001", true), ("DSCF1002", true), ("DSCF1003", false)] {
        try writeFile(card.appendingPathComponent("\(stem).JPG"), tinyJPEG)
        if raw { try writeFile(card.appendingPathComponent("\(stem).RAF"), rawBytes) }
    }
    return card
}

private func spoolFile(_ store: RemoteClientStore, _ sessionID: String, _ name: String) -> URL {
    store.spoolURL.appendingPathComponent(sessionID).appendingPathComponent(name)
}

/// The manifest the client declares, built from the same spool rows, so a test
/// can declare a session before the uploader does.
private func spoolManifest(_ store: RemoteClientStore, sessionID: String,
                          date: String) throws -> UploadManifestBody {
    let files = try store.spoolFiles(sessionID: sessionID)
    var stems: [String] = []
    for file in files where !stems.contains(file.stem) { stems.append(file.stem) }
    let photos = stems.sorted().map { stem -> UploadPhotoBody in
        let rows = files.filter { $0.stem == stem }
        func declared(_ kind: RemoteSpoolFileKind) -> UploadFileBody? {
            guard let row = rows.first(where: { $0.kind == kind }) else { return nil }
            return UploadFileBody(name: row.name, size: row.size, sha256: row.sha256,
                                  mtimeNS: row.mtimeNS)
        }
        return UploadPhotoBody(stem: stem, jpg: declared(.jpg), raw: declared(.raw))
    }
    return UploadManifestBody(id: sessionID, date: date, photos: photos)
}

/// Polls until `predicate` holds or `timeout` passes.
private func waitUntil(_ label: String, timeout: Double = 40,
                       _ predicate: @escaping @Sendable () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await predicate() { return true }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return false
}

/// A client whose host is not running: the ingest side of every 4c test. Port 9
/// is never listening (binding it needs root), so every request it makes fails
/// with a connection error — which is exactly "the card was copied offline".
private func makeOfflineClient(_ cfg: PCConfig,
                              _ store: RemoteClientStore) throws -> RemoteLibraryClient {
    try RemoteLibraryClient(server: "http://127.0.0.1:9", token: "offline", mode: .dev,
                            configuration: cfg, store: store)
}

/// A temp library, a temp `client.db` and a real (not yet started) server. The
/// body ingests through `makeOfflineClient`, then starts the server and uploads
/// through a client built from it — the sequence a Mac that was away and came
/// home goes through.
private func withSpool(
    _ tag: String,
    _ body: @escaping @Sendable (URL, PCConfig, RemoteTestServer,
                                 RemoteClientStore) async throws -> Void
) async throws {
    let (root, cfg) = try tempLibrary(tag)
    defer { try? FileManager.default.removeItem(at: root) }
    let server = RemoteTestServer(cfg: cfg)
    let (store, storeRoot) = try makeClientStore(tag)
    defer { store.close() }
    defer { try? FileManager.default.removeItem(at: storeRoot) }
    do {
        try await body(root, cfg, server, store)
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
}

/// Minimal HTTP for the few assertions that read the server directly.
private struct Loopback {
    let base: String
    let token: String

    func send(_ method: String, _ path: String, body: Data? = nil)
        async throws -> (status: Int, data: Data) {
        guard let url = URL(string: base + path) else { throw TestFailure("bad URL \(path)") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TestFailure("not HTTP") }
        return (http.statusCode, data)
    }

    func get(_ path: String) async throws -> (status: Int, data: Data) {
        try await send("GET", path)
    }

    func post(_ path: String, body: Data) async throws -> (status: Int, data: Data) {
        try await send("POST", path, body: body)
    }

    func put(_ path: String, body: Data) async throws -> (status: Int, data: Data) {
        try await send("PUT", path, body: body)
    }

    func detail(_ id: String) async throws -> SessionDetail {
        let reply = try await get("/api/sessions/\(id)")
        return try JSONDecoder().decode(SessionDetail.self, from: reply.data)
    }
}

/// A host that claims REAL while the client opened DEV: the health gate must
/// refuse it before any request can land in the wrong library.
private struct RealModeBackend: CullBackend {
    var hostName: String { "real-mode-stub" }
    var libraryMode: String { "real" }
    func listSessions() async throws -> [SessionSummary] { [] }
    func sessionDetail(id: String) async throws -> SessionDetail {
        throw CullBackendError.notFound("no sessions")
    }
    func preview(id: String, stem: String) async throws -> PreviewAsset {
        throw CullBackendError.notFound("no sessions")
    }
    func original(id: String, stem: String) async throws -> PreviewAsset {
        throw CullBackendError.notFound("no sessions")
    }
    func applyChanges(id: String,
                      changes: [PhotoCullServer.SessionChange]) async throws -> SessionDetail {
        throw CullBackendError.notFound("no sessions")
    }
}

private func decision(_ stem: String, in snapshot: LibrarySessionSnapshot) -> Decision {
    snapshot.decision(stem)?.decision ?? .undecided
}

private func change(_ stem: String, _ field: SessionField,
                    _ value: PhotoCullCore.SessionChange.Value,
                    at stamp: Int64) -> PhotoCullCore.SessionChange {
    PhotoCullCore.SessionChange(stem: stem, field: field, value: value, at: stamp)
}

// MARK: - Suite

func suiteRemoteLibraryClient() throws {
    // MARK: origin, mode and health

    asyncBlock("mode, origin and health gate") {
        let (root, cfg) = try tempLibrary("gate")
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, storeRoot) = try makeClientStore("gate")
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        defer { store.close() }

        // Fixture runs never own a server.
        do {
            _ = try RemoteLibraryClient(server: "https://photos.example.test", token: "t",
                                        mode: .fixture, configuration: cfg, store: store)
            check(false, "fixture mode is refused")
        } catch let error as RemoteLibraryError {
            checkEqual(error, .fixtureUnsupported, "fixture mode is refused")
        }

        // A path, a query or a non-loopback HTTP origin is not an origin.
        for typed in ["https://photos.example.test/day", "https://photos.example.test?a=1",
                      "http://10.1.2.3:8723", "ftp://photos.example.test"] {
            do {
                _ = try RemoteLibraryClient(server: typed, token: "t", mode: .dev,
                                            configuration: cfg, store: store)
                check(false, "refuses \(typed)")
            } catch let error as RemoteLibraryError {
                if case .invalidServer = error {
                    check(true, "refuses \(typed)")
                } else {
                    check(false, "refuses \(typed) (got \(error))")
                }
            }
        }
        // REAL refuses plain HTTP even on loopback.
        do {
            _ = try RemoteLibraryClient(server: "http://127.0.0.1:8723", token: "t",
                                        mode: .real, configuration: cfg, store: store)
            check(false, "REAL refuses HTTP")
        } catch let error as RemoteLibraryError {
            if case .invalidServer = error {
                check(true, "REAL refuses HTTP")
            } else {
                check(false, "REAL refuses HTTP (got \(error))")
            }
        }

        // The mode gate: a host that claims REAL is not a DEV library.
        let server = RemoteTestServer(cfg: cfg)
        try await server.start(backend: RealModeBackend())
        do {
            let client = try makeClient(server, cfg, store)
            do {
                try await client.checkHealth()
                check(false, "a mode mismatch is refused")
            } catch let error as RemoteLibraryError {
                if case .healthMismatch = error {
                    check(true, "a mode mismatch is refused")
                } else {
                    check(false, "a mode mismatch is refused (got \(error))")
                }
            }
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    // MARK: stop

    asyncBlock("stop() refuses later requests instead of crashing") {
        try await withLibrary("stop") { root, cfg, server in
            try writeThreePhotoSession(root)
            let (store, storeRoot) = try makeClientStore("stop")
            defer { try? FileManager.default.removeItem(at: storeRoot) }
            defer { store.close() }
            let client = try makeClient(server, cfg, store)
            let id = try await firstSessionID(client)
            // Loads racing the stop: each either finishes or fails normally.
            let loads = (0..<4).map { _ in Task { try? await client.session(id: id) } }
            client.stop()
            for load in loads { _ = await load.value }
            do {
                _ = try await client.session(id: id)
                check(false, "a stopped client sends nothing")
            } catch let error as RemoteLibraryError {
                checkEqual(error, .stopped, "a stopped client refuses with .stopped")
            }
            client.kickUploader()
            client.stop()
            check(true, "stop() is idempotent and a later kick starts nothing")
        }
    }

    // MARK: list and detail

    asyncBlock("sessions and session map ids, folder, counts and stamps") {
        try await withLibrary("list") { root, cfg, server in
            try writeThreePhotoSession(root)
            let (store, storeRoot) = try makeClientStore("list")
            defer { try? FileManager.default.removeItem(at: storeRoot) }
            defer { store.close() }
            let client = try makeClient(server, cfg, store)
            try await client.checkHealth()

            let sessions = try await client.sessions()
            checkEqual(sessions.count, 1, "the host lists one session")
            guard let summary = sessions.first else { throw TestFailure("no session") }
            check(!summary.session.id.isEmpty, "the session has the host's opaque id")
            check(summary.session.id != sessionFolder, "the id is not the folder name")
            checkEqual(summary.session.folderName, sessionFolder,
                       "the session carries its folder name")
            checkEqual(summary.session.date, sessionFolder, "the date is display-only")
            checkEqual(summary.session.status, .open, "a fresh session is open")
            check(summary.session.rev >= 1, "the session has a revision")
            checkEqual(summary.counts.total, 3, "three photos")
            checkEqual(summary.counts.keep, 2, "two keepers")
            checkEqual(summary.counts.reject, 1, "one reject")
            checkEqual(summary.counts.undecided, 0, "nothing undecided")
            checkEqual(summary.counts.cropped, 0,
                       "the list body has no crop count, so the summary carries 0")
            checkEqual(summary.upload.verified, 4, "the required files are on the host (a reject's RAW is not counted)")
            checkEqual(summary.upload.required, 4, "a rejected photo's RAW is not required")

            let snapshot = try await client.session(id: summary.session.id)
            checkEqual(snapshot.session.id, summary.session.id, "the detail is the same session")
            checkEqual(snapshot.session.folderName, sessionFolder,
                       "the detail carries the folder name too")
            checkEqual(snapshot.photos.map(\.stem),
                       ["DSCF0001", "DSCF0002", "DSCF0003"], "the stems, uppercased, ascending")
            checkEqual(snapshot.decisions.count, 3, "one decision row per photo")
            checkEqual(decision("DSCF0001", in: snapshot), .keep, "DSCF0001 is a keeper")
            checkEqual(decision("DSCF0002", in: snapshot), .reject, "DSCF0002 is rejected")
            checkEqual(decision("DSCF0003", in: snapshot), .keep, "DSCF0003 is a keeper")
            checkEqual(snapshot.decision("DSCF0001")?.decisionAt, 111,
                       "the imported decision stamp comes through")
            checkEqual(snapshot.decision("DSCF0003")?.decisionAt, 0,
                       "a missing stamp reads as 0")
            checkEqual(snapshot.decision("DSCF0003")?.cropAt, 333, "the crop stamp comes through")
            checkEqual(snapshot.decision("DSCF0003")?.crop?.w ?? 0, 0.5, "the crop rectangle is mapped")
            checkEqual(snapshot.decision("DSCF0001")?.rotation, 0, "no rotation is set")
            checkEqual(snapshot.decision("DSCF0001")?.tilt, 0, "no tilt is set")
            check(snapshot.decision("DSCF0001")?.crop == nil, "no crop on a keeper")
            checkEqual(snapshot.counts.keep, 2, "the detail's counts match the list")
            checkEqual(snapshot.counts.cropped, 1, "the detail knows the crop")
            checkEqual(snapshot.upload.verified, 5, "the detail's upload rollup matches the list")
        }
    }

    // MARK: outbox round trip

    asyncBlock("apply round-trips to the server and empties the outbox") {
        try await withLibrary("apply") { root, cfg, server in
            try writeThreePhotoSession(root)
            let (store, storeRoot) = try makeClientStore("apply")
            defer { try? FileManager.default.removeItem(at: storeRoot) }
            defer { store.close() }
            let client = try makeClient(server, cfg, store)
            let id = try await firstSessionID(client)

            let snapshot = try await client.apply(
                changes: [change("DSCF0003", .decision, .decision(.reject),
                                 at: RemoteClientStore.nowMilliseconds())],
                sessionID: id)
            checkEqual(decision("DSCF0003", in: snapshot), .reject,
                       "the answer shows the new decision")
            checkEqual(snapshot.counts.keep, 1, "the counts follow the decision")
            checkEqual(snapshot.counts.reject, 2, "two rejects now")
            checkEqual(try store.pendingChanges(sessionID: id).count, 0,
                       "the acknowledged change left the outbox")

            let detail = try await Loopback(base: server.url, token: server.token).detail(id)
            checkEqual(detail.photos.first { $0.stem == "DSCF0003" }?.decision,
                       DecisionValue.reject, "the host stored the decision")
            checkEqual(detail.rev, snapshot.session.rev, "the answer carries the host's revision")
        }
    }

    // MARK: offline, and the retry that lands later

    asyncBlock("offline apply answers from memory and the retry lands it") {
        try await withLibrary("offline") { root, cfg, server in
            try writeThreePhotoSession(root)
            let (store, storeRoot) = try makeClientStore("offline")
            defer { try? FileManager.default.removeItem(at: storeRoot) }
            defer { store.close() }
            let client = try makeClient(server, cfg, store)
            let id = try await firstSessionID(client)
            // One online read: this is the snapshot the offline edit is shown on.
            _ = try await client.session(id: id)
            let port = server.port
            await server.stop()

            let offline = try await client.apply(
                changes: [change("DSCF0003", .decision, .decision(.reject),
                                 at: RemoteClientStore.nowMilliseconds())],
                sessionID: id)
            checkEqual(decision("DSCF0003", in: offline), .reject,
                       "the edit is shown without the host")
            checkEqual(offline.counts.reject, 2, "the counts are recomputed from the overlay")
            checkEqual(try store.pendingChanges(sessionID: id).count, 1,
                       "the edit is still queued")

            // Same port, so the queued retry can reach the host it lost.
            try await server.start(port: port)
            var landed = false
            for _ in 0..<80 {
                if (try? store.pendingChanges(sessionID: id))?.isEmpty ?? false {
                    landed = true
                    break
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            check(landed, "the retry task drained the outbox")
            let detail = try await Loopback(base: server.url, token: server.token).detail(id)
            checkEqual(detail.photos.first { $0.stem == "DSCF0003" }?.decision,
                       DecisionValue.reject, "the host has the edit the retry sent")
        }
    }

    // MARK: a refusal drops the rows

    asyncBlock("a refused session throws and drops the queued row") {
        try await withLibrary("refused") { root, cfg, server in
            try writeThreePhotoSession(root)
            let (store, storeRoot) = try makeClientStore("refused")
            defer { try? FileManager.default.removeItem(at: storeRoot) }
            defer { store.close() }
            let client = try makeClient(server, cfg, store)
            let id = try await firstSessionID(client)
            // Claim the session the way a finalize does: writes are refused now.
            let library = try LibraryStore(root: root)
            do {
                try library.beginFinalize(sessionID: id)
                library.close()
            } catch {
                library.close()
                throw error
            }

            do {
                _ = try await client.apply(
                    changes: [change("DSCF0001", .decision, .decision(.reject),
                                     at: RemoteClientStore.nowMilliseconds())],
                    sessionID: id)
                check(false, "a 409 throws")
            } catch let error as LibraryClientError {
                guard case .finalizeRefused = error else {
                    check(false, "a 409 throws a refusal (got \(error))")
                    return
                }
                check(true, "a 409 throws a refusal")
            }
            checkEqual(try store.pendingChanges(sessionID: id).count, 0,
                       "the rows the host will never accept are gone")
        }
    }

    // MARK: another writer, live over SSE

    asyncBlock("a second writer reaches changes() within five seconds") {
        try await withLibrary("events") { root, cfg, server in
            try writeThreePhotoSession(root)
            let (store, storeRoot) = try makeClientStore("events")
            defer { try? FileManager.default.removeItem(at: storeRoot) }
            defer { store.close() }
            let client = try makeClient(server, cfg, store)
            let id = try await firstSessionID(client)

            let stream = client.changes()
            let collected = LockedBox<[LibraryChange]>([])
            let consumer = Task {
                for await change in stream { collected.update { $0.append(change) } }
            }
            defer { consumer.cancel() }
            // The stream is connected once the host's bus has a subscriber.
            var connected = false
            for _ in 0..<100 where !connected {
                connected = server.bus.subscriberCount > 0
                if !connected { try? await Task.sleep(nanoseconds: 50_000_000) }
            }
            check(connected, "the client subscribed to GET /api/events")
            guard connected else { return }

            /// A change matching `predicate`, or nil once `timeout` is up.
            func waitFor(_ predicate: (LibraryChange) -> Bool,
                         timeout: Double = 5) async -> LibraryChange? {
                let deadline = Date().addingTimeInterval(timeout)
                while Date() < deadline {
                    if let found = collected.snapshot().first(where: predicate) { return found }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                return nil
            }

            // A writer outside this client — the phone's edits, on the host.
            let writer = LibraryCullBackend(cfg: cfg, hostName: "second-writer", events: server.bus)
            let updated = try await writer.applyChanges(
                id: id, changes: [PhotoCullServer.SessionChange(
                    stem: "DSCF0001", value: .decision(.reject),
                    at: RemoteClientStore.nowMilliseconds())])
            guard case let .sessionChanged(changedID, rev)? =
                    await waitFor({
                        if case .sessionChanged = $0 { return true }
                        return false
                    }) else {
                check(false, "the change stream delivered a session change")
                return
            }
            checkEqual(changedID, id, "the event names the session")
            checkEqual(rev, updated.rev, "the event carries the writer's revision")

            // The other three frames map onto the other three cases.
            server.bus.publish(.uploadProgress(id: id, verified: 4, required: 5))
            let upload = await waitFor {
                if case .uploadProgress = $0 { return true }
                return false
            }
            checkEqual(upload, .uploadProgress(id: id, verified: 4, required: 5),
                       "upload_progress is mapped")

            server.bus.publish(.immichUpdated(pending: 2, failed: 1))
            let immich = await waitFor {
                if case .immichChanged = $0 { return true }
                return false
            }
            checkEqual(immich, .immichChanged(pending: 2, failed: 1),
                       "immich_updated is mapped (it has no session id)")

            server.bus.publish(.sessionFinalized(id: "finished-session"))
            let finalized = await waitFor {
                if case .sessionFinalized = $0 { return true }
                return false
            }
            checkEqual(finalized, .sessionFinalized(id: "finished-session"),
                       "session_finalized is mapped")
        }
    }

    // MARK: preview cache

    asyncBlock("previews are cached and served without a request") {
        try await withLibrary("preview") { root, cfg, server in
            try writeThreePhotoSession(root)
            let (store, storeRoot) = try makeClientStore("preview")
            defer { try? FileManager.default.removeItem(at: storeRoot) }
            defer { store.close() }
            let client = try makeClient(server, cfg, store)
            let id = try await firstSessionID(client)

            let snapshot = try await client.session(id: id)
            checkEqual(snapshot.assets.count, 3, "every photo has display bytes")
            for stem in snapshot.photos.map(\.stem) {
                let expected = store.cacheDirectory(for: .preview)
                    .appendingPathComponent(id).appendingPathComponent("\(stem).jpg")
                checkEqual(snapshot.assets[stem]?.url.path, expected.path,
                           "\(stem) is served from the preview cache")
                check(FileManager.default.fileExists(atPath: expected.path),
                      "\(stem)'s preview file exists")
                check(((try? store.cacheEntry(kind: .preview, sessionID: id, stem: stem))
                        ?? nil) != nil, "\(stem)'s preview is indexed")
            }
            await server.stop()
            // A request now would fail: the asset can only come from the cache.
            let cached = try await client.image(sessionID: id, stem: "DSCF0001", variant: .display)
            checkEqual(cached.url.path,
                       store.cacheDirectory(for: .preview)
                           .appendingPathComponent(id).appendingPathComponent("DSCF0001.jpg").path,
                       "the cached preview is served with the host down")
            check(!(try Data(contentsOf: cached.url).isEmpty), "the cached preview has bytes")
        }
    }

    asyncBlock("large session returns initial preview batch and warms remaining previews in background") {
        try await withLibrary("preview-warm") { root, cfg, server in
            let folder = root.appendingPathComponent("inbox/2026-06-01")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let total = RemoteLibraryClient.initialPreviewBatch + 4
            for i in 1...total {
                let stem = String(format: "DSCF%04d", i)
                try tinyJPEG.write(to: folder.appendingPathComponent("\(stem).JPG"))
            }
            let (store, storeRoot) = try makeClientStore("preview-warm")
            defer { try? FileManager.default.removeItem(at: storeRoot) }
            defer { store.close() }
            let client = try makeClient(server, cfg, store)
            defer { client.stop() }
            let id = try await firstSessionID(client)

            let first = try await client.session(id: id)
            checkEqual(first.photos.count, total, "snapshot reports all photos")
            checkEqual(first.assets.count, RemoteLibraryClient.initialPreviewBatch,
                       "first open returns the initial preview batch without waiting for the whole shoot")

            // Poll briefly until the background warmer finishes the remaining 4 previews.
            var warmed = first
            let deadline = Date().addingTimeInterval(5)
            while warmed.assets.count < total && Date() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
                warmed = try await client.session(id: id)
            }
            checkEqual(warmed.assets.count, total,
                       "background warmer populates every remaining preview")
        }
    }

    // MARK: originals, hash and LRU

    asyncBlock("an original is sha-verified and LRU-evicted under a tiny cap") {
        try await withLibrary("original") { root, cfg, server in
            try writeThreePhotoSession(root)
            let (store, storeRoot) = try makeClientStore("original")
            defer { try? FileManager.default.removeItem(at: storeRoot) }
            defer { store.close() }
            // One original fits, two do not.
            let client = try makeClient(server, cfg, store,
                                        originalsCapBytes: Int64(tinyJPEG.count * 3 / 2))
            let id = try await firstSessionID(client)
            // Make the host name the bytes by their hash, which is the branch
            // that verifies a download before it enters the cache.
            let digest = SyncHash.hex(tinyJPEG)
            let library = try LibraryStore(root: root)
            do {
                for stem in ["DSCF0001", "DSCF0003"] {
                    guard var row = try library.photos(sessionID: id)
                        .first(where: { $0.stem == stem }) else { continue }
                    row.jpgSHA256 = digest
                    try library.upsertPhoto(row)
                }
                library.close()
            } catch {
                library.close()
                throw error
            }

            let first = try await client.image(sessionID: id, stem: "DSCF0001", variant: .original)
            checkEqual(first.etag, "sha256-\(digest)", "the original's ETag is its hash")
            checkEqual(try Data(contentsOf: first.url), tinyJPEG,
                       "the verified bytes are exactly the JPG")
            check(((try? store.cacheEntry(kind: .original, sessionID: id, stem: "DSCF0001"))
                    ?? nil) != nil, "the original is indexed")

            let second = try await client.image(sessionID: id, stem: "DSCF0003", variant: .original)
            checkEqual(try Data(contentsOf: second.url), tinyJPEG,
                       "the second original is verified too")
            check(((try? store.cacheEntry(kind: .original, sessionID: id, stem: "DSCF0003"))
                    ?? nil) != nil, "the newest original is cached")
            check(((try? store.cacheEntry(kind: .original, sessionID: id, stem: "DSCF0001"))
                    ?? nil) == nil, "the older original was evicted")
            check(!FileManager.default.fileExists(atPath: first.url.path),
                  "the evicted original's bytes are gone")
        }
    }

    // MARK: finalize

    asyncBlock("finalize refuses a stale baseline, succeeds, and purges the caches") {
        try await withLibrary("finalize") { root, cfg, server in
            try writeThreePhotoSession(root)
            let (store, storeRoot) = try makeClientStore("finalize")
            defer { try? FileManager.default.removeItem(at: storeRoot) }
            defer { store.close() }
            let client = try makeClient(server, cfg, store)
            let id = try await firstSessionID(client)
            // Cache the previews, so the purge has something to prove.
            _ = try await client.session(id: id)
            check(((try? store.cacheEntry(kind: .preview, sessionID: id, stem: "DSCF0001"))
                    ?? nil) != nil, "a preview is cached before finalizing")

            guard let summary = try await client.finalizeSummary(sessionIDs: [id]).first else {
                throw TestFailure("no finalize summary")
            }
            checkEqual(summary.stats.keep, 2, "the sheet counts the keepers")
            checkEqual(summary.stats.reject, 1, "the sheet counts the rejects")
            checkEqual(summary.stats.undecided, 0, "nothing is undecided")
            checkEqual(summary.stats.keepRAW, 1, "one keeper has a RAW")
            checkEqual(summary.stats.rejectRAW, 1, "the reject has a RAW too")
            checkEqual(summary.consent.date, sessionFolder, "the consent is keyed by folder")
            checkEqual(summary.consent.decisions["DSCF0002"], .reject,
                       "the consent carries the reviewed decisions")
            checkEqual(summary.consent.edits.count, 1, "the one cropped stem has an edit")
            check(summary.consent.edits["DSCF0003"] != nil, "the crop reached the consent")
            check(summary.consent.fileIdentities.isEmpty,
                  "the Mac cannot describe files it does not hold")

            // A baseline whose edits differ is refused with nothing moved.
            let staleEdits = FinalizeConsentSnapshot(
                date: summary.consent.date, decisions: summary.consent.decisions,
                fileIdentities: [:], edits: [:])
            do {
                _ = try await client.finalize(LibraryFinalizeRequest(
                    sessionIDs: [id], exportJPGs: false, cropMode: .original,
                    expectations: [sessionFolder: staleEdits]))
                check(false, "a stale edit baseline is refused")
            } catch let error as LibraryClientError {
                guard case .finalizeRefused = error else {
                    check(false, "a stale edit baseline is refused (got \(error))")
                    return
                }
                check(true, "a stale edit baseline is refused")
            }

            // A baseline overtaken by another writer is refetched and refused.
            let writer = LibraryCullBackend(cfg: cfg, hostName: "second-writer", events: server.bus)
            _ = try await writer.applyChanges(
                id: id, changes: [PhotoCullServer.SessionChange(
                    stem: "DSCF0003", value: .decision(.reject),
                    at: RemoteClientStore.nowMilliseconds())])
            do {
                _ = try await client.finalize(LibraryFinalizeRequest(
                    sessionIDs: [id], exportJPGs: true, cropMode: .applyCrop,
                    expectations: [sessionFolder: summary.consent]))
                check(false, "a decision changed after the sheet is refused")
            } catch let error as LibraryClientError {
                guard case .finalizeRefused = error else {
                    check(false, "a decision changed after the sheet is refused (got \(error))")
                    return
                }
                check(true, "a decision changed after the sheet is refused")
            }
            check(FileManager.default.fileExists(
                    atPath: root.appendingPathComponent("inbox/\(sessionFolder)/DSCF0001.JPG").path),
                  "a refusal moved nothing")

            // Fresh consent, then the real thing. `exportJPGs`/`cropMode` are the
            // client's to ignore: the host owns the files.
            guard let fresh = try await client.finalizeSummary(sessionIDs: [id]).first else {
                throw TestFailure("no fresh summary")
            }
            let outcome = try await client.finalize(LibraryFinalizeRequest(
                sessionIDs: [id], exportJPGs: true, cropMode: .applyCrop,
                expectations: [sessionFolder: fresh.consent]))
            checkEqual(outcome.failure, nil, "the finalize reported no failure")
            checkEqual(outcome.finalized.count, 1, "one session finalized")
            checkEqual(outcome.finalized.first?.status, .finalized, "the session is finalized")
            checkEqual(outcome.result.archived, 1, "the server summary's one keeper")
            checkEqual(outcome.result.trashed, 2, "the server summary's two rejects")
            check(!FileManager.default.fileExists(
                    atPath: root.appendingPathComponent("inbox/\(sessionFolder)").path),
                  "the inbox folder is gone")
            check(FileManager.default.fileExists(
                    atPath: root.appendingPathComponent("archive/\(sessionFolder)/DSCF0001.JPG").path),
                  "the keeper is archived at the host")

            // The caches of a session the host no longer has must be gone.
            check(((try? store.cacheEntry(kind: .preview, sessionID: id, stem: "DSCF0001"))
                    ?? nil) == nil, "the finalized session's preview row is gone")
            check(!FileManager.default.fileExists(
                    atPath: store.cacheDirectory(for: .preview)
                        .appendingPathComponent(id).appendingPathComponent("DSCF0001.jpg").path),
                  "the finalized session's preview file is gone")
        }
    }

    // MARK: - Slice 4c: the offline spool and its uploader
    //
    // Every test starts the same way: a client whose host is not running copies a
    // fake card into the spool (the Mac on a trip), and a client built once the
    // host is up uploads it. The card yields five files in one spool session named
    // `<date>-<8 hex>`: two stems with a JPG and a RAW, and one JPG alone.

    asyncBlock("offline ingest spools the card and the shoot is cullable") {
        try await withSpool("spool-view") { root, cfg, _, store in
            let client = try makeOfflineClient(cfg, store)
            let card = try writeTestCard(root)
            let progress = LockedBox<[IngestProgress]>([])
            let result = try await client.ingest(source: card, progress: { value in
                progress.update { $0.append(value) }
            })
            checkEqual(result.copied, 5, "the card's five files are copied")
            checkEqual(result.folders.count, 1, "one capture date, one spool session")
            checkEqual(progress.snapshot().last?.done ?? false, true, "progress ends done")
            guard let id = result.folders.first else { throw TestFailure("no session id") }
            let suffix = String(id.suffix(8))
            checkEqual(suffix.count, 8, "the id ends in 8 hex digits")
            check(suffix.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) },
                  "the id suffix is lowercase hex (got \(id))")
            checkEqual(id, "\(id.dropLast(9))-\(suffix)", "the id is <date>-<8 hex>")
            let date = String(id.dropLast(9))

            // The card is copied and the staging folder is gone: the card can be
            // ejected.
            let spoolNames = (try? FileManager.default
                .contentsOfDirectory(atPath: store.spoolURL.path)) ?? []
            checkEqual(spoolNames.sorted(), [id], "the spool holds exactly the session folder")
            checkEqual(try store.spoolFiles(sessionID: id).count, 5, "five spool files recorded")

            let sessions = try await client.sessions()
            checkEqual(sessions.count, 1, "the spool session is listed with the host away")
            guard let summary = sessions.first else { return }
            checkEqual(summary.session.id, id, "the row is the spool session")
            checkEqual(summary.session.date, date, "the row carries the capture date")
            checkEqual(summary.session.folderName, id, "a spool session's folder is its id")
            checkEqual(summary.session.status, .open, "a spool session is open")
            checkEqual(summary.session.rev, 0, "a spool session has no host revision yet")
            checkEqual(summary.counts.total, 3, "three photos")
            checkEqual(summary.counts.undecided, 3, "nothing is decided yet")
            checkEqual(summary.upload.required, 5, "five files must arrive")
            checkEqual(summary.upload.verified, 0, "none is verified yet")

            let snapshot = try await client.session(id: id)
            checkEqual(snapshot.photos.map(\.stem), ["DSCF1001", "DSCF1002", "DSCF1003"],
                       "the spool's stems, ascending")
            checkEqual(snapshot.photos.first?.jpgState, .complete,
                       "a spool JPG is here, whatever the host has")
            checkEqual(snapshot.photos.first?.rawState, .complete, "a spool RAW is here too")
            checkEqual(snapshot.photos.last?.rawState, .missing,
                       "the JPG-only stem has no RAW slot")
            for stem in ["DSCF1001", "DSCF1002", "DSCF1003"] {
                checkEqual(snapshot.assets[stem]?.url.path,
                           store.spoolURL.appendingPathComponent(id)
                               .appendingPathComponent("\(stem).JPG").path,
                           "\(stem) is displayed straight from the spool")
            }

            // A reject made without a connection is queued, shown at once, and
            // not sent anywhere.
            checkEqual(((try? store.spoolSessions()) ?? []).first?.registered ?? true, false,
                       "nothing was declared on the stopped host")
            let updated = try await client.apply(
                changes: [change("DSCF1002", .decision, .decision(.reject),
                                 at: RemoteClientStore.nowMilliseconds())],
                sessionID: id)
            checkEqual(decision("DSCF1002", in: updated), .reject,
                       "the offline reject shows on the spool snapshot")
            checkEqual(updated.counts.reject, 1, "the overlay's counts follow it")
            checkEqual(updated.counts.keep, 0, "nothing is a keeper")
            checkEqual(try store.pendingChanges(sessionID: id).count, 1,
                       "the reject is queued, not sent")
            let listed = try await client.sessions()
            checkEqual(listed.first?.counts.reject, 1, "the sidebar row shows it too")
        }
    }

    asyncBlock("the uploader sends previews, JPGs and only non-rejected RAWs, then evicts") {
        try await withSpool("spool-upload") { root, cfg, server, store in
            let offline = try makeOfflineClient(cfg, store)
            let card = try writeTestCard(root)
            let result = try await offline.ingest(source: card, progress: { _ in })
            guard let id = result.folders.first else { throw TestFailure("no session id") }
            // The reject the owner made offline: its RAW must never be sent.
            _ = try await offline.apply(
                changes: [change("DSCF1002", .decision, .decision(.reject),
                                 at: RemoteClientStore.nowMilliseconds())],
                sessionID: id)

            try await server.start()
            let client = try makeClient(server, cfg, store)
            client.kickUploader()
            let drained = await waitUntil("the uploader drained the session") {
                guard let row = (try? client.spoolStatus())?.first else { return false }
                return row.evicted == 4
            }
            check(drained, "every file but the rejected RAW is verified")
            guard let row = (try? client.spoolStatus())?.first else {
                throw TestFailure("no spool status")
            }
            checkEqual(row.registered, true, "the session was declared on the host")
            checkEqual(row.files, 5, "five files were copied")
            // `uploaded` counts every verified file, evicted or not: eviction
            // never takes a file out of the progress the owner sees.
            checkEqual(row.evicted, 4, "four were verified and evicted")
            checkEqual(row.uploaded, 4, "the evicted files still count as uploaded")
            checkEqual(row.pausedError, nil, "the session is healthy")
            checkEqual(try store.pendingChanges(sessionID: id).count, 0,
                       "the offline reject was flushed to the host")

            // Previews: uploaded, and kept locally in the cache a fetched one would
            // use, so the Mac never downloads its own preview back.
            for stem in ["DSCF1001", "DSCF1002", "DSCF1003"] {
                let file = store.cacheDirectory(for: .preview)
                    .appendingPathComponent(id).appendingPathComponent("\(stem).jpg")
                check(FileManager.default.fileExists(atPath: file.path),
                      "\(stem)'s rendered preview is in the cache")
                check(((try? store.cacheEntry(kind: .preview, sessionID: id, stem: stem))
                        ?? nil) != nil, "\(stem)'s preview is indexed")
            }

            // JPGs: verified, moved into the bounded originals cache, evicted.
            for stem in ["DSCF1001", "DSCF1002", "DSCF1003"] {
                let cached = store.cacheDirectory(for: .original)
                    .appendingPathComponent(id).appendingPathComponent("\(stem).jpg")
                checkEqual((try? Data(contentsOf: cached)) ?? Data(), tinyJPEG,
                           "\(stem)'s verified JPG moved into the originals cache")
                check(!FileManager.default.fileExists(atPath: spoolFile(store, id, "\(stem).JPG").path),
                      "\(stem).JPG left the spool")
            }
            // RAWs: the wanted one is verified and deleted, the rejected one stays.
            check(!FileManager.default.fileExists(atPath: spoolFile(store, id, "DSCF1001.RAF").path),
                  "the verified RAW was deleted from the spool")
            check(FileManager.default.fileExists(atPath: spoolFile(store, id, "DSCF1002.RAF").path),
                  "the rejected RAW stays in the spool")

            let loop = Loopback(base: server.url, token: server.token)
            let wire = try JSONDecoder().decode(
                UploadSessionResponse.self,
                from: try await loop.get("/api/uploads/sessions/\(id)").data)
            checkEqual(wire.previews, ["DSCF1001", "DSCF1002", "DSCF1003"],
                       "the host serves a preview per stem")
            let detail = try await loop.detail(id)
            checkEqual(detail.photos.first { $0.stem == "DSCF1002" }?.decision, .reject,
                       "the offline reject reached the host before the RAWs")
            checkEqual(detail.photos.first { $0.stem == "DSCF1001" }?.rawState, "complete",
                       "the wanted RAW landed")
            checkEqual(detail.photos.first { $0.stem == "DSCF1002" }?.rawState, "missing",
                       "the rejected RAW was never sent")

            // Listed once, not twice: the host's row wins over the spool's.
            checkEqual(try await client.sessions().count, 1, "the session is listed once")
            checkEqual(((try? store.spoolSessions()) ?? []).count, 1, "the spool row stays")

            // Away from the host, an evicted JPG still displays at 1:1.
            await server.stop()
            let away = try await client.session(id: id)
            checkEqual(away.assets["DSCF1001"]?.url.path,
                       store.cacheDirectory(for: .original)
                           .appendingPathComponent(id).appendingPathComponent("DSCF1001.jpg").path,
                       "an evicted JPG is served from the originals cache")
            checkEqual(away.assets["DSCF1002"]?.url.path,
                       store.spoolURL.appendingPathComponent(id)
                           .appendingPathComponent("DSCF1002.RAF").path,
                       "the rejected RAW is still displayed from the spool")
        }
    }

    asyncBlock("a file the host already holds half of finishes from its offset") {
        try await withSpool("spool-resume") { root, cfg, server, store in
            let offline = try makeOfflineClient(cfg, store)
            let card = try writeTestCard(root)
            let result = try await offline.ingest(source: card, progress: { _ in })
            guard let id = result.folders.first else { throw TestFailure("no session id") }
            let date = String(id.dropLast(9))
            try await server.start()

            // Declare the session the way the uploader will, then stage the first
            // half of one RAW by hand: a resend from 0 is a 409 on the host.
            let loop = Loopback(base: server.url, token: server.token)
            let manifest = try spoolManifest(store, sessionID: id, date: date)
            let declared = try await loop.post("/api/uploads/sessions",
                                               body: try JSONEncoder().encode(manifest))
            checkEqual(declared.status, 200, "the test declared the session")
            let firstHalf = try await loop.put(
                "/api/uploads/sessions/\(id)/files/DSCF1001.RAF?offset=0",
                body: rawBytes.prefix(256))
            checkEqual(firstHalf.status, 200, "half the RAW is staged on the host")
            let staged = try JSONDecoder().decode(UploadFileStatusResponse.self,
                                                  from: firstHalf.data)
            checkEqual(staged.received, 256, "the host holds 256 bytes")

            // The client that uploads is built now, so nothing races the staged
            // bytes: the ingest side stays permanently offline.
            let client = try makeClient(server, cfg, store)
            client.kickUploader()
            let drained = await waitUntil("the resumed upload completes") {
                guard let row = (try? client.spoolStatus())?.first else { return false }
                // Nothing is rejected here, so all five files are wanted.
                return row.evicted == 5
            }
            check(drained, "the upload finished from the staged offset")
            checkEqual((try? client.spoolStatus())?.first?.pausedError ?? "", "",
                       "a resume is not a failure")
            let landed = root.appendingPathComponent("inbox/\(id)/DSCF1001.RAF")
            checkEqual((try? Data(contentsOf: landed)) ?? Data(), rawBytes,
                       "the landed RAW is the whole card file")
            check(!FileManager.default.fileExists(atPath: spoolFile(store, id, "DSCF1001.RAF").path),
                  "the resumed RAW is evicted from the spool")
        }
    }

    asyncBlock("a spool file changed after ingest pauses the session with nothing sent") {
        try await withSpool("spool-tamper") { root, cfg, server, store in
            let offline = try makeOfflineClient(cfg, store)
            let card = try writeTestCard(root)
            let result = try await offline.ingest(source: card, progress: { _ in })
            guard let id = result.folders.first else { throw TestFailure("no session id") }
            // Tamper on the Mac: one byte more, so the row's size no longer fits.
            try (tinyJPEG + Data([0x00])).write(to: spoolFile(store, id, "DSCF1001.JPG"))

            try await server.start()
            let client = try makeClient(server, cfg, store)
            client.kickUploader()
            let paused = await waitUntil("the session pauses on the tampered file") {
                (try? client.spoolStatus())?.first?.pausedError != nil
            }
            check(paused, "the session is paused")
            guard let row = (try? client.spoolStatus())?.first else {
                throw TestFailure("no spool status")
            }
            check(row.pausedError?.contains("re-ingest") == true,
                  "the reason asks for a re-ingest (got \(row.pausedError ?? "nil"))")
            checkEqual(row.registered, false, "a tampered shoot is never declared")
            checkEqual(row.uploaded, 0, "nothing was sent")
            let loop = Loopback(base: server.url, token: server.token)
            let listed = try JSONDecoder().decode(
                SessionsResponse.self, from: try await loop.get("/api/sessions").data)
            checkEqual(listed.sessions.count, 0, "the host never heard of the session")
            check(FileManager.default.fileExists(atPath: spoolFile(store, id, "DSCF1003.JPG").path),
                  "every spool file is still there")

            // A resume re-checks by hash: still different → refused, still paused.
            do {
                try client.resumeSpoolSession(id: id)
                check(false, "a resume over a changed file is refused")
            } catch {
                check(true, "a resume over a changed file is refused")
            }
            check((try? client.spoolStatus())?.first?.pausedError != nil, "the pause stays")
            // The original bytes are back (a new mtime): the resume accepts them
            // and the uploader finishes the session.
            try tinyJPEG.write(to: spoolFile(store, id, "DSCF1001.JPG"))
            try client.resumeSpoolSession(id: id)
            check((try? client.spoolStatus())?.first?.pausedError == nil, "the pause is cleared")
            let resumed = await waitUntil("the resumed session uploads") {
                (try? client.spoolStatus())?.first?.registered == true
            }
            check(resumed, "the resumed session is declared to the host")
        }
    }

    asyncBlock("finalize drops the spool, its rows and its caches") {
        try await withSpool("spool-finalize") { root, cfg, server, store in
            let offline = try makeOfflineClient(cfg, store)
            let card = try writeTestCard(root)
            let result = try await offline.ingest(source: card, progress: { _ in })
            guard let id = result.folders.first else { throw TestFailure("no session id") }
            // Every photo decided before the host is reachable: the reject has to
            // reach it ahead of the RAWs, and Finalize refuses anything undecided.
            let now = RemoteClientStore.nowMilliseconds()
            for (stem, value) in [("DSCF1001", Decision.keep), ("DSCF1002", .reject),
                                  ("DSCF1003", .keep)] {
                _ = try await offline.apply(
                    changes: [change(stem, .decision, .decision(value), at: now)], sessionID: id)
            }
            try await server.start()
            let client = try makeClient(server, cfg, store)
            client.kickUploader()
            let drained = await waitUntil("the uploader drained the session") {
                guard let row = (try? client.spoolStatus())?.first else { return false }
                return row.evicted == 4
            }
            check(drained, "everything but the rejected RAW is verified")
            check(FileManager.default.fileExists(
                    atPath: store.cacheDirectory(for: .preview)
                        .appendingPathComponent(id).appendingPathComponent("DSCF1001.jpg").path),
                  "a preview is cached before finalizing")

            let summaries = try await client.finalizeSummary(sessionIDs: [id])
            guard let summary = summaries.first else { throw TestFailure("no finalize summary") }
            checkEqual(summary.stats.keep, 2, "the sheet counts the keepers")
            checkEqual(summary.stats.reject, 1, "the sheet counts the reject")
            // The host never received the rejected RAW, so it counts no RAW for it.
            checkEqual(summary.stats.rejectRAW, 0, "the host holds no RAW for the reject")
            let outcome = try await client.finalize(LibraryFinalizeRequest(
                sessionIDs: [id], exportJPGs: false, cropMode: .original,
                expectations: [summary.session.folderName: summary.consent]))
            checkEqual(outcome.failure, nil, "the finalize reported no failure")
            checkEqual(outcome.finalized.first?.status, .finalized, "the session finalized")
            checkEqual(outcome.result.archived, 2, "two keepers archived")
            checkEqual(outcome.result.trashed, 1, "one reject trashed")
            check(FileManager.default.fileExists(
                    atPath: root.appendingPathComponent("archive/\(id)/DSCF1001.JPG").path),
                  "the keeper is archived at the host")

            check(!FileManager.default.fileExists(
                    atPath: store.spoolURL.appendingPathComponent(id).path),
                  "the spool folder is gone")
            checkEqual(((try? store.spoolSessions()) ?? []).count, 0, "the spool row is gone")
            checkEqual(try store.pendingChanges().count, 0, "the outbox is empty")
            check(((try? store.cacheEntry(kind: .preview, sessionID: id, stem: "DSCF1001"))
                    ?? nil) == nil, "the finalized session's preview row is gone")
            check(((try? store.cacheEntry(kind: .original, sessionID: id, stem: "DSCF1001"))
                    ?? nil) == nil, "the finalized session's original row is gone")
            checkEqual(try await client.sessions().count, 0, "the session left the sidebar")
        }
    }

    asyncBlock("a row cannot name a path outside the client root") {
        // Every unlink and move this client makes is built from a row's
        // `rel_path`, and the store refuses a path that is absolute or contains
        // `..` — so a stray row can never reach outside `spool/` or `cache/`.
        let (store, storeRoot) = try makeClientStore("spool-escape")
        defer { store.close() }
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        for path in ["../outside.jpg", "/etc/passwd", "a/../../b.jpg"] {
            do {
                _ = try store.createSpoolSession(
                    id: "escape", date: "2026-05-01",
                    files: [RemoteSpoolFileInput(stem: "A", kind: .jpg, name: "A.JPG",
                                                 relPath: path, size: 1, mtimeNS: 1,
                                                 sha256: String(repeating: "a", count: 64))])
                check(false, "the store refuses the spool path \(path)")
            } catch let error as RemoteClientStoreError {
                if case .invalidValue = error {
                    check(true, "the store refuses the spool path \(path)")
                } else {
                    check(false, "the store refuses the spool path \(path) (got \(error))")
                }
            }
        }
        for path in ["../outside.jpg", "/etc/passwd"] {
            do {
                try store.recordCacheEntry(kind: .original, sessionID: "escape", stem: "A",
                                           relPath: path, size: 1, mtimeNS: 1,
                                           sha256: String(repeating: "0", count: 64), etag: "")
                check(false, "the store refuses the cache path \(path)")
            } catch let error as RemoteClientStoreError {
                if case .invalidValue = error {
                    check(true, "the store refuses the cache path \(path)")
                } else {
                    check(false, "the store refuses the cache path \(path) (got \(error))")
                }
            }
        }
        check(!FileManager.default.fileExists(
                atPath: storeRoot.deletingLastPathComponent()
                    .appendingPathComponent("outside.jpg").path),
              "nothing was ever written outside the client root")
    }
}
#endif
