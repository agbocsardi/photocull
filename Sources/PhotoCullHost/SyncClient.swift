import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PhotoCullCore
import PhotoCullImage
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

    public func run(cfg: PCConfig, progress: @Sendable (String) async -> Void) async throws -> SyncRunResult {
        defer { session.finishTasksAndInvalidate() }
        guard LibraryMode.current == mode else { throw Issue("The library mode changed.") }
        let health: HealthResponse = try await decode(["api", "health"])
        guard health.ok, health.api == 1, health.upload else { throw Issue("This host does not accept uploads.") }
        guard health.mode == (mode == .dev ? "dev" : "real") else {
            throw Issue("Library mode mismatch: the server is \(health.mode); no photos were sent.")
        }

        let inbox = Library.inboxFolder(cfg: cfg, date: "")
        let ledger = SyncLedger.destinationFolder(origin: origin, inbox: inbox)
        try requireDevPath(inbox)
        try requireDevPath(ledger)

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: inbox.path, isDirectory: &isDir), isDir.boolValue else {
            return SyncRunResult(summary: "Up to date", sessions: [])
        }
        let entries = try FileManager.default.contentsOfDirectory(
            at: inbox, includingPropertiesForKeys: [.isDirectoryKey])
        let dates = entries.compactMap { entry -> String? in
            let name = entry.lastPathComponent
            if name.utf8.first == UInt8(ascii: ".") { return nil }
            let dir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            return dir ? name : nil
        }.sorted(by: >)

        var skipped = 0
        var blocked = 0
        var statuses: [SyncSessionStatus] = []
        var firstError: String?
        for date in dates {
            try Task.checkCancellation()
            do {
                let folder = inbox.appendingPathComponent(date)
                try requireDevPath(folder)
                let hasVisible = try hasVisibleEntries(in: folder)
                guard hasVisible else { continue }
                guard SyncStore.validDate(date) else { throw Issue("Not a syncable session date.") }
                try checkNoSameStemDuplicates(in: folder, cfg: cfg)
                let photos = try SyncLedger.localPhotos(folder: folder, cfg: cfg)
                // Nothing syncable: report it blocked (the folder does hold
                // visible entries) instead of failing every other session.
                guard !photos.isEmpty else {
                    let unsyncable = try SyncUnsyncable.scan(folder: folder, photos: photos)
                    statuses.append(SyncLedger.status(date: date, photos: [], rejects: [], states: [:],
                                                      checked: Date(), unsyncable: unsyncable))
                    blocked += 1
                    continue
                }
                try requireDevPath(inbox.deletingLastPathComponent().appendingPathComponent(".photocull-previews/\(date)"))
                try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: true)
                let outcome = try await sync(date: date, photos: photos, cfg: cfg,
                                             folder: folder, ledger: ledger.appendingPathComponent(date + ".json"),
                                             progress: progress)
                skipped += outcome.skipped
                if outcome.status.blocked != nil { blocked += 1 }
                statuses.append(outcome.status)
            } catch is ServerFinalized {
                // §7/§8: this date was finalized where its photos live. The
                // session is gone on purpose, so there is nothing to send and
                // nothing to report as a failure — the rest of the pass goes on.
                await progress("\(date) was finalized on the server · skipped")
            } catch {
                try Task.checkCancellation()
                if firstError == nil { firstError = "\(date): \(error.localizedDescription)" }
            }
        }
        if let firstError { throw Issue(firstError) }
        var notes: [String] = []
        if skipped > 0 { notes.append("\(skipped) rejected RAW\(skipped == 1 ? "" : "s") skipped") }
        if blocked > 0 { notes.append("\(blocked) session\(blocked == 1 ? "" : "s") blocked") }
        let summary = notes.isEmpty ? "Up to date" : "Up to date · " + notes.joined(separator: " · ")
        return SyncRunResult(summary: summary, sessions: statuses)
    }

    private struct Entry: Codable, Equatable {
        let stamp: SyncHash.FileStamp
        let sha256: String
        var confirmed: Bool
    }

    /// True when `folder` holds any non-dot entry (file or subfolder).
    private func hasVisibleEntries(in folder: URL) throws -> Bool {
        let entries = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil)
        return entries.contains { $0.lastPathComponent.utf8.first != UInt8(ascii: ".") }
    }

    /// Rejects sessions with multiple JPGs or multiple RAWs sharing one stem,
    /// so `FilePairs.scan` cannot silently omit one and report "Up to date".
    private func checkNoSameStemDuplicates(in folder: URL, cfg: PCConfig) throws {
        let entries = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey])
        var seenJPG: [String: String] = [:]
        var seenRAW: [String: String] = [:]
        for url in entries.sorted(by: {
            $0.lastPathComponent.utf8.lexicographicallyPrecedes($1.lastPathComponent.utf8)
        }) {
            let name = url.lastPathComponent
            if name.utf8.first == UInt8(ascii: ".") { continue }
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDir { continue }
            let ext = url.pathExtension.uppercased()
            let stem = url.deletingPathExtension().lastPathComponent.uppercased()
            if cfg.jpgExtSet.contains(ext) {
                if let prior = seenJPG[stem] {
                    throw Issue("Multiple JPGs share stem \(stem) (\(prior), \(name)).")
                }
                seenJPG[stem] = name
            } else if cfg.rawExtSet.contains(ext) {
                if let prior = seenRAW[stem] {
                    throw Issue("Multiple RAWs share stem \(stem) (\(prior), \(name)).")
                }
                seenRAW[stem] = name
            }
        }
    }

    private func sync(date: String, photos: [SyncLocalPhoto], cfg: PCConfig,
                      folder: URL, ledger: URL,
                      progress: @Sendable (String) async -> Void) async throws
        -> (skipped: Int, status: SyncSessionStatus) {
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
        let rawManifest = try SyncManifest(photos: photos.map { item in
            try SyncPhoto(stem: item.stem, jpg: item.jpg.map(describe), raw: item.raw.map(describe))
        })
        let manifest = try SyncStore.validated(rawManifest, cfg: cfg)
        let localByStem = Dictionary(uniqueKeysWithValues: photos.map { ($0.stem, $0) })
        let body = try JSONEncoder().encode(manifest)
        guard body.count <= SyncStore.maxManifestBytes else { throw Issue("Manifest is too large.") }
        let route = ["api", "sync", "sessions", date]
        let initial: SyncStatusResponse = try await decode(route + ["manifest"], body: body, type: "application/json")
        var checked = Date()
        guard initial.date == date else { throw Issue("The server returned a different session.") }
        let states = Dictionary(initial.files.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        for name in Array(entries.keys) { entries[name]?.confirmed = states[name]?.state == "complete" }
        // Persist source hashes up front, even if a subsequent transfer is interrupted.
        try saveLedger()
        defer { try? saveLedger() }

        // Two-way decision sync (§7): after the manifest PUT, so the server
        // session exists, and before any RAW is sent, so a reject the phone
        // made is already in the Mac sidecar when this same pass decides which
        // RAWs it still has to upload — and before its safe-to-wipe claim.
        try await reconcileDecisions(date: date, photos: photos, folder: folder)

        // §7 "Edited keepers": the Mac renders, the server stores, the server's
        // own Immich hand-off uploads after Finalize. Runs after the decision
        // sync so a reject the phone just made already excludes the photo.
        do {
            try await syncEdits(date: date, manifest: manifest,
                                serverEdits: initial.edits, cfg: cfg,
                                ledger: ledger, progress: progress)
        } catch is ServerFinalized {
            // Finalized on the server mid-pass: the same skip every other
            // upload for that date gets (§7).
            throw ServerFinalized()
        } catch {
            try Task.checkCancellation()
            // An edit is derived data: a failed render or upload is reported and
            // retried next pass, and never withholds the wipe claim.
            await progress("Edits · \(date): \(error.localizedDescription) · skipped")
        }

        let ready = Set(initial.previews)
        for photo in manifest.photos where !ready.contains(photo.stem) {
            try Task.checkCancellation()
            guard let item = localByStem[photo.stem] else { continue }
            if let jpg = item.jpg {
                await progress("Sending previews · \(date)")
                guard entries[jpg.lastPathComponent]?.stamp == (try? SyncHash.stamp(fileAt: jpg.path)) else {
                    throw Issue("\(jpg.lastPathComponent) changed before preview upload.")
                }
                let jpeg = try PreviewStore.previewData(cfg: cfg, date: date, stem: item.stem, source: jpg).data
                guard entries[jpg.lastPathComponent]?.stamp == (try? SyncHash.stamp(fileAt: jpg.path)) else {
                    throw Issue("\(jpg.lastPathComponent) changed during preview generation.")
                }
                _ = try await request(route + ["previews", item.stem], body: jpeg, type: "image/jpeg")
            } else if let raw = item.raw {
                // RAW-only photo: render its embedded JPEG through image-core;
                // when the RAW has none (CR3, ORF), skip the preview and still
                // upload the RAW original below.
                guard entries[raw.lastPathComponent]?.stamp == (try? SyncHash.stamp(fileAt: raw.path)) else {
                    throw Issue("\(raw.lastPathComponent) changed before preview upload.")
                }
                let jpeg: Data
                do {
                    jpeg = try PreviewStore.previewData(cfg: cfg, date: date, stem: item.stem, source: raw).data
                } catch PreviewError.decodeFailed, PreviewError.generationUnavailable {
                    continue
                }
                await progress("Sending previews · \(date)")
                guard entries[raw.lastPathComponent]?.stamp == (try? SyncHash.stamp(fileAt: raw.path)) else {
                    throw Issue("\(raw.lastPathComponent) changed during preview generation.")
                }
                _ = try await request(route + ["previews", item.stem], body: jpeg, type: "image/jpeg")
            }
        }

        var uploaded = false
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
                uploaded = true
            }
        }
        for photo in manifest.photos {
            guard let jpg = photo.jpg, let url = localByStem[photo.stem]?.jpg,
                  entries[jpg.name]?.confirmed != true else { continue }
            await progress("Sending JPGs · \(date)")
            try await send(jpg, from: url)
        }
        var skipped = 0
        let rawPending = manifest.photos.contains { photo in
            photo.raw.map { entries[$0.name]?.confirmed != true } == true
        }

        // Read-only on both sidecars. Refresh during a long RAW pass so new
        // rejections can still stop later RAWs before they are sent.
        var rejected = Set<String>(), refreshed: Date?
        if rawPending {
            for photo in manifest.photos {
                guard let raw = photo.raw, let url = localByStem[photo.stem]?.raw,
                      entries[raw.name]?.confirmed != true else { continue }
                if refreshed.map({ Date().timeIntervalSince($0) >= 10 }) ?? true {
                    let remote: SessionDetail = try await decode(["api", "sessions", date])
                    let local = try Session.load(folder: Library.inboxFolder(cfg: cfg, date: date), strict: true)
                    rejected = Set(remote.photos.filter { $0.decision == .reject }.map(\.stem))
                    rejected.formUnion(photos.lazy.filter { local.get($0.stem) == .reject }.map(\.stem))
                    refreshed = Date()
                }
                if rejected.contains(photo.stem) { skipped += 1; continue }
                await progress("Sending RAWs · \(date)")
                try await send(raw, from: url)
            }
        }

        // The Mac's own ledger proves nothing about the server's disk: record
        // what the server says now — a fresh GET after uploads, otherwise the
        // manifest response the pass already got.
        let status: SyncStatusResponse
        if uploaded {
            status = try await decode(route)
            checked = Date()
        } else {
            status = initial
        }
        guard status.date == date else { throw Issue("The server returned a different session.") }
        var reported: [String: SyncFileState.State] = [:]
        for file in status.files {
            reported[file.name] = SyncFileState.State(rawValue: file.state) ?? .missing
        }
        // Decisions and folder contents in force at the *end* of this pass,
        // read fresh on both sides. An un-reject while the pass ran — or a
        // phone's, or the server's — lifts the RAW exception, so the
        // upload-time decision set can never stand in for the wipe claim. A
        // photo that arrived mid-pass is already in the folder and not on the
        // server, so it blocks instead of being invisible to the claim.
        let remote: SessionDetail = try await decode(["api", "sessions", date])
        let sidecar = try Session.load(folder: folder, strict: true)
        let current = try SyncLedger.localPhotos(folder: folder, cfg: cfg)
        let unsyncable = try SyncUnsyncable.scan(folder: folder, photos: current)
        // Revalidate every current local file against the exact manifest entry
        // this pass hashed and verified, so a file replaced mid-pass under the
        // same name is never credited with the old file's `complete` status.
        var verifiedStates: [String: SyncFileState.State] = [:]
        for photo in current {
            for url in [photo.jpg, photo.raw].compactMap({ $0 }) {
                let name = url.lastPathComponent
                if reported[name] == .complete,
                   let expected = entries[name],
                   let nowStamp = try? SyncHash.stamp(fileAt: url.path),
                   nowStamp == expected.stamp {
                    verifiedStates[name] = .complete
                } else {
                    verifiedStates[name] = .missing
                }
            }
        }
        // Exempt a RAW only when BOTH the Mac sidecar and the server agree on
        // `reject`: if either side un-rejected it (or has not converged yet),
        // require the RAW before claiming "safe to wipe".
        let localRejects = Set(current.filter { sidecar.get($0.stem) == .reject }.map(\.stem))
        let remoteRejects = Set(remote.photos.filter { $0.decision == .reject }.map(\.stem))
        // The exemption also covers only the RAW this pass declared: a RAW that
        // arrived undeclared, or replaced the declared one under any name, must
        // not inherit a reject exemption verified for different bytes.
        let declaredRAW = Dictionary(manifest.photos.compactMap { photo in photo.raw.map { (photo.stem, $0.name) } },
                                     uniquingKeysWith: { first, _ in first })
        let currentRAW = Dictionary(current.compactMap { photo in photo.raw.map { (photo.stem, $0) } },
                                    uniquingKeysWith: { first, _ in first })
        let agreedRejects = localRejects.intersection(remoteRejects).filter { stem in
            guard let raw = currentRAW[stem] else { return true }
            guard declaredRAW[stem] == raw.lastPathComponent,
                  let expected = entries[raw.lastPathComponent],
                  let nowStamp = try? SyncHash.stamp(fileAt: raw.path) else { return false }
            return nowStamp == expected.stamp
        }
        return (skipped, SyncLedger.status(date: date, photos: current, rejects: agreedRejects,
                                           states: verifiedStates, checked: checked, unsyncable: unsyncable))
    }

    // MARK: - Rendered edited keepers (§7)

    /// What a cached render is still current for: the edit itself, the source
    /// JPG's size and modification time, and image-core's `renderVersion`. A
    /// version bump re-renders every pending edit once, so a stored render is
    /// never left behind the pipeline that now writes exports.
    private struct EditFingerprint: Codable, Equatable {
        var crop: [Double]?
        var tilt: Double
        var turns: Int
        var sourceSize: Int64
        var sourceMtimeNs: Int64
        var renderVersion: UInt32
    }

    /// Renders and uploads one date's edited keepers, and withdraws the ones
    /// that are no longer an edit (§7).
    ///
    /// A render is reused when `fingerprint` is unchanged and the server still
    /// lists the stem, so an idle pass neither re-renders nor re-sends. The
    /// fingerprints live beside this pass's hash ledger
    /// (`.photocull-sync/<digest>/<date>.edits.json`); the renders themselves
    /// use the Mac's Immich render cache, outside the inbox.
    ///
    /// `reject` is excluded (only keep/undecided reach the archive), a RAW-only
    /// stem has no decodable source and is skipped, and a stem the server holds
    /// but this date no longer wants is deleted there — an edit that returned to
    /// the identity, a rejected photo, or a photo that left the manifest. A
    /// single photo's failure is reported and skipped: edits are derived data
    /// and never decide whether the pass or the wipe claim succeeds.
    private func syncEdits(date: String, manifest: SyncManifest, serverEdits: [String],
                           cfg: PCConfig, ledger: URL,
                           progress: @Sendable (String) async -> Void) async throws {
        let cacheURL = ledger.deletingLastPathComponent()
            .appendingPathComponent(date + ".edits.json")
        let cached = (try? Data(contentsOf: cacheURL))
            .flatMap { try? JSONDecoder().decode([String: EditFingerprint].self, from: $0) } ?? [:]
        // The same scan the Mac's single-machine hand-off uses (§10): keep and
        // undecided photos only, RAW-only stems skipped, the render cache's own
        // naming. Only stems this session declared on the server are uploaded.
        let declared = Set(manifest.photos.map(\.stem))
        var wanted: [String: (job: ImmichEdits.Job, fingerprint: EditFingerprint)] = [:]
        // A source whose stamp cannot be read is "cannot tell", not "no longer
        // an edit": its stored render is neither replaced nor withdrawn this
        // pass, or a transiently unreadable JPG would delete a good render (L3).
        var cannotTell = Set<String>()
        for job in try ImmichEdits.plan(cfg: cfg, date: date) where declared.contains(job.stem) {
            // `<STEM>-edit.jpg` must fit the host's 255-byte file-name limit;
            // a longer stem can never have a stored edit, so rendering and
            // sending one would only fail (and re-render) on every pass (L2).
            guard job.stem.utf8.count <= SyncStore.maxEditStemBytes else { continue }
            guard let stamp = try? SyncHash.stamp(fileAt: job.source.path) else {
                cannotTell.insert(job.stem)
                continue
            }
            let fingerprint = EditFingerprint(crop: job.crop.map { [$0.x, $0.y, $0.w, $0.h] },
                                              tilt: job.tilt, turns: job.quarterTurns,
                                              sourceSize: stamp.size, sourceMtimeNs: stamp.mtimeNs,
                                              renderVersion: ImageCore.renderVersion)
            wanted[job.stem] = (job, fingerprint)
        }
        let route = ["api", "sync", "sessions", date, "edits"]
        for stem in serverEdits where wanted[stem] == nil && !cannotTell.contains(stem) {
            await progress("Withdrawing edits · \(date)")
            _ = try await request(route + [stem], body: nil, type: nil, method: "DELETE")
        }
        guard !wanted.isEmpty else {
            if !cached.isEmpty { try? Data("{}".utf8).write(to: cacheURL, options: .atomic) }
            // Derived data: a date with no edits left keeps no renders.
            try? ImmichEdits.remove(cfg: cfg, date: date)
            return
        }
        // Only temporary files of an interrupted render go: renders whose
        // fingerprint still matches are what make an idle pass cheap.
        try ImmichEdits.prepare(cfg: cfg, date: date, keepingExisting: true)
        var saved: [String: EditFingerprint] = [:]
        for stem in wanted.keys.sorted() {
            guard let item = wanted[stem] else { continue }
            if serverEdits.contains(stem), cached[stem] == item.fingerprint {
                saved[stem] = item.fingerprint
                continue
            }
            do {
                await progress("Rendering edits · \(date)")
                try ImmichEdits.render(item.job)
                let jpeg = try Data(contentsOf: item.job.destination)
                guard jpeg.count <= SyncStore.maxEditBytes else {
                    throw Issue("\(stem): the rendered edit is larger than \(SyncStore.maxEditBytes) bytes")
                }
                await progress("Sending edits · \(date)")
                // The render's rotation travels with it: the server cannot
                // render, so its Finalize can only replace an original JPG with
                // a render it can tell is not stale (docs/REMOTE-CULL.md §7/§8).
                _ = try await request(route + [stem], body: jpeg, type: "image/jpeg",
                                      extraHeaders: ["X-Photocull-Edit-Rotation":
                                                     String(item.fingerprint.turns)])
                saved[stem] = item.fingerprint
            } catch is CancellationError {
                throw CancellationError()
            } catch is ServerFinalized {
                throw ServerFinalized()
            } catch {
                try Task.checkCancellation()
                await progress("Edit for \(stem) · \(date): \(error.localizedDescription) · skipped")
            }
        }
        if let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: cacheURL, options: .atomic)
        }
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

    func decode<T: Decodable>(_ path: [String], body: Data? = nil, type: String? = nil,
                              offset: Int64? = nil, method: String? = nil) async throws -> T {
        try JSONDecoder().decode(T.self, from: await request(path, body: body, type: type,
                                                             offset: offset, method: method))
    }

    private func request(_ path: [String], body: Data?, type: String?, offset: Int64? = nil,
                         method: String? = nil,
                         extraHeaders: [String: String] = [:]) async throws -> Data {
        try Task.checkCancellation()
        let url = path.reduce(origin) { $0.appendingPathComponent($1) }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if let offset { components.queryItems = [URLQueryItem(name: "offset", value: String(offset))] }
        var req = URLRequest(url: components.url!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        for (name, value) in extraHeaders { req.setValue(value, forHTTPHeaderField: name) }
        let response: (Data, URLResponse)
        if let body {
            req.httpMethod = method ?? "PUT"
            req.setValue(type, forHTTPHeaderField: "Content-Type")
            response = try await session.upload(for: req, from: body)
        } else {
            if let method { req.httpMethod = method }
            response = try await session.data(for: req)
        }
        guard let http = response.1 as? HTTPURLResponse else { throw Issue("Invalid server response.") }
        guard (200..<300).contains(http.statusCode) else {
            let error = try? JSONDecoder().decode(ServerError.self, from: response.0)
            if error?.finalized == true { throw ServerFinalized() }
            throw Issue("HTTP \(http.statusCode)" + (error.map { ": \($0.error)" } ?? ""),
                        statusCode: http.statusCode)
        }
        return response.0
    }

    private struct ServerError: Decodable {
        let error: String
        /// Additive §3 field: a 409 about a date a server-side Finalize moved.
        let finalized: Bool?
    }

    /// `409` with `"finalized": true`: the date was finalized on the server, so
    /// every later upload for it is refused. Not a sync failure (§7).
    private struct ServerFinalized: Error {}
    /// Internal, not private: `DecisionSync.swift` reports its refusals with it.
    struct Issue: LocalizedError {
        let message: String
        let statusCode: Int?
        init(_ message: String, statusCode: Int? = nil) {
            self.message = message
            self.statusCode = statusCode
        }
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
