import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import PhotoCullCore

// TrashRetention.swift — how long a finalized session's rejects stay on the
// server (docs/REMOTE-CULL.md §6 and §8).
//
// One sweep at startup, no timer: a home server that is restarted runs it every
// time it comes up, and nothing deletes files while the app is idle. Only
// `trash/<YYYY-MM-DD>/` folders are removed, and only when both are real
// directories: a symlink is never followed, at the root or at an entry, and
// anything else in the trash root is left alone.

enum TrashRetention {
    /// Removes date folders under the trash root whose modification time is
    /// older than `days` days. `0` keeps everything. Failures are logged, never
    /// fatal: a host must still start with an unreadable trash folder.
    static func sweep(cfg: PCConfig, days: Int, log: (String) -> Void) {
        guard days > 0 else { return }
        let root: URL
        do {
            root = try ServerFinalize.trashRoot(cfg: cfg)
        } catch {
            log("trash retention: \(error)")
            return
        }
        var info = stat()
        // No trash folder yet: nothing to do. Anything else must be a real
        // directory; a symlinked root is refused rather than swept through.
        guard lstat(root.path, &info) == 0 else { return }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            log("trash retention: \(root.path) is not a real directory; nothing removed")
            return
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else {
            log("trash retention: cannot read \(root.path)")
            return
        }
        let cutoff = Date().timeIntervalSince1970 - Double(days) * 86_400
        for name in names.sorted() where SyncStore.validDate(name) && name != "undated" {
            let folder = root.appendingPathComponent(name)
            var entry = stat()
            // lstat: a symlink is its own type here, so it is never followed.
            guard lstat(folder.path, &entry) == 0, entry.st_mode & S_IFMT == S_IFDIR,
                  modificationTime(entry) < cutoff else { continue }
            do {
                try FileManager.default.removeItem(at: folder)
                log("trash retention: removed \(folder.path)")
            } catch {
                log("trash retention: could not remove \(folder.path): \(error.localizedDescription)")
            }
        }
    }

    private static func modificationTime(_ info: stat) -> TimeInterval {
        #if canImport(Darwin)
        return TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
        #else
        return TimeInterval(info.st_mtim.tv_sec) + TimeInterval(info.st_mtim.tv_nsec) / 1e9
        #endif
    }
}
