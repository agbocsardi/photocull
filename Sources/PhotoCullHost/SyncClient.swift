import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PhotoCullCore
import PhotoCullServer

/// One Mac → server pass. The app runs this at utility priority, never on the UI actor.
public struct SyncClient: Sendable {
    private let origin: URL
    private let token: String
    private let mode: LibraryMode
    private let session: URLSession

    public init(server: String, token: String, mode: LibraryMode) throws {
        guard mode != .fixture else { throw Issue("Uploads are disabled in fixture mode.") }
        guard let origin = SyncStore.serverOrigin(server, mode: mode) else {
            throw Issue("Enter the server’s HTTPS origin (without a path). DEV also allows HTTP on loopback.")
        }
        self.origin = origin
        self.token = token
        self.mode = mode
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 120
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    public func run(cfg: PCConfig, progress: @Sendable (String) async -> Void) async throws -> String {
        defer { session.finishTasksAndInvalidate() }
        guard LibraryMode.current == mode else { throw Issue("The library mode changed.") }
        let health: HealthResponse = try await decode(["api", "health"])
        guard health.ok, health.api == 1, health.upload else { throw Issue("This host does not accept uploads.") }
        guard health.mode == (mode == .dev ? "dev" : "real") else {
            throw Issue("Library mode mismatch: the server is \(health.mode); no photos were sent.")
        }

        let inbox = Library.inboxFolder(cfg: cfg, date: "")
        let parent = inbox.deletingLastPathComponent()
        let ledgerRoot = parent.appendingPathComponent(".photocull-sync", isDirectory: true)
        let destinationID = SyncHash.hex(Data((origin.absoluteString + "\n" + inbox.path).utf8))
        let ledger = ledgerRoot.appendingPathComponent(destinationID, isDirectory: true)
        try requireDevPath(inbox)
        try requireDevPath(ledger)
        var skipped = 0
        var firstError: String?
        for row in Library.loadSessions(cfg: cfg) where row.total > 0 {
            try Task.checkCancellation()
            let date = row.date
            do {
                guard SyncStore.validDate(date) else { throw Issue("Not a syncable session date.") }
                try requireDevPath(inbox.appendingPathComponent(date))
                try requireDevPath(parent.appendingPathComponent(".photocull-previews/\(date)"))
                let pairs = try Library.pairs(cfg: cfg, date: date)
                guard !pairs.isEmpty else { continue }
                try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: true)
                skipped += try await sync(date: date, pairs: pairs, cfg: cfg,
                                          ledger: ledger.appendingPathComponent(date + ".json"), progress: progress)
            } catch {
                try Task.checkCancellation()
                if firstError == nil { firstError = "\(date): \(error.localizedDescription)" }
            }
        }
        if let firstError { throw Issue(firstError) }
        if skipped == 0 { return "Up to date" }
        return skipped == 1 ? "Up to date · 1 rejected RAW skipped" : "Up to date · \(skipped) rejected RAWs skipped"
    }

    private struct Entry: Codable, Equatable {
        let stamp: SyncHash.FileStamp
        let sha256: String
        var confirmed: Bool
    }

    private func sync(date: String, pairs: [FilePair], cfg: PCConfig, ledger: URL,
                      progress: @Sendable (String) async -> Void) async throws -> Int {
        let previous = (try? Data(contentsOf: ledger))
            .flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        var entries: [String: Entry] = [:]
        var saved = previous
        func saveLedger() throws {
            guard entries != saved else { return }
            try JSONEncoder().encode(entries).write(to: ledger, options: .atomic)
            saved = entries
        }
        func describe(_ url: URL) throws -> SyncFile {
            try Task.checkCancellation()
            let stamp = try SyncHash.stamp(fileAt: url.path)
            let name = url.lastPathComponent
            guard stamp.size > 0, stamp.size <= SyncStore.maxFileBytes else {
                throw Issue("\(name): invalid size for upload.")
            }
            if let cached = previous[name], cached.stamp == stamp, SyncHash.isValid(cached.sha256) {
                entries[name] = cached
            } else {
                let sha = try SyncHash.hex(fileAt: url.path)
                guard stamp == (try? SyncHash.stamp(fileAt: url.path)) else { throw Issue("\(name) changed while hashing.") }
                entries[name] = Entry(stamp: stamp, sha256: sha, confirmed: false)
            }
            return SyncFile(name: name, size: stamp.size, sha256: entries[name]!.sha256, mtimeNs: stamp.mtimeNs)
        }
        if previous.isEmpty { await progress("Checking \(date)…") }
        let manifest = try SyncManifest(photos: pairs.map { pair in
            try SyncPhoto(stem: pair.stem, jpg: describe(pair.jpg), raw: pair.raw.map(describe))
        })
        let body = try JSONEncoder().encode(SyncStore.validated(manifest, cfg: cfg))
        guard body.count <= SyncStore.maxManifestBytes else { throw Issue("Manifest is too large.") }
        let route = ["api", "sync", "sessions", date]
        let initial: SyncStatusResponse = try await decode(route + ["manifest"], body: body, type: "application/json")
        guard initial.date == date else { throw Issue("The server returned a different session.") }
        let states = Dictionary(initial.files.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        for name in Array(entries.keys) { entries[name]?.confirmed = states[name]?.state == "complete" }
        // Persist source hashes up front, even if a subsequent transfer is interrupted.
        try saveLedger()
        defer { try? saveLedger() }

        let ready = Set(initial.previews)
        for pair in pairs where !ready.contains(pair.stem) {
            try Task.checkCancellation()
            await progress("Sending previews · \(date)")
            guard entries[pair.jpg.lastPathComponent]?.stamp == (try? SyncHash.stamp(fileAt: pair.jpg.path)) else {
                throw Issue("\(pair.jpg.lastPathComponent) changed before preview upload.")
            }
            let preview = try PreviewStore.preview(cfg: cfg, date: date, pair: pair)
            let jpeg = try Data(contentsOf: preview.url)
            guard entries[pair.jpg.lastPathComponent]?.stamp == (try? SyncHash.stamp(fileAt: pair.jpg.path)) else {
                throw Issue("\(pair.jpg.lastPathComponent) changed during preview generation.")
            }
            _ = try await request(route + ["previews", pair.stem], body: jpeg, type: "image/jpeg")
        }

        func send(_ file: SyncFile, from url: URL) async throws {
            guard let status = states[file.name], let entry = entries[file.name] else {
                throw Issue("No upload status for \(file.name).")
            }
            if !entry.confirmed {
                guard entry.stamp == (try? SyncHash.stamp(fileAt: url.path)) else {
                    throw Issue("\(file.name) changed before upload.")
                }
                try await sendOriginal(file, from: url, status: status, route: route + ["files", file.name])
                entries[file.name]?.confirmed = true
            }
        }
        for (pair, photo) in zip(pairs, manifest.photos) where entries[photo.jpg.name]?.confirmed != true {
            await progress("Sending JPGs · \(date)")
            try await send(photo.jpg, from: pair.jpg)
        }
        guard manifest.photos.contains(where: { photo in
            photo.raw.map { entries[$0.name]?.confirmed != true } == true
        }) else { return 0 }

        // Read-only on both sidecars. Refresh during a long RAW pass so new
        // rejections can still stop later RAWs before they are sent.
        var rejected = Set<String>(), refreshed: Date?
        var skipped = 0
        for (pair, photo) in zip(pairs, manifest.photos) {
            guard let raw = photo.raw, let url = pair.raw, entries[raw.name]?.confirmed != true else { continue }
            if refreshed.map({ Date().timeIntervalSince($0) >= 10 }) ?? true {
                let remote: SessionDetail = try await decode(["api", "sessions", date])
                let local = try Session.load(folder: Library.inboxFolder(cfg: cfg, date: date), strict: true)
                rejected = Set(remote.photos.filter { $0.decision == .reject }.map(\.stem))
                rejected.formUnion(pairs.lazy.filter { local.get($0.stem) == .reject }.map(\.stem))
                refreshed = Date()
            }
            if rejected.contains(pair.stem) { skipped += 1; continue }
            await progress("Sending RAWs · \(date)")
            try await send(raw, from: url)
        }
        return skipped
    }

    private func sendOriginal(_ file: SyncFile, from url: URL, status: SyncFileStatus, route: [String]) async throws {
        let verifyingExisting = status.state == "present"
        guard verifyingExisting || status.state == "partial" || status.state == "missing",
              (0...file.size).contains(status.received) else { throw Issue("Invalid status for \(file.name).") }
        var offset = status.received
        let source = verifyingExisting ? nil : try FileHandle(forReadingFrom: url)
        defer { try? source?.close() }
        try source?.seek(toOffset: UInt64(offset))
        repeat {
            try Task.checkCancellation()
            // Bounded chunks work at any resume offset, without copying the
            // remainder to a temporary file or buffering a whole RAW.
            let length = Int(min(file.size - offset, 8 << 20))
            let body = length > 0 ? (try source?.read(upToCount: length) ?? Data()) : Data()
            if !verifyingExisting, body.count != length { throw Issue("\(file.name) was truncated during upload.") }
            let result: SyncFileStatus = try await decode(route, body: body, type: "application/octet-stream", offset: offset)
            guard result.name == file.name else { throw Issue("The server acknowledged a different file.") }
            if result.state == "complete", result.received == file.size { return }
            guard !verifyingExisting, result.state == "partial", result.received == offset + Int64(body.count),
                  result.received > offset, result.received < file.size else { throw Issue("Unexpected upload status for \(file.name).") }
            offset = result.received
        } while true
    }

    private func requireDevPath(_ url: URL) throws {
        guard mode != .dev || LibraryMode.devContains(url.path) else { throw Issue("Sync path is outside the DEV library.") }
    }

    private func decode<T: Decodable>(_ path: [String], body: Data? = nil, type: String? = nil,
                                     offset: Int64? = nil) async throws -> T {
        try JSONDecoder().decode(T.self, from: await request(path, body: body, type: type, offset: offset))
    }

    private func request(_ path: [String], body: Data?, type: String?, offset: Int64? = nil) async throws -> Data {
        try Task.checkCancellation()
        let url = path.reduce(origin) { $0.appendingPathComponent($1) }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if let offset { components.queryItems = [URLQueryItem(name: "offset", value: String(offset))] }
        var req = URLRequest(url: components.url!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let response: (Data, URLResponse)
        if let body {
            req.httpMethod = "PUT"
            req.setValue(type, forHTTPHeaderField: "Content-Type")
            response = try await session.upload(for: req, from: body)
        } else {
            response = try await session.data(for: req)
        }
        guard let http = response.1 as? HTTPURLResponse else { throw Issue("Invalid server response.") }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONDecoder().decode(ServerError.self, from: response.0))?.error
            throw Issue("HTTP \(http.statusCode)" + (message.map { ": \($0)" } ?? ""))
        }
        return response.0
    }

    private struct ServerError: Decodable { let error: String }
    private struct Issue: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// Never follow a redirect with credentials or a photo body.
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
