import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(ImageIO)
import CoreGraphics
#endif

// ImmichEdits.swift — the rendered "edited keeper" copies the Mac app's Immich
// hand-off uploads beside the archived originals (docs/REMOTE-CULL.md §10).
//
// A session's cropped, tilted or rotated keepers are rendered to JPEG *before*
// Finalize, while the inbox sidecar still exists, into a derived cache outside
// the inbox, archive and dump:
//
//     <parent of inbox>/.photocull-immich-renders/<date>/<STEM>-edit.jpg
//
// The dot-folder is the same shape as `.photocull-previews/` and
// `.photocull-incoming/`: it is never seen by Library, Ingest or Finalize, and
// it lives in the already mode-gated library root, so a DEV run can only ever
// write inside the dev library. Nothing here touches the originals.

public enum ImmichEdits {
    /// `<parent of inbox>/.photocull-immich-renders`.
    public static let folderName = ".photocull-immich-renders"
    /// Same quality Finalize's `.applyCrop` dump output uses.
    public static let quality = 0.9

    /// One keeper that needs a rendered copy.
    public struct Job: Sendable, Equatable {
        public var date: String
        /// UPPERCASED filename stem, the render cache's file stem.
        public var stem: String
        /// The inbox JPG the edit was made on.
        public var source: URL
        /// `<cache>/<date>/<STEM>-edit.jpg`.
        public var destination: URL
        public var crop: CropRect?
        public var tilt: Double
        public var quarterTurns: Int

        public init(date: String, stem: String, source: URL, destination: URL,
                    crop: CropRect?, tilt: Double, quarterTurns: Int) {
            self.date = date; self.stem = stem; self.source = source
            self.destination = destination; self.crop = crop
            self.tilt = tilt; self.quarterTurns = quarterTurns
        }
    }

    public enum EditError: Error, LocalizedError, Equatable {
        case unsafePath(String)
        case unsupportedPlatform

        public var errorDescription: String? {
            switch self {
            case .unsafePath(let detail): return "Immich edits: unsafe cache path — \(detail)"
            case .unsupportedPlatform: return "Immich edits: editing is unsupported on this platform"
            }
        }
    }

    // MARK: - Cache location

    /// `<parent of inbox>/.photocull-immich-renders` — never inside the inbox.
    public static func root(cfg: PCConfig) throws -> URL {
        let inbox = PCConfig.expandHome(cfg.paths.inbox)
        guard inbox.utf8.first == UInt8(ascii: "/") else {
            throw EditError.unsafePath("inbox path is not absolute: \(cfg.paths.inbox)")
        }
        return URL(fileURLWithPath: inbox)
            .deletingLastPathComponent()
            .appendingPathComponent(folderName)
    }

    /// `<root>/<date>`. `date` must be a plain path component.
    public static func directory(cfg: PCConfig, date: String) throws -> URL {
        try FinalizeDirectory.basename(date)
        return try root(cfg: cfg).appendingPathComponent(date)
    }

    // MARK: - What to render

    /// The keep/undecided photos in one session whose sidecar edit is not the
    /// identity. The Mac rule treats `undecided` as a keeper, so only `reject`
    /// is excluded; a RAW-only stem has no decodable source and is skipped.
    public static func plan(cfg: PCConfig, date: String) throws -> [Job] {
        let folder = Library.inboxFolder(cfg: cfg, date: date)
        let session = try Session.load(folder: folder)
        let (pairs, _) = try FilePairs.scan(folder: folder, jpgExts: cfg.jpgExtSet, rawExts: cfg.rawExtSet)
        let cache = try directory(cfg: cfg, date: date)
        var jobs: [Job] = []
        for pair in pairs {
            guard session.get(pair.stem) != .reject else { continue }
            let crop = session.crop(for: pair.stem)
            let tilt = session.tilt(for: pair.stem)
            let turns = session.quarterTurns(for: pair.stem)
            guard !(crop?.isFullFrame ?? true) || tilt != 0 || turns != 0 else { continue }
            jobs.append(Job(date: date, stem: pair.stem, source: pair.jpg,
                            destination: cache.appendingPathComponent(pair.stem + "-edit.jpg"),
                            crop: crop, tilt: tilt, quarterTurns: turns))
        }
        return jobs
    }

    // MARK: - Rendering

    /// Creates `<cache>/<date>` and drops renders from an earlier attempt, so a
    /// re-finalized session never uploads a stale stem. Runs before `render`.
    public static func prepare(cfg: PCConfig, date: String) throws {
        let cacheRoot = try ensureRoot(cfg: cfg)
        let folder = try cacheRoot.ensureChildDirectory(date)
        for name in entries(of: folder) where isRender(name) || isTemporary(name) {
            _ = try? folder.unlink(name)
        }
    }

    /// Render one job with the same `ImagePipeline.export` Finalize uses for
    /// `.applyCrop` dump output. The JPEG is staged under a temporary name in
    /// the date folder and renamed into place, so a crash or a failed encode
    /// never leaves a partial file that the upload pass could pick up.
    public static func render(_ job: Job) throws {
        let folder = job.destination.deletingLastPathComponent()
        let directory = try FinalizeDirectory(folder)
        let finalName = job.destination.lastPathComponent
        let temporaryName = ".tmp-" + UUID().uuidString + ".jpg"
        let temporary = folder.appendingPathComponent(temporaryName)
        defer { _ = try? FileManager.default.removeItem(at: temporary) }
        #if canImport(ImageIO)
        try ImagePipeline.export(src: job.source, crop: job.crop, to: temporary,
                                 quality: quality, tilt: job.tilt,
                                 quarterTurns: job.quarterTurns)
        #else
        throw EditError.unsupportedPlatform
        #endif
        try directory.verifyVisible()
        _ = try? directory.unlink(finalName)
        try directory.move(temporaryName, to: directory, name: finalName)
    }

    // MARK: - Cleanup

    /// Drops one date's renders after every asset of that session was confirmed.
    /// A missing folder is not an error, and a symlink is never followed.
    public static func remove(cfg: PCConfig, date: String) throws {
        try FinalizeDirectory.basename(date)
        let cacheRoot = try root(cfg: cfg)
        let folder = cacheRoot.appendingPathComponent(date)
        var st = stat()
        guard lstat(folder.path, &st) == 0 else {
            if errno == ENOENT { return }
            throw finalizePOSIX("inspect Immich edit cache \(folder.path)")
        }
        guard st.st_mode & S_IFMT == S_IFDIR else { return }
        try FileManager.default.removeItem(at: folder)
        rmdir(cacheRoot.path)
    }

    /// Drops the whole render cache (Immich disconnect). The cache is PhotoCull's
    /// own derived data; archive, dump, inbox and trash are never touched.
    public static func removeAll(cfg: PCConfig) throws {
        let cacheRoot = try root(cfg: cfg)
        var st = stat()
        guard lstat(cacheRoot.path, &st) == 0 else {
            if errno == ENOENT { return }
            throw finalizePOSIX("inspect Immich edit cache \(cacheRoot.path)")
        }
        guard st.st_mode & S_IFMT == S_IFDIR else { return }
        try FileManager.default.removeItem(at: cacheRoot)
    }

    // MARK: - Paths

    private static func ensureRoot(cfg: PCConfig) throws -> FinalizeDirectory {
        let url = try root(cfg: cfg)
        if mkdir(url.path, 0o755) != 0, errno != EEXIST {
            throw finalizePOSIX("create Immich edit cache \(url.path)")
        }
        return try FinalizeDirectory(url)
    }

    private static func isRender(_ name: String) -> Bool {
        name.lowercased().hasSuffix("-edit.jpg")
    }

    private static func isTemporary(_ name: String) -> Bool {
        name.hasPrefix(".tmp-")
    }

    /// Directory entries through the pinned descriptor (never a path re-open).
    private static func entries(of directory: FinalizeDirectory) -> [String] {
        guard let stream = fdopendir(dup(directory.fd)) else { return [] }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }
}
