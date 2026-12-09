import Foundation
import PhotoCullImage
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// PreviewStore.swift — the remote-culling preview cache (docs/REMOTE-CULL.md §4).
//
// Previews are JPEG, long edge <= 2048, EXIF orientation applied, no crop/tilt/
// rotation (the client applies `rotation`), sRGB. Rendering goes through
// image-core (PhotoCullImage) on every platform, so an unsigned Mac and a Linux
// server produce the same bytes for the same source. They live *outside* the inbox
// at `<root>/.photocull/previews/<date>/<STEM>.jpg`, beside `state.db`, because
// the inbox must stay photos + sidecar (Finalize's cleanup refuses anything
// else), and Library.loadSessions treats every inbox subfolder as a session.
// The path derives from the already mode-gated cfg, so dev builds cache inside
// the dev library. This type never reads config itself.
//
// Each preview has a tiny `<STEM>.jpg.src` sidecar with the source's size and
// modification time; a preview whose recorded source differs is regenerated.
// JPEGs are written to a dot-prefixed temp file in the same folder and renamed
// into place, so a concurrent reader never sees a partial file.

public struct Preview: Sendable, Equatable {
    public var url: URL
    /// Stable token derived from the source's size + mtime and the preview
    /// format version. Changes whenever the preview is regenerated. URL-safe
    /// (no quoting needed in `?v=<etag>`).
    public var etag: String
    public init(url: URL, etag: String) {
        self.url = url; self.etag = etag
    }
}

public enum PreviewError: Error, Equatable, CustomStringConvertible {
    /// `date`/`stem` (or the configured inbox path) is not usable as a plain path component.
    case invalidComponent(String)
    /// The source image is missing, unreadable, or not a regular file.
    case sourceUnreadable(String)
    /// image-core could not decode the source into a preview.
    case decodeFailed(String)
    /// No cached preview exists and this source cannot be rendered here (the
    /// RAW embeds no usable JPEG, or generation is not allowed for this call).
    case generationUnavailable(String)
    /// The preview cache directory or file is a symlink or otherwise unsafe.
    case unsafePath(String)

    public var description: String {
        switch self {
        case .invalidComponent(let detail): return "Preview: invalid path component — \(detail)"
        case .sourceUnreadable(let path): return "Preview: cannot read source \(path)"
        case .decodeFailed(let path): return "Preview: cannot decode \(path)"
        case .generationUnavailable(let stem):
            return "Preview: \(stem) has no cached preview and this source cannot be rendered here"
        case .unsafePath(let detail): return "Preview: unsafe cache path — \(detail)"
        }
    }
}

public enum PreviewStore {
    /// Bumped when the rendering (size, pixel pipeline, encoding) changes so old
    /// previews are regenerated instead of being served with a fresh ETag.
    /// v2 = image-core on every platform, RAW embedded previews included. Core
    /// output changes are covered by `versionTag`; bump this for changes made
    /// here (size, cache layout).
    public static let formatVersion = 2
    public static let maxPixel = 2048

    /// The version every preview ETag and source stamp spells: this cache format
    /// plus the core's own render version, so a rebuilt core with different output
    /// never matches an artefact it did not make, even if `formatVersion` was not
    /// bumped by hand. Cheaper than trusting a checklist.
    public static var versionTag: String { "\(formatVersion).\(ImageCore.renderVersion)" }

    /// `<root>/.photocull` — the library's derived state, beside the inbox.
    /// `.photocull/` already holds `state.db`, `staging/` and `immich-tmp/`.
    static let stateFolderName = ".photocull"
    /// `.photocull/previews` — this cache, under the state folder.
    static let cacheFolderName = "previews"

    // MARK: - Public API

    /// URL and ETag of the preview for `pair.jpg` in session `date`, generating
    /// (or regenerating) it when missing or stale. Errors are thrown for bad
    /// `date`/`stem`, symlinked cache paths, and unreadable sources.
    ///
    /// `declared` is the uploading Mac's description of a JPG that has not
    /// reached this host yet (docs/REMOTE-CULL.md §7): while `pair.jpg` is
    /// absent its size and mtime stand in for the source stamp, so a preview
    /// uploaded ahead of its original is served. Nothing is generated then.
    public static func preview(cfg: PCConfig, date: String, pair: FilePair,
                               declared: UploadFile? = nil) throws -> Preview {
        try preview(cfg: cfg, date: date, stem: pair.stem, source: pair.jpg,
                    declared: declared, allowGenerate: true)
    }

    /// URL and ETag of the preview for `stem` derived from `source` (JPG or RAW).
    /// When `allowGenerate` is false, only an already cached preview whose stamp
    /// matches is returned.
    public static func preview(cfg: PCConfig, date: String, stem: String, source: URL,
                               declared: UploadFile? = nil, allowGenerate: Bool = true) throws -> Preview {
        let result = try previewResult(cfg: cfg, date: date, stem: stem, source: source,
                                       declared: declared, allowGenerate: allowGenerate)
        return Preview(url: result.url, etag: result.etag)
    }

    /// Bytes and ETag of the preview for `stem`, read directly through a pinned
    /// no-follow directory descriptor (never reopening a path after checking it).
    public static func previewData(cfg: PCConfig, date: String, stem: String, source: URL,
                                   declared: UploadFile? = nil, allowGenerate: Bool = true) throws -> (data: Data, etag: String) {
        let result = try previewResult(cfg: cfg, date: date, stem: stem, source: source,
                                       declared: declared, allowGenerate: allowGenerate)
        return (result.data, result.etag)
    }

    private static func previewResult(cfg: PCConfig, date: String, stem: String, source: URL,
                                      declared: UploadFile?, allowGenerate: Bool) throws
        -> (url: URL, data: Data, etag: String) {
        try validate(date, name: "date")
        try validate(stem, name: "stem")
        let base = cacheBaseName(forStem: stem)
        let previewName = base + ".jpg"
        let folder = try directory(cfg: cfg, date: date)
        let previewURL = folder.appendingPathComponent(previewName)
        let (stamp, sourcePresent) = try effectiveStamp(source: source, declared: declared)

        // Serialize per preview path: concurrent callers for the same stem wait
        // instead of writing the same file twice, then see the fresh result
        // below. Distinct stems mostly generate in parallel (striped locks).
        let lock = lock(forPath: previewURL.path)
        lock.lock()
        defer { lock.unlock() }

        if let dir = try existingCacheDirectory(cfg: cfg, date: date),
           let cached = try cachedPreviewData(in: dir, baseName: base, expected: stamp) {
            return (dir.url.appendingPathComponent(previewName), cached.data, cached.etag)
        }

        guard allowGenerate, sourcePresent else { throw PreviewError.generationUnavailable(stem) }
        let dir = try ensureCacheDirectory(cfg: cfg, date: date)
        if try hasNoPreviewMarker(in: dir, baseName: base, expected: stamp) {
            throw PreviewError.generationUnavailable(stem)
        }
        let generated = try generate(source: source, baseName: base, in: dir)
        return (dir.url.appendingPathComponent(previewName), generated.data, generated.etag)
    }

    /// ETag the preview for `pair` carries right now, without generating it.
    /// Used to build the `?v=<etag>` preview URL in a session listing; matches
    /// what `preview(cfg:date:pair:declared:)` returns for the same source.
    public static func etag(for pair: FilePair, declared: UploadFile? = nil) throws -> String {
        try etag(forSource: pair.jpg, declared: declared)
    }

    /// ETag the preview for `source` (JPG or RAW) carries right now.
    public static func etag(forSource source: URL, declared: UploadFile? = nil) throws -> String {
        try effectiveStamp(source: source, declared: declared).stamp.etag
    }

    /// Preview availability and ETag (with `-pending` when unavailable, and a
    /// content hash suffix when cached so replacing preview bytes invalidates
    /// immutable browser caches). Throws `PreviewError.unsafePath` on symlinked
    /// cache paths.
    public static func previewStatus(cfg: PCConfig, date: String, stem: String, source: URL,
                                     declared: UploadFile? = nil, allowGenerate: Bool = true) throws
        -> (available: Bool, etag: String) {
        try validate(date, name: "date")
        try validate(stem, name: "stem")
        let base = cacheBaseName(forStem: stem)
        let folder = try directory(cfg: cfg, date: date)
        let (stamp, sourcePresent) = try effectiveStamp(source: source, declared: declared)

        let lock = lock(forPath: folder.appendingPathComponent(base + ".jpg").path)
        lock.lock()
        defer { lock.unlock() }

        let dir = try existingCacheDirectory(cfg: cfg, date: date)
        if let dir,
           let cachedETag = try cachedPreviewETag(in: dir, baseName: base, expected: stamp) {
            return (true, cachedETag)
        }
        // A source already found unrenderable (CR3, ORF, a broken JPG) is
        // marked `.jpg.none` by `generate()` against its source stamp so we
        // advertise `-pending` without touching the source again.
        if let dir,
           try hasNoPreviewMarker(in: dir, baseName: base, expected: stamp) {
            return (false, "\(stamp.etag)-pending")
        }
        // Optimistic `fstatat`-only check: never read whole JPGs/RAWs into RAM
        // on every 5 s listing poll. `generate()` probes and renders lazily on
        // the first `GET /preview`, and writes `.jpg.none` (404 → `-pending`)
        // if image-core cannot render the source.
        if allowGenerate, sourcePresent {
            return (true, stamp.etag)
        }
        return (false, "\(stamp.etag)-pending")
    }

    /// Whether a preview can be served right now for `stem` (either cached and
    /// current, or renderable from the source by image-core). Throws
    /// `PreviewError.unsafePath` if the preview cache path is a symlink.
    public static func isAvailable(cfg: PCConfig, date: String, stem: String, source: URL,
                                   declared: UploadFile? = nil, allowGenerate: Bool = true) throws -> Bool {
        try previewStatus(cfg: cfg, date: date, stem: stem, source: source,
                          declared: declared, allowGenerate: allowGenerate).available
    }

    /// The local source's stamp, or the declared one while the source is absent.
    private static func effectiveStamp(source: URL,
                                       declared: UploadFile?) throws -> (stamp: SourceStamp, sourcePresent: Bool) {
        if let declared {
            let name = source.lastPathComponent
            try validate(name, name: "source")
            if let parent = try openExistingDirectory(source.deletingLastPathComponent()) {
                var st = stat()
                if fstatat(parent.fd, name, &st, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT {
                    return (SourceStamp(declared), false)
                }
            } else {
                return (SourceStamp(declared), false)
            }
        }
        return (try sourceStamp(source), true)
    }

    // MARK: - Uploaded previews (docs/REMOTE-CULL.md §7)

    /// Whether the cached preview for `stem` matches the effective source
    /// (`source` on disk, or `declared` while `source` is absent). Throws
    /// `PreviewError.unsafePath` if the preview cache path is a symlink.
    public static func isCurrent(cfg: PCConfig, date: String, stem: String,
                                 source: URL, declared: UploadFile? = nil) throws -> Bool {
        try validate(date, name: "date")
        try validate(stem, name: "stem")
        let base = cacheBaseName(forStem: stem)
        let folder = try directory(cfg: cfg, date: date)
        let lock = lock(forPath: folder.appendingPathComponent(base + ".jpg").path)
        lock.lock()
        defer { lock.unlock() }
        guard let dir = try existingCacheDirectory(cfg: cfg, date: date) else { return false }
        let stamp: SourceStamp
        do {
            stamp = try effectiveStamp(source: source, declared: declared).stamp
        } catch {
            return false
        }
        return try cachedPreviewETag(in: dir, baseName: base, expected: stamp) != nil
    }

    /// Store a preview rendered elsewhere (the uploading Mac) for the source
    /// `file` describes, the same way a generated one is stored.
    public static func store(cfg: PCConfig, date: String, stem: String, jpeg: Data, source file: UploadFile) throws {
        try validate(date, name: "date")
        try validate(stem, name: "stem")
        let base = cacheBaseName(forStem: stem)
        let folder = try directory(cfg: cfg, date: date)
        let previewName = base + ".jpg"
        let stampName = base + ".jpg.src"
        let lock = lock(forPath: folder.appendingPathComponent(previewName).path)
        lock.lock()
        defer { lock.unlock() }
        let dir = try ensureCacheDirectory(cfg: cfg, date: date)
        try requireNotSymlink(in: dir, name: previewName)
        try requireNotSymlink(in: dir, name: stampName)
        let tag = contentTag(for: jpeg)
        // Drop the old stamp first: a crash between the two writes then leaves
        // a preview without a stamp (regenerated or re-uploaded), never a new
        // stamp on old bytes.
        _ = unlinkat(dir.fd, stampName, 0)
        _ = unlinkat(dir.fd, noPreviewName(base), 0)
        try writeAtomic(jpeg, name: previewName, in: dir)
        try writeAtomic(Data(SourceStamp(file).text(contentTag: tag).utf8), name: stampName, in: dir)
    }

    /// After an original arrives, point a preview recorded against its
    /// declared stamp at the file actually on disk, in case this filesystem
    /// stored the modification time at a coarser resolution.
    static func adoptSource(cfg: PCConfig, date: String, stem: String, declared file: UploadFile, source: URL) {
        guard (try? validate(date, name: "date")) != nil,
              (try? validate(stem, name: "stem")) != nil,
              let actual = try? sourceStamp(source) else { return }
        let base = cacheBaseName(forStem: stem)
        let previewName = base + ".jpg"
        let stampName = base + ".jpg.src"
        guard let folder = try? directory(cfg: cfg, date: date) else { return }
        let lock = lock(forPath: folder.appendingPathComponent(previewName).path)
        lock.lock()
        defer { lock.unlock() }
        guard let dir = try? existingCacheDirectory(cfg: cfg, date: date) else { return }
        let declaredStamp = SourceStamp(file)
        guard actual != declaredStamp,
              let stampData = try? readRegularFile(in: dir, name: stampName, maxBytes: 256),
              let recorded = String(data: stampData, encoding: .utf8) else { return }
        let parsed = parseStamp(recorded, expected: declaredStamp)
        guard parsed.matched else { return }
        var st = stat()
        guard fstatat(dir.fd, previewName, &st, AT_SYMLINK_NOFOLLOW) == 0,
              st.st_mode & S_IFMT == S_IFREG else { return }
        let updated = parsed.contentTag.map { actual.text(contentTag: $0) } ?? actual.text
        try? writeAtomic(Data(updated.utf8), name: stampName, in: dir)
    }

    /// Generate every missing/stale preview for `date` in the background: low
    /// QoS, bounded concurrency, skipping the work already up to date. Cancel
    /// the returned task to stop it between photos; errors are swallowed (a
    /// single unreadable source must not abort the warm-up).
    @discardableResult
    public static func warm(cfg: PCConfig, date: String, pairs: [FilePair],
                            concurrency: Int = 3) -> Task<Void, Never> {
        let width = min(max(concurrency, 1), 4)
        return Task.detached(priority: .utility) {
            await withTaskGroup(of: Void.self) { group in
                var next = 0
                while next < pairs.count, next < width {
                    let pair = pairs[next]
                    next += 1
                    group.addTask {
                        guard !Task.isCancelled else { return }
                        _ = try? preview(cfg: cfg, date: date, pair: pair)
                    }
                }
                while await group.next() != nil {
                    if Task.isCancelled { group.cancelAll() }
                    guard !Task.isCancelled, next < pairs.count else { continue }
                    let pair = pairs[next]
                    next += 1
                    group.addTask {
                        guard !Task.isCancelled else { return }
                        _ = try? preview(cfg: cfg, date: date, pair: pair)
                    }
                }
            }
        }
    }

    /// Drop one date's cached previews (session finalized or removed). No-op
    /// when nothing was cached. Nothing outside the preview cache is touched.
    /// Cancel any `warm` task for `date` first, or it can recreate previews.
    public static func remove(cfg: PCConfig, date: String) throws {
        try validate(date, name: "date")
        guard let root = try openExistingCacheRoot(cfg: cfg) else { return }
        let dir: FinalizeDirectory?
        do {
            dir = try root.openExistingChildDirectory(date)
        } catch {
            throw PreviewError.unsafePath("\(date) is not a real directory")
        }
        guard let dir else { return }
        let names: [String]
        do { names = try dir.entryNames() } catch {
            throw PreviewError.unsafePath("cannot enumerate preview cache \(date)")
        }
        for name in names { _ = unlinkat(dir.fd, name, 0) }
        if unlinkat(root.fd, date, AT_REMOVEDIR) != 0, errno != ENOENT {
            throw finalizePOSIX("remove preview cache \(date)")
        }
    }

    // MARK: - Paths and validation

    /// `<root>/.photocull/previews/<date>` — never inside the inbox.
    static func directory(cfg: PCConfig, date: String) throws -> URL {
        try validate(date, name: "date")
        return try cacheRoot(cfg: cfg).appendingPathComponent(date)
    }

    /// `<root>/.photocull`: the library root (the inbox's parent) is where every
    /// other derived folder lives, so an absolute inbox is all this needs.
    static func stateRoot(cfg: PCConfig) throws -> URL {
        let inbox = PCConfig.expandHome(cfg.paths.inbox)
        guard inbox.utf8.first == UInt8(ascii: "/") else {
            throw PreviewError.invalidComponent("inbox path is not absolute: \(cfg.paths.inbox)")
        }
        return URL(fileURLWithPath: inbox)
            .deletingLastPathComponent()
            .appendingPathComponent(stateFolderName)
    }

    /// `<root>/.photocull/previews`.
    static func cacheRoot(cfg: PCConfig) throws -> URL {
        try stateRoot(cfg: cfg).appendingPathComponent(cacheFolderName)
    }

    /// Cache filename base for `stem`: normalizes to NFC so canonically
    /// equivalent stems share one preview on Linux, and hashes stems > 200
    /// UTF-8 bytes into a dot-prefixed `.h-` namespace that no literal stem
    /// can ever occupy (even on case-insensitive APFS), staying under 255 bytes.
    static func cacheBaseName(forStem stem: String) -> String {
        let normalized = stem.precomposedStringWithCanonicalMapping
        if normalized.utf8.count <= 200, (try? validate(normalized, name: "stem")) != nil {
            return normalized
        }
        return ".h-" + SyncHash.hex(Data(normalized.utf8))
    }

    static func contentTag(for jpeg: Data) -> String {
        String(SyncHash.hex(jpeg).prefix(16))
    }

    /// Reject anything that is not a single ordinary path component, so a
    /// hostile `date` or `stem` can never climb out of the cache folder.
    /// Operates on UTF-8 bytes so a slash or dot followed by a combining mark
    /// cannot hide inside one grapheme cluster.
    static func validate(_ value: String, name: String) throws {
        let bytes = value.utf8
        guard !bytes.isEmpty,
              bytes.first != UInt8(ascii: "."),
              !bytes.contains(UInt8(ascii: "/")),
              !bytes.contains(UInt8(ascii: "\\")),
              !bytes.contains(0) else {
            throw PreviewError.invalidComponent("\(name) \"\(value)\" is not a plain path component")
        }
    }

    /// Opens an existing real, non-symlink directory, or returns nil on ENOENT.
    private static func openExistingDirectory(_ url: URL) throws -> FinalizeDirectory? {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            if errno == ENOENT { return nil }
            throw PreviewError.unsafePath("cannot stat \(url.lastPathComponent)")
        }
        guard st.st_mode & S_IFMT == S_IFDIR else {
            throw PreviewError.unsafePath("\(url.lastPathComponent) is not a real directory")
        }
        do { return try FinalizeDirectory(url) } catch {
            throw PreviewError.unsafePath("\(url.lastPathComponent) is not a real directory")
        }
    }

    /// Creates (if needed) and pins a real, non-symlink directory.
    private static func ensureDirectory(_ url: URL) throws -> FinalizeDirectory {
        if mkdir(url.path, 0o755) != 0, errno != EEXIST {
            throw PreviewError.unsafePath("cannot create \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        do { return try FinalizeDirectory(url) } catch {
            throw PreviewError.unsafePath("\(url.lastPathComponent) is not a real directory")
        }
    }

    /// Pins `.photocull/previews` relative to the pinned root FD if it exists,
    /// refusing a symlink at any level: `.photocull` is shared state
    /// (`state.db`, `staging/`, `immich-tmp/`), so a symlinked one is refused
    /// here exactly as `ImmichUploader` refuses it before wiping its work folder.
    private static func openExistingCacheRoot(cfg: PCConfig) throws -> FinalizeDirectory? {
        guard let state = try openExistingDirectory(try stateRoot(cfg: cfg)) else { return nil }
        do {
            return try state.openExistingChildDirectory(cacheFolderName)
        } catch {
            throw PreviewError.unsafePath("\(cacheFolderName) is not a real directory")
        }
    }

    /// Creates (if needed) and pins `.photocull/previews`, refusing a symlink at
    /// any level for the same reason.
    private static func ensureCacheRoot(cfg: PCConfig) throws -> FinalizeDirectory {
        let state = try ensureDirectory(try stateRoot(cfg: cfg))
        do {
            return try state.ensureChildDirectory(cacheFolderName)
        } catch {
            throw PreviewError.unsafePath("\(cacheFolderName) is not a real directory")
        }
    }

    /// Pins `.photocull/previews/<date>` if it exists, refusing any symlink at
    /// either level.
    private static func existingCacheDirectory(cfg: PCConfig, date: String) throws -> FinalizeDirectory? {
        guard let root = try openExistingCacheRoot(cfg: cfg) else { return nil }
        do {
            return try root.openExistingChildDirectory(date)
        } catch {
            throw PreviewError.unsafePath("\(date) is not a real directory")
        }
    }

    /// Creates (if needed) and pins `.photocull/previews/<date>`, refusing any
    /// symlink at either level.
    private static func ensureCacheDirectory(cfg: PCConfig, date: String) throws -> FinalizeDirectory {
        let root = try ensureCacheRoot(cfg: cfg)
        do {
            return try root.ensureChildDirectory(date)
        } catch {
            throw PreviewError.unsafePath("\(date) is not a real directory")
        }
    }

    private static func requireNotSymlink(in dir: FinalizeDirectory, name: String) throws {
        var st = stat()
        if fstatat(dir.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            guard st.st_mode & S_IFMT == S_IFREG else {
                throw PreviewError.unsafePath("\(name) is not a regular file")
            }
        } else if errno != ENOENT {
            throw PreviewError.unsafePath("cannot stat \(name)")
        }
    }

    /// Reads a regular non-symlink file directly through `dir.fd` via `openat`,
    /// returning nil on ENOENT.
    private static func readRegularFile(in dir: FinalizeDirectory, name: String, maxBytes: Int) throws -> Data? {
        let fd = openat(dir.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw PreviewError.unsafePath("\(name) is not readable as a regular file")
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            throw PreviewError.unsafePath("\(name) is not a regular file")
        }
        guard st.st_size <= maxBytes else {
            throw PreviewError.unsafePath("\(name) exceeds maximum preview size")
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR { continue }; throw PreviewError.unsafePath("cannot read \(name)") }
            if n == 0 { break }
            guard data.count + n <= maxBytes else {
                throw PreviewError.unsafePath("\(name) exceeds maximum preview size")
            }
            data.append(contentsOf: buffer.prefix(n))
        }
        return data
    }

    /// Parses `<baseName>.jpg.src` against `expected`, returning `(true, tag)`
    /// on match (`tag` is nil only for legacy 3-field sidecars).
    private static func parseStamp(_ recorded: String, expected: SourceStamp) -> (matched: Bool, contentTag: String?) {
        let trimmed = recorded.trimmingCharacters(in: CharacterSet.newlines)
        let parts = trimmed.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 || parts.count == 4 else { return (false, nil) }
        guard "\(parts[0]) \(parts[1]) \(parts[2])" == expected.prefix else { return (false, nil) }
        if parts.count == 4 {
            let tag = String(parts[3])
            guard !tag.isEmpty, tag.utf8.allSatisfy({
                (48...57).contains($0) || (97...102).contains($0)
            }) else { return (false, nil) }
            return (true, tag)
        }
        return (true, nil)
    }

    /// Reads the cached preview bytes and ETag directly through `dir.fd` when
    /// both `<base>.jpg` and `<base>.jpg.src` are real regular files and the
    /// recorded stamp matches `expected`. Uploaded previews carry a content tag
    /// suffix; locally generated previews use the source-derived ETag.
    private static func cachedPreviewData(in dir: FinalizeDirectory, baseName: String,
                                          expected: SourceStamp) throws -> (data: Data, etag: String)? {
        let previewName = baseName + ".jpg"
        let stampName = baseName + ".jpg.src"
        guard let stampData = try readRegularFile(in: dir, name: stampName, maxBytes: 256),
              let recorded = String(data: stampData, encoding: .utf8) else { return nil }
        let parsed = parseStamp(recorded, expected: expected)
        guard parsed.matched else { return nil }
        guard let jpeg = try readRegularFile(in: dir, name: previewName, maxBytes: WireValidation.maxPreviewBytes),
              jpeg.count >= 4, jpeg[0] == 0xFF, jpeg[1] == 0xD8 else {
            return nil
        }
        let etag = parsed.contentTag.map { "\(expected.etag)-\($0)" } ?? expected.etag
        return (jpeg, etag)
    }

    /// Checks whether a current cached preview exists inside `dir` and returns
    /// its ETag (with content tag for uploaded previews, source-only for local).
    private static func cachedPreviewETag(in dir: FinalizeDirectory, baseName: String,
                                          expected: SourceStamp) throws -> String? {
        let previewName = baseName + ".jpg"
        let stampName = baseName + ".jpg.src"
        var st = stat()
        if fstatat(dir.fd, previewName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw PreviewError.unsafePath("cannot stat \(previewName)")
        }
        guard st.st_mode & S_IFMT == S_IFREG else {
            throw PreviewError.unsafePath("\(previewName) is not a regular file")
        }
        guard let stampData = try readRegularFile(in: dir, name: stampName, maxBytes: 256),
              let recorded = String(data: stampData, encoding: .utf8) else { return nil }
        let parsed = parseStamp(recorded, expected: expected)
        guard parsed.matched else { return nil }
        return parsed.contentTag.map { "\(expected.etag)-\($0)" } ?? expected.etag
    }

    /// Writes `data` to a short dot-prefixed temp file inside `dir` and renames
    /// it into `name` relative to `dir.fd`.
    private static func writeAtomic(_ data: Data, name: String, in dir: FinalizeDirectory) throws {
        try requireNotSymlink(in: dir, name: name)
        let tempName = ".tmp.\(UUID().uuidString)"
        let fd = openat(dir.fd, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw PreviewError.unsafePath("cannot create temp file for \(name)")
        }
        var written = false
        defer {
            close(fd)
            if !written { _ = unlinkat(dir.fd, tempName, 0) }
        }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if n < 0 { if errno == EINTR { continue }; throw finalizePOSIX("write \(name)") }
                guard n > 0 else { throw PreviewError.unsafePath("short write for \(name)") }
                offset += n
            }
        }
        guard renameat(dir.fd, tempName, dir.fd, name) == 0 else {
            throw finalizePOSIX("rename \(name)")
        }
        written = true
    }

    // MARK: - Source stamp / ETag

    struct SourceStamp: Equatable {
        var size: UInt64
        var mtimeNs: UInt64

        /// First 3 fields of the sidecar: version, size, mtime.
        var prefix: String { "\(PreviewStore.versionTag) \(size) \(mtimeNs)" }

        /// Sidecar contents for a locally generated preview (3 fields).
        var text: String { "\(prefix)\n" }

        /// Sidecar contents for an uploaded preview with a content hash suffix.
        func text(contentTag: String) -> String { "\(prefix) \(contentTag)\n" }

        var etag: String {
            "v\(PreviewStore.versionTag)-\(String(size, radix: 16))-\(String(mtimeNs, radix: 16))"
        }

        init(size: UInt64, mtimeNs: UInt64) {
            self.size = size; self.mtimeNs = mtimeNs
        }

        init(_ file: UploadFile) {
            self.init(size: UInt64(max(file.size, 0)), mtimeNs: UInt64(max(file.mtimeNS, 0)))
        }
    }

    private static func sourceStamp(from st: stat) -> SourceStamp {
        let mtime = modificationTime(st)
        let seconds = UInt64(max(mtime.seconds, 0))
        let nanos = UInt64(max(mtime.nanos, 0))
        // Wrapping arithmetic: only stability matters, and a nonsense timestamp
        // must not trap.
        return SourceStamp(size: UInt64(max(st.st_size, 0)),
                           mtimeNs: seconds &* 1_000_000_000 &+ nanos)
    }

    /// Size + modification time of a real, non-symlink source file pinned
    /// through its parent directory descriptor.
    static func sourceStamp(_ url: URL) throws -> SourceStamp {
        let name = url.lastPathComponent
        try validate(name, name: "source")
        guard let parent = try openExistingDirectory(url.deletingLastPathComponent()) else {
            throw PreviewError.sourceUnreadable(name)
        }
        var st = stat()
        guard fstatat(parent.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
              st.st_mode & S_IFMT == S_IFREG else {
            throw PreviewError.sourceUnreadable(name)
        }
        return sourceStamp(from: st)
    }

    /// Opens and reads a regular non-symlink source file relative to its pinned
    /// parent directory descriptor, returning both the exact stamp and bytes
    /// read from that descriptor (so the renderer never reopens a path). The
    /// whole file is held in memory while it is probed/rendered: bounded by
    /// `WireValidation.maxFileBytes` (1 GiB), and in practice the size of one RAW
    /// (20–100 MB) for a RAW-only stem.
    private static func readSource(at url: URL) throws -> (stamp: SourceStamp, data: Data) {
        let name = url.lastPathComponent
        try validate(name, name: "source")
        guard let parent = try openExistingDirectory(url.deletingLastPathComponent()) else {
            throw PreviewError.sourceUnreadable(name)
        }
        let fd = openat(parent.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            throw PreviewError.sourceUnreadable(name)
        }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0,
              before.st_mode & S_IFMT == S_IFREG,
              Int64(before.st_size) <= WireValidation.maxFileBytes else {
            throw PreviewError.sourceUnreadable(name)
        }
        var data = Data()
        if before.st_size > 0 && before.st_size <= 64 * 1024 * 1024 {
            data.reserveCapacity(Int(before.st_size))
        }
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw PreviewError.sourceUnreadable(name)
            }
            if n == 0 { break }
            guard Int64(data.count + n) <= WireValidation.maxFileBytes else {
                throw PreviewError.sourceUnreadable(name)
            }
            data.append(contentsOf: buffer.prefix(n))
        }
        var after = stat()
        guard fstat(fd, &after) == 0,
              FinalizeIdentity(before) == FinalizeIdentity(after) else {
            throw PreviewError.sourceUnreadable(name)
        }
        return (sourceStamp(from: before), data)
    }

    /// Modification time in the spelling this platform's `stat` uses.
    static func modificationTime(_ st: stat) -> (seconds: Int64, nanos: Int64) {
        #if canImport(Darwin)
        return (Int64(st.st_mtimespec.tv_sec), Int64(st.st_mtimespec.tv_nsec))
        #else
        return (Int64(st.st_mtim.tv_sec), Int64(st.st_mtim.tv_nsec))
        #endif
    }

    // MARK: - Rendering

    /// Read the original through a pinned no-follow descriptor, let image-core
    /// render a 2048px orientation-corrected sRGB JPEG from it (a JPG directly,
    /// or the JPEG a RAW embeds), and write that + its source stamp atomically
    /// through `dir.fd`. Identical bytes on macOS and Linux.
    static func generate(source: URL, baseName: String, in dir: FinalizeDirectory) throws
        -> (data: Data, etag: String) {
        let loaded = try readSource(at: source)
        // A source image-core cannot render (a RAW with no usable embedded JPEG,
        // a truncated JPG) is "no preview here" (-pending / 404), never a 500:
        // the listing and the GET must agree. The marker records it against the
        // source stamp, so the source is not read again until it changes.
        let jpeg: Data
        do {
            ImagePipeline.renderSlots.wait()
            defer { ImagePipeline.renderSlots.signal() }
            jpeg = try ImageCore.preview(loaded.data, maxEdge: UInt32(maxPixel))
        } catch {
            try? writeAtomic(Data(loaded.stamp.text.utf8), name: noPreviewName(baseName), in: dir)
            throw PreviewError.generationUnavailable(source.deletingPathExtension().lastPathComponent)
        }
        _ = unlinkat(dir.fd, noPreviewName(baseName), 0)
        let previewName = baseName + ".jpg"
        let stampName = baseName + ".jpg.src"
        try writeAtomic(jpeg, name: previewName, in: dir)
        // Written after the JPEG: a crash here only costs one regeneration.
        // Local generation uses the 3-field source stamp so the ETag matches
        // the source-derived URL advertised before first generation.
        try writeAtomic(Data(loaded.stamp.text.utf8), name: stampName, in: dir)
        return (jpeg, loaded.stamp.etag)
    }

    /// `<base>.jpg.none`: the source stamp of a source image-core could not render.
    static func noPreviewName(_ baseName: String) -> String { baseName + ".jpg.none" }

    private static func hasNoPreviewMarker(in dir: FinalizeDirectory, baseName: String,
                                           expected: SourceStamp) throws -> Bool {
        guard let data = try readRegularFile(in: dir, name: noPreviewName(baseName), maxBytes: 256),
              let recorded = String(data: data, encoding: .utf8) else { return false }
        return parseStamp(recorded, expected: expected).matched
    }

    // MARK: - Per-path locks

    /// Fixed stripe of locks: same-path callers always share one, and the
    /// set never grows with the library.
    private static let stripes = (0..<16).map { _ in NSLock() }

    private static func lock(forPath path: String) -> NSLock {
        stripes[Int(UInt(bitPattern: path.hashValue) % UInt(stripes.count))]
    }
}
