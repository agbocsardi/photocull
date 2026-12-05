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

    public var description: String {
        switch self {
        case .invalidComponent(let detail): return "Preview: invalid path component — \(detail)"
        case .sourceUnreadable(let path): return "Preview: cannot read source \(path)"
        case .decodeFailed(let path): return "Preview: cannot decode \(path)"
        case .generationUnavailable(let stem):
            return "Preview: \(stem) has no cached preview and this host cannot generate one"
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
    /// `date`/`stem` and unreadable sources; the cache folder is created here.
    ///
    /// `declared` is the uploading Mac's description of a JPG that has not
    /// reached this host yet (docs/REMOTE-CULL.md §7): while `pair.jpg` is
    /// absent its size and mtime stand in for the source stamp, so a preview
    /// uploaded ahead of its original is served. Nothing is generated then.
    public static func preview(cfg: PCConfig, date: String, pair: FilePair,
                               declared: SyncFile? = nil) throws -> Preview {
        try validate(date, name: "date")
        try validate(pair.stem, name: "stem")
        let folder = try directory(cfg: cfg, date: date)
        let previewURL = folder.appendingPathComponent(pair.stem + ".jpg")
        let stampURL = folder.appendingPathComponent(pair.stem + ".jpg.src")
        let (stamp, sourcePresent) = try effectiveStamp(pair, declared: declared)

        // Serialize per preview path: concurrent callers for the same stem wait
        // instead of writing the same file twice, then see the fresh result
        // below. Distinct stems mostly generate in parallel (striped locks).
        let lock = lock(forPath: previewURL.path)
        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        if fm.fileExists(atPath: previewURL.path),
           let recorded = try? String(contentsOf: stampURL, encoding: .utf8),
           recorded == stamp.text {
            return Preview(url: previewURL, etag: stamp.etag)
        }

        #if canImport(ImageIO)
        guard sourcePresent else { throw PreviewError.generationUnavailable(pair.stem) }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try generate(source: pair.jpg, to: previewURL, stamp: stamp, stampURL: stampURL)
        return Preview(url: previewURL, etag: stamp.etag)
        #else
        // Previews are rendered on the Mac and cached here; without ImageIO only
        // an already cached preview (returned above) can be served.
        _ = sourcePresent
        throw PreviewError.generationUnavailable(pair.stem)
        #endif
    }

    /// ETag the preview for `pair` carries right now, without generating it.
    /// Used to build the `?v=<etag>` preview URL in a session listing; matches
    /// what `preview(cfg:date:pair:declared:)` returns for the same source.
    public static func etag(for pair: FilePair, declared: SyncFile? = nil) throws -> String {
        try effectiveStamp(pair, declared: declared).stamp.etag
    }

    /// The local JPG's stamp, or the declared one while the JPG is absent.
    private static func effectiveStamp(_ pair: FilePair,
                                       declared: SyncFile?) throws -> (stamp: SourceStamp, sourcePresent: Bool) {
        if let declared {
            var st = stat()
            if lstat(pair.jpg.path, &st) != 0, errno == ENOENT {
                return (SourceStamp(declared), false)
            }
        }
        return (try sourceStamp(pair.jpg), true)
    }

    // MARK: - Uploaded previews (docs/REMOTE-CULL.md §7)

    /// Whether the cached preview for `stem` was made from the source `file`
    /// describes (same size, mtime and format version).
    public static func isCurrent(cfg: PCConfig, date: String, stem: String, source file: SyncFile,
                                 verifiedURL: URL?) -> Bool {
        guard (try? validate(date, name: "date")) != nil, (try? validate(stem, name: "stem")) != nil,
              let folder = try? directory(cfg: cfg, date: date) else { return false }
        let previewURL = folder.appendingPathComponent(stem + ".jpg")
        let stampURL = folder.appendingPathComponent(stem + ".jpg.src")
        guard FileManager.default.fileExists(atPath: previewURL.path),
              let stamp = try? String(contentsOf: stampURL, encoding: .utf8) else { return false }
        if let verifiedURL { return stamp == (try? sourceStamp(verifiedURL))?.text }
        return stamp == SourceStamp(file).text
    }

    /// Store a preview rendered elsewhere (the uploading Mac) for the source
    /// `file` describes, the same way a generated one is stored.
    public static func store(cfg: PCConfig, date: String, stem: String, jpeg: Data, source file: SyncFile) throws {
        try validate(date, name: "date")
        try validate(stem, name: "stem")
        let folder = try directory(cfg: cfg, date: date)
        let previewURL = folder.appendingPathComponent(stem + ".jpg")
        let stampURL = folder.appendingPathComponent(stem + ".jpg.src")
        let lock = lock(forPath: previewURL.path)
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        // Drop the old stamp first: a crash between the two writes then leaves
        // a preview without a stamp (regenerated or re-uploaded), never a new
        // stamp on old bytes.
        try? fm.removeItem(at: stampURL)
        try jpeg.write(to: previewURL, options: .atomic)
        try Data(SourceStamp(file).text.utf8).write(to: stampURL, options: .atomic)
    }

    /// After an original arrives, point a preview recorded against its
    /// declared stamp at the file actually on disk, in case this filesystem
    /// stored the modification time at a coarser resolution.
    static func adoptSource(cfg: PCConfig, date: String, stem: String, declared file: SyncFile, source: URL) {
        guard let folder = try? directory(cfg: cfg, date: date),
              let actual = try? sourceStamp(source) else { return }
        let stampURL = folder.appendingPathComponent(stem + ".jpg.src")
        let lock = lock(forPath: folder.appendingPathComponent(stem + ".jpg").path)
        lock.lock()
        defer { lock.unlock() }
        guard (try? String(contentsOf: stampURL, encoding: .utf8)) == SourceStamp(file).text,
              actual.text != SourceStamp(file).text else { return }
        try? Data(actual.text.utf8).write(to: stampURL, options: .atomic)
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
        let folder = try directory(cfg: cfg, date: date)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: - Paths and validation

    /// `<parent of inbox>/.photocull-previews/<date>` — never inside the inbox.
    static func directory(cfg: PCConfig, date: String) throws -> URL {
        let inbox = PCConfig.expandHome(cfg.paths.inbox)
        guard inbox.hasPrefix("/") else {
            throw PreviewError.invalidComponent("inbox path is not absolute: \(cfg.paths.inbox)")
        }
        return URL(fileURLWithPath: inbox)
            .deletingLastPathComponent()
            .appendingPathComponent(cacheFolderName)
            .appendingPathComponent(date)
    }

    /// Reject anything that is not a single ordinary path component, so a
    /// hostile `date` or `stem` can never climb out of the cache folder.
    static func validate(_ value: String, name: String) throws {
        guard !value.isEmpty, value != ".", value != "..", !value.hasPrefix("."),
              !value.contains("/"), !value.contains("\\"), !value.utf8.contains(0) else {
            throw PreviewError.invalidComponent("\(name) \"\(value)\" is not a plain path component")
        }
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
    /// a temp file, rename it into place, then record the source stamp.
    static func generate(source: URL, to dst: URL, stamp: SourceStamp, stampURL: URL) throws {
        guard let image = ImagePipeline.load(url: source, maxPixel: maxPixel) else {
            throw PreviewError.decodeFailed(source.path)
        }
        let temp = dst.deletingLastPathComponent()
            .appendingPathComponent(".\(dst.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try ImagePipeline.writeJPEG(sRGB(image), to: temp, quality: quality)
            if FileManager.default.fileExists(atPath: dst.path) {
                _ = try FileManager.default.replaceItemAt(dst, withItemAt: temp)
            } else {
                try FileManager.default.moveItem(at: temp, to: dst)
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        // Written after the JPEG: a crash here only costs one regeneration.
        try Data(stamp.text.utf8).write(to: stampURL, options: .atomic)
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
