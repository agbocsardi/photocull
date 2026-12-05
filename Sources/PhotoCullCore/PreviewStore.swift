import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(ImageIO)
import CoreGraphics
#endif

// PreviewStore.swift — the remote-culling preview cache (docs/REMOTE-CULL.md §4).
//
// Previews are JPEG, long edge <= 2048, EXIF orientation applied, no crop/tilt/
// rotation (the client applies `rotation`), sRGB. They live *outside* the inbox
// at `<parent of inbox>/.photocull-previews/<date>/<STEM>.jpg`:
//   * the inbox must stay photos + sidecar (Finalize's cleanup refuses anything
//     else), and Library.loadSessions treats every inbox subfolder as a session.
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
    /// The source JPG is missing, unreadable, or not a regular file.
    case sourceUnreadable(String)
    /// ImageIO could not decode the source.
    case decodeFailed(String)
    /// No cached preview exists and this platform cannot generate one.
    case generationUnavailable(String)
    /// The preview cache directory or file is a symlink or otherwise unsafe.
    case unsafePath(String)

    public var description: String {
        switch self {
        case .invalidComponent(let detail): return "Preview: invalid path component — \(detail)"
        case .sourceUnreadable(let path): return "Preview: cannot read source \(path)"
        case .decodeFailed(let path): return "Preview: cannot decode \(path)"
        case .generationUnavailable(let stem):
            return "Preview: \(stem) has no cached preview and this host cannot generate one"
        case .unsafePath(let detail): return "Preview: unsafe cache path — \(detail)"
        }
    }
}

public enum PreviewStore {
    /// Bumped when the rendering (size, quality, pipeline) changes so old
    /// previews are regenerated instead of being served with a fresh ETag.
    public static let formatVersion = 1
    public static let maxPixel = 2048
    public static let quality = 0.8

    /// `<parent of inbox>/.photocull-previews`.
    static let cacheFolderName = ".photocull-previews"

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
                               declared: SyncFile? = nil) throws -> Preview {
        try preview(cfg: cfg, date: date, stem: pair.stem, source: pair.jpg,
                    declared: declared, allowGenerate: true)
    }

    /// URL and ETag of the preview for `stem` derived from `source` (JPG or RAW).
    /// When `allowGenerate` is false (or on a host without ImageIO), only an
    /// already cached preview whose stamp matches is returned.
    public static func preview(cfg: PCConfig, date: String, stem: String, source: URL,
                               declared: SyncFile? = nil, allowGenerate: Bool = true) throws -> Preview {
        try validate(date, name: "date")
        try validate(stem, name: "stem")
        let folder = try directory(cfg: cfg, date: date)
        let previewURL = folder.appendingPathComponent(stem + ".jpg")
        let (stamp, sourcePresent) = try effectiveStamp(source: source, declared: declared)

        // Serialize per preview path: concurrent callers for the same stem wait
        // instead of writing the same file twice, then see the fresh result
        // below. Distinct stems mostly generate in parallel (striped locks).
        let lock = lock(forPath: previewURL.path)
        lock.lock()
        defer { lock.unlock() }

        if let dir = try existingCacheDirectory(cfg: cfg, date: date),
           let cached = try cachedPreview(in: dir, stem: stem, expectedStamp: stamp.text) {
            return Preview(url: cached, etag: stamp.etag)
        }

        #if canImport(ImageIO)
        guard allowGenerate, sourcePresent else { throw PreviewError.generationUnavailable(stem) }
        let dir = try ensureCacheDirectory(cfg: cfg, date: date)
        try generate(source: source, stem: stem, in: dir, stamp: stamp)
        return Preview(url: dir.url.appendingPathComponent(stem + ".jpg"), etag: stamp.etag)
        #else
        // Previews are rendered on the Mac and cached here; without ImageIO only
        // an already cached preview (returned above) can be served.
        _ = (sourcePresent, allowGenerate)
        throw PreviewError.generationUnavailable(stem)
        #endif
    }

    /// ETag the preview for `pair` carries right now, without generating it.
    /// Used to build the `?v=<etag>` preview URL in a session listing; matches
    /// what `preview(cfg:date:pair:declared:)` returns for the same source.
    public static func etag(for pair: FilePair, declared: SyncFile? = nil) throws -> String {
        try etag(forSource: pair.jpg, declared: declared)
    }

    /// ETag the preview for `source` (JPG or RAW) carries right now.
    public static func etag(forSource source: URL, declared: SyncFile? = nil) throws -> String {
        try effectiveStamp(source: source, declared: declared).stamp.etag
    }

    /// Whether a preview can be served right now for `stem` (either cached and
    /// current, or generatable locally on a host with ImageIO). Throws
    /// `PreviewError.unsafePath` if the preview cache path is a symlink.
    public static func isAvailable(cfg: PCConfig, date: String, stem: String, source: URL,
                                   declared: SyncFile? = nil, allowGenerate: Bool = true) throws -> Bool {
        try validate(date, name: "date")
        try validate(stem, name: "stem")
        let dir = try existingCacheDirectory(cfg: cfg, date: date)
        let (stamp, sourcePresent) = try effectiveStamp(source: source, declared: declared)
        if let dir, try cachedPreview(in: dir, stem: stem, expectedStamp: stamp.text) != nil {
            return true
        }
        #if canImport(ImageIO)
        return allowGenerate && sourcePresent
        #else
        _ = (sourcePresent, allowGenerate)
        return false
        #endif
    }

    /// The local source's stamp, or the declared one while the source is absent.
    private static func effectiveStamp(source: URL,
                                       declared: SyncFile?) throws -> (stamp: SourceStamp, sourcePresent: Bool) {
        if let declared {
            var st = stat()
            if lstat(source.path, &st) != 0, errno == ENOENT {
                return (SourceStamp(declared), false)
            }
        }
        return (try sourceStamp(source), true)
    }

    // MARK: - Uploaded previews (docs/REMOTE-CULL.md §7)

    /// Whether the cached preview for `stem` was made from the source `file`
    /// describes (same size, mtime and format version). Throws
    /// `PreviewError.unsafePath` if the preview cache path is a symlink.
    public static func isCurrent(cfg: PCConfig, date: String, stem: String, source file: SyncFile,
                                 verifiedURL: URL?) throws -> Bool {
        try validate(date, name: "date")
        try validate(stem, name: "stem")
        guard let dir = try existingCacheDirectory(cfg: cfg, date: date) else { return false }
        let expected: String
        if let verifiedURL {
            guard let stamp = try? sourceStamp(verifiedURL) else { return false }
            expected = stamp.text
        } else {
            expected = SourceStamp(file).text
        }
        return try cachedPreview(in: dir, stem: stem, expectedStamp: expected) != nil
    }

    /// Store a preview rendered elsewhere (the uploading Mac) for the source
    /// `file` describes, the same way a generated one is stored.
    public static func store(cfg: PCConfig, date: String, stem: String, jpeg: Data, source file: SyncFile) throws {
        try validate(date, name: "date")
        try validate(stem, name: "stem")
        let folder = try directory(cfg: cfg, date: date)
        let previewName = stem + ".jpg"
        let stampName = stem + ".jpg.src"
        let lock = lock(forPath: folder.appendingPathComponent(previewName).path)
        lock.lock()
        defer { lock.unlock() }
        let dir = try ensureCacheDirectory(cfg: cfg, date: date)
        try requireNotSymlink(in: dir, name: previewName)
        try requireNotSymlink(in: dir, name: stampName)
        // Drop the old stamp first: a crash between the two writes then leaves
        // a preview without a stamp (regenerated or re-uploaded), never a new
        // stamp on old bytes.
        _ = unlinkat(dir.fd, stampName, 0)
        try writeAtomic(jpeg, name: previewName, in: dir)
        try writeAtomic(Data(SourceStamp(file).text.utf8), name: stampName, in: dir)
    }

    /// After an original arrives, point a preview recorded against its
    /// declared stamp at the file actually on disk, in case this filesystem
    /// stored the modification time at a coarser resolution.
    static func adoptSource(cfg: PCConfig, date: String, stem: String, declared file: SyncFile, source: URL) {
        guard (try? validate(date, name: "date")) != nil,
              (try? validate(stem, name: "stem")) != nil,
              let dir = try? existingCacheDirectory(cfg: cfg, date: date),
              let actual = try? sourceStamp(source) else { return }
        let previewName = stem + ".jpg"
        let stampName = stem + ".jpg.src"
        let lock = lock(forPath: dir.url.appendingPathComponent(previewName).path)
        lock.lock()
        defer { lock.unlock() }
        guard (try? cachedPreview(in: dir, stem: stem, expectedStamp: SourceStamp(file).text)) != nil,
              actual.text != SourceStamp(file).text else { return }
        try? writeAtomic(Data(actual.text.utf8), name: stampName, in: dir)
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
        guard let dir = try existingCacheDirectory(cfg: cfg, date: date) else { return }
        try dir.verifyVisible()
        try FileManager.default.removeItem(at: dir.url)
    }

    // MARK: - Paths and validation

    /// `<parent of inbox>/.photocull-previews/<date>` — never inside the inbox.
    static func directory(cfg: PCConfig, date: String) throws -> URL {
        try validate(date, name: "date")
        let inbox = PCConfig.expandHome(cfg.paths.inbox)
        guard inbox.utf8.first == UInt8(ascii: "/") else {
            throw PreviewError.invalidComponent("inbox path is not absolute: \(cfg.paths.inbox)")
        }
        return URL(fileURLWithPath: inbox)
            .deletingLastPathComponent()
            .appendingPathComponent(cacheFolderName)
            .appendingPathComponent(date)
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

    /// Pins `.photocull-previews/<date>` if it exists, refusing any symlink
    /// at either level.
    private static func existingCacheDirectory(cfg: PCConfig, date: String) throws -> FinalizeDirectory? {
        let folder = try directory(cfg: cfg, date: date)
        guard let root = try openExistingDirectory(folder.deletingLastPathComponent()) else { return nil }
        return try openExistingDirectory(root.url.appendingPathComponent(date))
    }

    /// Creates (if needed) and pins `.photocull-previews/<date>`, refusing any
    /// symlink at either level.
    private static func ensureCacheDirectory(cfg: PCConfig, date: String) throws -> FinalizeDirectory {
        let folder = try directory(cfg: cfg, date: date)
        let root = try ensureDirectory(folder.deletingLastPathComponent())
        return try ensureDirectory(root.url.appendingPathComponent(date))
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

    /// Returns the cached preview URL when both `<stem>.jpg` and `<stem>.jpg.src`
    /// are real regular files inside `dir` and the recorded stamp matches.
    private static func cachedPreview(in dir: FinalizeDirectory, stem: String,
                                      expectedStamp: String) throws -> URL? {
        let previewName = stem + ".jpg"
        let stampName = stem + ".jpg.src"
        var st = stat()
        if fstatat(dir.fd, previewName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw PreviewError.unsafePath("cannot stat \(previewName)")
        }
        guard st.st_mode & S_IFMT == S_IFREG else {
            throw PreviewError.unsafePath("\(previewName) is not a regular file")
        }
        let fd = openat(dir.fd, stampName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw PreviewError.unsafePath("\(stampName) is not readable as a regular file")
        }
        defer { close(fd) }
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            throw PreviewError.unsafePath("\(stampName) is not a regular file")
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 256)
        while data.count <= 256 {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }
            data.append(contentsOf: buffer.prefix(n))
        }
        guard let recorded = String(data: data, encoding: .utf8), recorded == expectedStamp else { return nil }
        return dir.url.appendingPathComponent(previewName)
    }

    /// Writes `data` to a dot-prefixed temp file inside `dir` and renames it
    /// into `name` relative to `dir.fd`.
    private static func writeAtomic(_ data: Data, name: String, in dir: FinalizeDirectory) throws {
        try requireNotSymlink(in: dir, name: name)
        let tempName = ".\(name).\(UUID().uuidString).tmp"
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

        /// Sidecar contents: version, size, mtime.
        var text: String { "\(PreviewStore.formatVersion) \(size) \(mtimeNs)\n" }

        var etag: String {
            String(format: "v%d-%llx-%llx", PreviewStore.formatVersion, size, mtimeNs)
        }

        init(size: UInt64, mtimeNs: UInt64) {
            self.size = size; self.mtimeNs = mtimeNs
        }

        init(_ file: SyncFile) {
            self.init(size: UInt64(max(file.size, 0)), mtimeNs: UInt64(max(file.mtimeNs, 0)))
        }
    }

    /// Size + modification time of the source JPG (nanosecond resolution).
    static func sourceStamp(_ url: URL) throws -> SourceStamp {
        var st = stat()
        guard stat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            throw PreviewError.sourceUnreadable(url.path)
        }
        let mtime = modificationTime(st)
        let seconds = UInt64(max(mtime.seconds, 0))
        let nanos = UInt64(max(mtime.nanos, 0))
        // Wrapping arithmetic: only stability matters, and a nonsense timestamp
        // must not trap.
        return SourceStamp(size: UInt64(max(st.st_size, 0)),
                           mtimeNs: seconds &* 1_000_000_000 &+ nanos)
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

    #if canImport(ImageIO)

    /// Decode a 2048px orientation-corrected thumbnail, write it as sRGB JPEG to
    /// a temp file inside the pinned cache directory, rename it into place, then
    /// record the source stamp.
    static func generate(source: URL, stem: String, in dir: FinalizeDirectory, stamp: SourceStamp) throws {
        guard let image = ImagePipeline.load(url: source, maxPixel: maxPixel) else {
            throw PreviewError.decodeFailed(source.path)
        }
        let previewName = stem + ".jpg"
        let stampName = stem + ".jpg.src"
        try requireNotSymlink(in: dir, name: previewName)
        try requireNotSymlink(in: dir, name: stampName)
        let tempName = ".\(previewName).\(UUID().uuidString).tmp"
        let temp = dir.url.appendingPathComponent(tempName)
        do {
            try dir.verifyVisible()
            try ImagePipeline.writeJPEG(sRGB(image), to: temp, quality: quality)
            try dir.verifyVisible()
            guard renameat(dir.fd, tempName, dir.fd, previewName) == 0 else {
                throw finalizePOSIX("rename \(previewName)")
            }
        } catch {
            _ = unlinkat(dir.fd, tempName, 0)
            throw error
        }
        // Written after the JPEG: a crash here only costs one regeneration.
        try writeAtomic(Data(stamp.text.utf8), name: stampName, in: dir)
    }

    /// Re-render into sRGB when the source carries another profile (P3 camera
    /// JPEGs, greyscale, Display P3 screenshots).
    static func sRGB(_ image: CGImage) -> CGImage {
        if let space = image.colorSpace, space.name == CGColorSpace.sRGB { return image }
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: image.width, height: image.height,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage() ?? image
    }

    #endif

    // MARK: - Per-path locks

    /// Fixed stripe of locks: same-path callers always share one, and the
    /// set never grows with the library.
    private static let stripes = (0..<16).map { _ in NSLock() }

    private static func lock(forPath path: String) -> NSLock {
        stripes[Int(UInt(bitPattern: path.hashValue) % UInt(stripes.count))]
    }
}
