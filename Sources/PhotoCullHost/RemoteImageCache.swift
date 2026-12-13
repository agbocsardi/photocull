#if canImport(Darwin)
import Darwin
import Foundation
import PhotoCullCore
import PhotoCullImage
import PhotoCullServer

// RemoteImageCache.swift — the Home Server client's `cache/previews/` and
// `cache/originals/` (docs/ARCHITECTURE.md §4.2): files this client owns and
// indexes in `cache_index`, verified by (size, mtime) and by sha256 when the
// stamp moved, each kind under its own LRU byte budget.
extension RemoteLibraryClient {
    // MARK: - Caches

    /// The file a `cache_index.rel_path` names. The row's path is relative to
    /// `cache/` and was validated by the store (not absolute, no `..`), so the
    /// join is the containment check: every byte this client writes or unlinks
    /// is inside its own cache folder. Path prefixes are deliberately not
    /// compared: `/tmp` and `/private/tmp` are the same folder, and URL
    /// standardization picks one spelling for a directory URL and another for a
    /// file URL, which would refuse a perfectly contained path.
    func cacheFileURL(relPath: String) -> URL? {
        guard !relPath.isEmpty, !relPath.hasPrefix("/"),
              !relPath.split(separator: "/").contains("..") else { return nil }
        return store.cacheURL.appendingPathComponent(relPath)
    }

    /// `<kind.directoryName>/<session>/<STEM>.jpg`, relative to `cache/`.
    func cacheRelPath(kind: RemoteCacheKind, sessionID: String,
                              stem: String) throws -> String {
        try Self.requireComponent(sessionID)
        try Self.requireComponent(stem)
        return "\(kind.directoryName)/\(sessionID)/\(stem.uppercased()).jpg"
    }

    /// A cached file whose `(size, mtime)` still match its row. Touching it
    /// is what keeps a preview in use out of the LRU's way.
    func cachedAsset(kind: RemoteCacheKind, sessionID: String, stem: String,
                            touch: Bool = true) -> LibraryImageAsset? {
        guard let entry = try? store.cacheEntry(kind: kind, sessionID: sessionID, stem: stem),
              let url = cacheFileURL(relPath: entry.relPath),
              (try? store.requireRealDirectory(url.deletingLastPathComponent())) != nil,
              let stamp = try? SyncHash.stamp(fileAt: url.path),
              stamp.size == entry.size, stamp.mtimeNs == entry.mtimeNS else { return nil }
        if touch {
            commit { _ = try? store.touchCacheEntry(kind: kind, sessionID: sessionID, stem: stem) }
        }
        return LibraryImageAsset(url: url, etag: entry.etag.isEmpty ? nil : entry.etag)
    }

    /// Writes one cache file: a temp name in the same folder, then `rename`, so
    /// a reader never sees a half-written JPEG and a crash leaves at worst a
    /// dot-file the next write overwrites.
    func writeCacheFile(relPath: String, bytes: Data) throws -> URL {
        guard let destination = cacheFileURL(relPath: relPath) else {
            throw RemoteLibraryError.invalidComponent(relPath)
        }
        let folder = destination.deletingLastPathComponent()
        try store.requireRealDirectory(folder, create: true)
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
    func record(_ destination: URL, kind: RemoteCacheKind, sessionID: String,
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

    func removeCacheFile(relPath: String) {
        guard let url = cacheFileURL(relPath: relPath),
              (try? store.requireRealDirectory(url.deletingLastPathComponent())) != nil else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Forgets a session's previews and originals: rows first (in the store),
    /// then the bytes, so a failed unlink is a stray file rather than a cache
    /// hit for a session the host no longer has.
    func purgeSessionCaches(sessionID: String) {
        let cancelWarm: Task<Void, Never>? = withStateLock {
            snapshots[sessionID] = nil
            guard warmingSessionID == sessionID else { return nil }
            let task = previewWarmTask
            warmingSessionID = nil
            previewWarmTask = nil
            return task
        }
        cancelWarm?.cancel()
        if let paths = try? store.removeSessionCache(sessionID: sessionID) {
            for path in paths { removeCacheFile(relPath: path) }
        }
    }

    /// `evict: false` leaves the LRU pass to the caller (a session load evicts
    /// once, keeping every asset it hands out).
    func displayAsset(sessionID: String, stem: String,
                      evict: Bool = true) async throws -> LibraryImageAsset {
        let wanted = stem.uppercased()
        if let asset = cachedAsset(kind: .preview, sessionID: sessionID, stem: wanted)
            ?? revalidatedAsset(kind: .preview, sessionID: sessionID, stem: wanted) {
            return asset
        }
        let path = "/api/sessions/\(try Self.component(sessionID))/photos/"
            + "\(try Self.component(wanted))/preview"
        let reply: HTTPReply
        do {
            reply = try await send("GET", path: path)
        } catch {
            throw RemoteLibraryError.serverError(
                status: 0, message: "The Home Server is unreachable: \(error.localizedDescription)")
        }
        guard reply.status == 200 else {
            throw LibraryClientError.imageUnavailable(sessionID: sessionID, stem: stem,
                                                      variant: .display)
        }
        let relPath = try cacheRelPath(kind: .preview, sessionID: sessionID, stem: wanted)
        guard let asset = try commit({ () throws -> LibraryImageAsset in
            let destination = try writeCacheFile(relPath: relPath, bytes: reply.body)
            let asset = try record(destination, kind: .preview, sessionID: sessionID, stem: wanted,
                                   relPath: relPath, bytes: reply.body, etag: reply.eTag ?? "")
            if evict { evictPreviews(keeping: [relPath]) }
            return asset
        }) else { throw RemoteLibraryError.stopped }
        return asset
    }

    func originalAsset(sessionID: String, stem: String) async throws -> LibraryImageAsset {
        let wanted = stem.uppercased()
        if let asset = cachedAsset(kind: .original, sessionID: sessionID, stem: wanted)
            ?? revalidatedAsset(kind: .original, sessionID: sessionID, stem: wanted) {
            return asset
        }
        let path = "/api/sessions/\(try Self.component(sessionID))/photos/"
            + "\(try Self.component(wanted))/original"
        let reply: HTTPReply
        do {
            reply = try await send("GET", path: path)
        } catch {
            throw LibraryClientError.imageUnavailable(sessionID: sessionID, stem: stem,
                                                      variant: .original)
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
        guard let asset = try commit({ () throws -> LibraryImageAsset in
            let destination = try writeCacheFile(relPath: relPath, bytes: bytes)
            let asset = try record(destination, kind: .original, sessionID: sessionID,
                                   stem: wanted, relPath: relPath, bytes: bytes, etag: etag)
            evictOriginals(keeping: [relPath])
            return asset
        }) else { throw RemoteLibraryError.stopped }
        return asset
    }

    /// A cache row whose file's `(size, mtime)` no longer match: the bytes are
    /// hashed against the row's `sha256`. Same bytes (a copy, a touched mtime)
    /// re-stamp the row and stay a hit with no request. Anything else — the
    /// file deleted, or its bytes changed — drops the row and the file, so the
    /// caller fetches a clean copy without `If-None-Match`: a `304` would vouch
    /// for bytes this Mac no longer has.
    func revalidatedAsset(kind: RemoteCacheKind, sessionID: String,
                                  stem: String) -> LibraryImageAsset? {
        guard let entry = try? store.cacheEntry(kind: kind, sessionID: sessionID, stem: stem) else {
            return nil
        }
        if let url = cacheFileURL(relPath: entry.relPath), !entry.sha256.isEmpty,
           (try? store.requireRealDirectory(url.deletingLastPathComponent())) != nil,
           (try? SyncHash.hex(fileAt: url.path)) == entry.sha256,
           let stamp = try? SyncHash.stamp(fileAt: url.path) {
            commit {
                try? store.recordCacheEntry(kind: kind, sessionID: sessionID, stem: stem,
                                            relPath: entry.relPath, size: stamp.size,
                                            mtimeNS: stamp.mtimeNs, sha256: entry.sha256,
                                            etag: entry.etag)
            }
            return LibraryImageAsset(url: url, etag: entry.etag.isEmpty ? nil : entry.etag)
        }
        commit {
            if let path = try? store.removeCacheEntry(kind: kind, sessionID: sessionID,
                                                      stem: stem) {
                removeCacheFile(relPath: path)
            }
        }
        return nil
    }

    func evictOriginals(keeping: Set<String> = []) {
        guard let evicted = try? store.evictLRU(kind: .original, maxBytes: originalsCapBytes,
                                                keeping: keeping) else {
            return
        }
        for path in evicted { removeCacheFile(relPath: path) }
    }

    /// `cache/previews/` has its own, generous budget (§4.2): every open
    /// session's previews fit, and only shoots nobody looked at age out.
    func evictPreviews(keeping: Set<String> = []) {
        guard let evicted = try? store.evictLRU(kind: .preview, maxBytes: previewsCapBytes,
                                                keeping: keeping) else {
            return
        }
        for path in evicted { removeCacheFile(relPath: path) }
    }

    /// The display assets of a session: cached previews directly, missing ones
    /// downloaded with a small bounded fan-out. For large uncached sessions,
    /// downloads an initial batch so the first photos open immediately and warms
    /// the rest in the background, publishing `.sessionChanged` as batches land.
    func previewAssets(sessionID: String, stems: [String],
                               cachedOnly: Bool) async -> [String: LibraryImageAsset] {
        var assets: [String: LibraryImageAsset] = [:]
        var uncached: [String] = []
        for stem in stems {
            if let asset = cachedAsset(kind: .preview, sessionID: sessionID, stem: stem) {
                assets[stem] = asset
            } else {
                uncached.append(stem)
            }
        }
        guard !cachedOnly, !uncached.isEmpty, !Task.isCancelled else { return assets }

        // If another session is warming in the background, stop it so this
        // session gets full bandwidth. If this session is already warming,
        // return cached assets right away so refetches and writes never block.
        let (alreadyWarming, obsoleteWarm): (Bool, Task<Void, Never>?) = withStateLock {
            if warmingSessionID == sessionID && previewWarmTask != nil { return (true, nil) }
            let old = previewWarmTask
            previewWarmTask = nil
            warmingSessionID = nil
            return (false, old)
        }
        obsoleteWarm?.cancel()
        if alreadyWarming { return assets }

        let initialCount = min(Self.initialPreviewBatch, uncached.count)
        let immediate = Array(uncached.prefix(initialCount))
        let deferred = Array(uncached.dropFirst(initialCount))

        let downloaded = await fetchPreviewBatch(sessionID: sessionID, stems: immediate)
        for (stem, asset) in downloaded { assets[stem] = asset }
        guard !Task.isCancelled else { return assets }

        let keeping = Set(assets.keys.compactMap {
            try? cacheRelPath(kind: .preview, sessionID: sessionID, stem: $0)
        })
        commit { evictPreviews(keeping: keeping) }

        if !deferred.isEmpty && !downloaded.isEmpty {
            startPreviewWarmup(sessionID: sessionID, remaining: deferred, allStems: stems)
        }
        return assets
    }

    private func fetchPreviewBatch(sessionID: String,
                                   stems: [String]) async -> [String: LibraryImageAsset] {
        guard !stems.isEmpty, !Task.isCancelled else { return [:] }
        var fetched: [String: LibraryImageAsset] = [:]
        await withTaskGroup(of: (String, LibraryImageAsset?).self) { group in
            var index = 0
            for _ in 0..<min(Self.previewWindow, stems.count) {
                if Task.isCancelled { break }
                let stem = stems[index]
                index += 1
                group.addTask {
                    (stem, try? await self.displayAsset(sessionID: sessionID, stem: stem,
                                                        evict: false))
                }
            }
            while let finished = await group.next() {
                if let asset = finished.1 { fetched[finished.0] = asset }
                guard !Task.isCancelled, index < stems.count else { continue }
                let stem = stems[index]
                index += 1
                group.addTask {
                    (stem, try? await self.displayAsset(sessionID: sessionID, stem: stem,
                                                        evict: false))
                }
            }
        }
        return fetched
    }

    private func startPreviewWarmup(sessionID: String, remaining: [String], allStems: [String]) {
        let previous: Task<Void, Never>? = withStateLock {
            guard !stopped else { return nil }
            let old = previewWarmTask
            warmingSessionID = sessionID
            previewWarmTask = Task.detached(priority: .utility) { [weak self] in
                await self?.runPreviewWarmup(sessionID: sessionID, remaining: remaining,
                                             allStems: allStems)
            }
            return old
        }
        previous?.cancel()
    }

    private func runPreviewWarmup(sessionID: String, remaining: [String], allStems: [String]) async {
        defer {
            withStateLock {
                if warmingSessionID == sessionID {
                    warmingSessionID = nil
                    previewWarmTask = nil
                }
            }
        }
        var offset = 0
        let chunkSize = Self.initialPreviewBatch
        while offset < remaining.count, !Task.isCancelled, !isStopped {
            let end = min(offset + chunkSize, remaining.count)
            let slice = Array(remaining[offset..<end])
            offset = end
            let landed = await fetchPreviewBatch(sessionID: sessionID, stems: slice)
            guard !Task.isCancelled, !isStopped else { return }
            if !landed.isEmpty {
                let keeping = Set(allStems.compactMap {
                    try? cacheRelPath(kind: .preview, sessionID: sessionID, stem: $0)
                })
                commit { evictPreviews(keeping: keeping) }
                publish(.sessionChanged(id: sessionID, rev: Self.assetsMovedRev))
            }
        }
    }
}
#endif
