import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
// ImmichEdits.swift — the rendered "edited keeper" JPEGs uploaded to Immich
// in place of the archived originals (docs/REMOTE-CULL.md §8, §9, §10).
//
// A session's cropped, tilted or rotated keepers are rendered to JPEG *before*
// Finalize moves the originals, while the inbox sidecar still exists. The render
// is what reaches Immich as that photo's JPG, under the archived JPG's own name,
// so Immich gets one JPG per photo rather than a second edited one. A keeper
// with a RAW is archived as this same render (`CORE-SPEC.md` §7): the archive
// holds the edit, and the RAW its original pixels.
//
// Two callers, no long-lived cache:
//   * Finalize renders a RAW-backed keeper straight into the archive through
//     `ImagePipeline.export`, and asks `isEdited` which keepers need it.
//   * `ImmichUploader` renders a JPG-only edited keeper on demand
//     (`immich_queue.edit_json`, docs/ARCHITECTURE.md §5) into its own
//     disposable `immich-tmp/`, then uploads the bytes as that photo's JPG.
//
// The retired request/date-staging cache (`.photocull-immich-renders/`) is gone
// with the legacy Mac upload pass. Only its cleanup survives, so an older
// install's leftover renders can still be dropped when Immich is disconnected.

public enum ImmichEdits {
    /// `<parent of inbox>/.photocull-immich-renders` — the retired render cache.
    /// Nothing writes it any more (`render` writes into the caller's folder);
    /// the name survives so `removeAll` can still drop an older install's
    /// leftovers, and it is never inside the inbox, archive or dump.
    public static let folderName = ".photocull-immich-renders"

    /// One keeper that needs a rendered copy.
    public struct Job: Sendable, Equatable {
        public var date: String
        /// UPPERCASED filename stem of the inbox file, the render's first name.
        public var stem: String
        /// The inbox JPG the edit was made on.
        public var source: URL
        /// where the render goes, e.g. `<immich-tmp>/<STEM>-edit.jpg`.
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

        public var errorDescription: String? {
            switch self {
            case .unsafePath(let detail): return "Immich edits: unsafe cache path — \(detail)"
            }
        }
    }

    // MARK: - Cache location

    /// `<parent of inbox>/.photocull-immich-renders` — never inside the inbox.
    /// Used only by `removeAll`.
    public static func root(cfg: PCConfig) throws -> URL {
        let inbox = PCConfig.expandHome(cfg.paths.inbox)
        guard inbox.utf8.first == UInt8(ascii: "/") else {
            throw EditError.unsafePath("inbox path is not absolute: \(cfg.paths.inbox)")
        }
        return URL(fileURLWithPath: inbox)
            .deletingLastPathComponent()
            .appendingPathComponent(folderName)
    }

    /// True when `stem` is a non-rejected photo with a non-identity edit.
    public static func isEdited(session: Session, stem: String) -> Bool {
        guard session.get(stem) != .reject else { return false }
        let crop = session.crop(for: stem)
        let rawTilt = session.tilt(for: stem)
        let tilt = rawTilt.isFinite ? min(max(rawTilt, -45), 45) : 0
        let turns = ((session.quarterTurns(for: stem) % 4) + 4) % 4
        return !(crop?.isFullFrame ?? true) || abs(tilt) >= 0.05 || turns != 0
    }

    /// Render one job with the same `ImagePipeline.export` Finalize uses for
    /// `.applyCrop` dump output. The JPEG is staged under a temporary name in
    /// the date folder and renamed over the final name in one `renameat`, so a
    /// crash or a failed encode never leaves a partial file that the upload pass
    /// could pick up, and a re-render of the same stem never leaves a window in
    /// which the old render is gone.
    public static func render(_ job: Job) throws {
        let folder = job.destination.deletingLastPathComponent()
        let directory = try FinalizeDirectory(folder)
        let finalName = job.destination.lastPathComponent
        let temporaryName = ".tmp-" + UUID().uuidString + ".jpg"
        let temporary = folder.appendingPathComponent(temporaryName)
        defer { _ = try? FileManager.default.removeItem(at: temporary) }
        try ImagePipeline.export(src: job.source, crop: job.crop, to: temporary,
                                 tilt: job.tilt, quarterTurns: job.quarterTurns)
        try directory.verifyVisible()
        // Replaces an existing render of the same stem atomically: the upload
        // pass never sees the file missing or half-written.
        guard renameat(directory.fd, temporaryName, directory.fd, finalName) == 0 else {
            throw finalizePOSIX("replace Immich edit \(folder.path)/\(finalName)")
        }
    }

    /// Drops the retired whole render cache (Immich disconnect). The cache is
    /// PhotoCull's own derived data; archive, dump, inbox and trash are never
    /// touched. A missing folder is a no-op.
    public static func removeAll(cfg: PCConfig) throws {
        let cacheRoot = try root(cfg: cfg)
        guard let rootDirectory = try openIfPresent(cacheRoot) else { return }
        for name in try rootDirectory.entryNames() { try removeTree(name, in: rootDirectory) }
        let parent = try FinalizeDirectory(cacheRoot.deletingLastPathComponent())
        try parent.removeEmptyChild(rootDirectory)
    }

    /// Opens `url` as a pinned real directory, or nil when it is missing or not
    /// a directory (a symlink there is never followed).
    private static func openIfPresent(_ url: URL) throws -> FinalizeDirectory? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            if errno == ENOENT { return nil }
            throw finalizePOSIX("inspect Immich edit cache \(url.path)")
        }
        guard st.st_mode & S_IFMT == S_IFDIR else { return nil }
        return try FinalizeDirectory(url)
    }

    /// Removes `name` under the pinned `parent`: a file is unlinked, a real
    /// directory is emptied through its own descriptor (one date folder deep)
    /// and removed. Symlinks are unlinked, never followed.
    private static func removeTree(_ name: String, in parent: FinalizeDirectory, depth: Int = 0) throws {
        guard let child = try? parent.openExistingChildDirectory(name) else {
            if unlinkat(parent.fd, name, 0) != 0, errno != ENOENT {
                throw finalizePOSIX("remove Immich edit \(parent.currentPath)/\(name)")
            }
            return
        }
        guard depth < 2 else { throw FinalizeSafetyError("Unexpected nesting in Immich edit cache \(child.currentPath)") }
        for entry in try child.entryNames() { try removeTree(entry, in: child, depth: depth + 1) }
        try parent.removeEmptyChild(child, requireVisible: false)
    }
}
