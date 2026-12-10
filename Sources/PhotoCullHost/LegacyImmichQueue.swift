import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import PhotoCullCore

// LegacyImmichQueue.swift — the retired file queue under `<data root>/.photocull-immich/`.
//
// Before the unified `immich_queue` table, a server-side Finalize wrote one tiny
// record per date (`pending/<date>`) and a background worker uploaded every
// original under `archive/<date>/`. That worker is gone. Two things follow:
//
//   * Nothing is imported automatically. The old worker uploaded *every* file
//     under `archive/<date>/`, which can include a session that already reached
//     Immich, so a blind import could upload duplicates for a whole shoot.
//   * A leftover record is reported at startup instead, naming the folder and
//     the exact command that re-queues that date's archived files as ordinary
//     `pending` rows (`photocull-serve --immich-requeue-archive-date <date>`).
//
// Reading the records is deliberately tiny and read-only: a missing or
// symlinked folder, or any entry that is not a plain `YYYY-MM-DD` regular file,
// is ignored. Nothing here creates a folder.

public enum LegacyImmichQueue {
    /// `<parent of inbox>/.photocull-immich` — beside the inbox, never inside it.
    public static let folderName = ".photocull-immich"
    static let pendingFolderName = "pending"
    static let failedFolderName = "failed"

    /// The date records the retired queue left behind, oldest first.
    public struct Records: Sendable, Equatable {
        /// Dates that were still queued.
        public var pending: [String]
        /// Dates that had been dropped for good.
        public var failed: [String]

        public init(pending: [String] = [], failed: [String] = []) {
            self.pending = pending
            self.failed = failed
        }

        public var isEmpty: Bool { pending.isEmpty && failed.isEmpty }
    }

    public enum RequeueError: Error, CustomStringConvertible {
        case invalidDate(String)
        case archiveFolderMissing(String)
        case archiveFolderUnsafe(String)
        case ambiguousStem(date: String, first: String, second: String)

        public var description: String {
            switch self {
            case .invalidDate(let date):
                return "--immich-requeue-archive-date needs a YYYY-MM-DD date, got \(date)"
            case .archiveFolderMissing(let path):
                return "there is no archive folder to re-queue: \(path)"
            case .archiveFolderUnsafe(let path):
                return "\(path) is not a real directory; refusing to read it"
            case .ambiguousStem(let date, let first, let second):
                return "archive/\(date)/ holds \(first) and \(second), which the queue would "
                    + "treat as one photo; rename or move one, then re-queue"
            }
        }
    }

    /// The date records the retired queue left in `root`.
    public static func records(root: URL) -> Records {
        let legacy = root.appendingPathComponent(folderName, isDirectory: true)
        return Records(pending: dateRecords(in: legacy.appendingPathComponent(pendingFolderName)),
                       failed: dateRecords(in: legacy.appendingPathComponent(failedFolderName)))
    }

    /// Logs one line per leftover date record (docs/HOME-SERVER.md §10). Called at
    /// startup only when the Immich hand-off is configured — the records say
    /// nothing about a host that does not upload.
    public static func warnAboutRecords(cfg: PCConfig, mode: LibraryMode, log: (String) -> Void) {
        let root = libraryRoot(cfg: cfg)
        // The repair must name the same library this host serves: a REAL host
        // needs its marker-proved root, a DEV one is the throwaway root already.
        let target = mode == .real
            ? "--real --data-root \(root.path) --immich-requeue-archive-date"
            : "--immich-requeue-archive-date"
        let left = records(root: root)
        for date in left.pending {
            log("immich: \(folderName)/\(pendingFolderName)/\(date) is a legacy queue record; "
                + "this host no longer uploads that date automatically. To re-queue its archived "
                + "files run: photocull-serve \(target) \(date)")
        }
        for date in left.failed {
            log("immich: \(folderName)/\(failedFolderName)/\(date) is a legacy queue record of a "
                + "date the old worker had given up on; it is not uploaded automatically. To "
                + "re-queue its archived files run: photocull-serve \(target) \(date)")
        }
    }

    /// Enqueues every JPG and RAW directly under `archive/<date>/` as `pending`
    /// rows, in the shape the retired worker would have uploaded them: the
    /// UPPERCASED stem as `deviceAssetId`, the file's modification time as the
    /// capture time, and `legacy-<date>` as the synthetic session id (so the
    /// queue's `UNIQUE (session_id, stem, kind)` holds).
    ///
    /// Idempotent through the store (`importPendingImmichRows` leaves an existing
    /// row alone) and returns how many rows were new. Dotfiles, subfolders and
    /// symlinks are skipped, exactly like the old worker; nothing outside
    /// `archive/<date>/` is read.
    @discardableResult
    public static func requeueArchiveDate(cfg: PCConfig, date: String,
                                          log: (String) -> Void = { _ in }) throws -> Int {
        guard WireValidation.validDate(date), date != "undated" else {
            throw RequeueError.invalidDate(date)
        }
        let archive = PCConfig.expandHome(cfg.paths.archive)
        guard archive.utf8.first == UInt8(ascii: "/") else {
            throw RequeueError.archiveFolderUnsafe(cfg.paths.archive)
        }
        let folder = URL(fileURLWithPath: archive).appendingPathComponent(date)
        var info = stat()
        guard lstat(folder.path, &info) == 0 else {
            throw RequeueError.archiveFolderMissing(folder.path)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw RequeueError.archiveFolderUnsafe(folder.path)
        }
        let jpgExtensions = cfg.jpgExtSet
        let rawExtensions = cfg.rawExtSet
        var entries: [ImmichQueueEntry] = []
        for name in regularFileNames(in: folder) {
            guard name.utf8.first != UInt8(ascii: ".") else { continue }
            let ext = URL(fileURLWithPath: name).pathExtension.uppercased()
            let kind: ImmichQueueEntry.Kind
            if jpgExtensions.contains(ext) {
                kind = .jpg
            } else if rawExtensions.contains(ext) {
                kind = .raw
            } else {
                continue
            }
            let stem = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent.uppercased()
            guard !stem.isEmpty else { continue }
            var entry = stat()
            guard lstat(folder.appendingPathComponent(name).path, &entry) == 0 else { continue }
            entries.append(ImmichQueueEntry(stem: stem, kind: kind, archivePath: name,
                                            captureMTime: milliseconds(entry)))
        }
        guard !entries.isEmpty else {
            log("immich: archive/\(date)/ holds no JPG or RAW to re-queue")
            return 0
        }
        // The queue holds one row per (stem, kind); two files that share both
        // (IMG.JPG and IMG.JPEG, two RAW formats) can't both be queued, so the
        // date is refused rather than half re-queued.
        var seen: [String: String] = [:]
        for entry in entries {
            let key = "\(entry.stem)/\(entry.kind.rawValue)"
            if let other = seen[key] {
                throw RequeueError.ambiguousStem(date: date, first: other, second: entry.archivePath)
            }
            seen[key] = entry.archivePath
        }
        let store: LibraryStore
        do {
            store = try LibraryStore(root: libraryRoot(cfg: cfg))
        } catch {
            throw RequeueError.archiveFolderUnsafe("cannot open the library store: \(error)")
        }
        defer { store.close() }
        let inserted = try store.importPendingImmichRows(sessionID: "legacy-\(date)", date: date,
                                                         entries: entries)
        log("immich: re-queued \(inserted) of \(entries.count) archived file(s) of \(date) "
            + "(session legacy-\(date)); an existing queue row was left as it was")
        return inserted
    }

    // MARK: - Safe reads

    private static func libraryRoot(cfg: PCConfig) -> URL {
        URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.inbox)).deletingLastPathComponent()
    }

    /// `YYYY-MM-DD` record files in a pinned, real folder. A symlinked folder, a
    /// symlinked record, a subfolder or anything else is not a record.
    private static func dateRecords(in folder: URL) -> [String] {
        regularFileNames(in: folder).filter { WireValidation.validDate($0) }
    }

    /// Directly contained regular, non-symlink files of a real directory, sorted.
    private static func regularFileNames(in folder: URL) -> [String] {
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return [] }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
            return []
        }
        return names.sorted().filter { name in
            var entry = stat()
            return lstat(folder.appendingPathComponent(name).path, &entry) == 0
                && entry.st_mode & S_IFMT == S_IFREG
        }
    }

    private static func milliseconds(_ info: stat) -> Int64 {
        let seconds: Int64
        let nanos: Int64
        #if canImport(Darwin)
        seconds = Int64(info.st_mtimespec.tv_sec)
        nanos = Int64(info.st_mtimespec.tv_nsec)
        #else
        seconds = Int64(info.st_mtim.tv_sec)
        nanos = Int64(info.st_mtim.tv_nsec)
        #endif
        return seconds * 1000 + nanos / 1_000_000
    }
}
