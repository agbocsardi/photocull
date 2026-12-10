import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import PhotoCullCore

// ArchiveRetention.swift — opt-in pruning of archived keepers after Immich
// confirms them (docs/HOME-SERVER.md §10).
//
// Once Immich is the owner's photo library, `archive/` is a durable hand-off
// staging buffer rather than a permanent second copy. This pruner deletes an
// archived file only when ALL of the following hold:
//   * the owner explicitly opted in (`days >= 0`, where `0` prunes as soon as
//     Immich confirms and `N > 0` waits `N` days after confirmation);
//   * the row in `immich_queue` is `done` with a non-empty `immich_asset_id`
//     and a recorded `completed_at <= now - days * 86_400_000`;
//   * no live (non-finalized) session currently owns that folder name;
//   * the archive root, the session folder, and the target file are all real
//     non-symlink entries (`lstat` + `unlink`, never following symlinks).
//
// Empty session folders are removed with POSIX `rmdir`, which atomically
// refuses a non-empty directory — so any file not accounted for by a confirmed
// queue row is left untouched. Each pruned row gets `pruned_at` recorded while
// staying `status = 'done'` with its `immich_asset_id` intact.

public enum ArchiveRetention {
    private static let millisecondsPerDay: Int64 = 86_400_000

    /// Prunes archived files whose Immich uploads were confirmed at least
    /// `days` days before `now`. Returns the number of rows marked pruned.
    @discardableResult
    public static func prune(store: LibraryStore, archiveRoot: URL, days: Int,
                             now: Int64 = LibraryStore.nowMilliseconds(),
                             log: @escaping (String) -> Void = { _ in }) -> Int {
        guard days >= 0 else { return 0 }
        var rootInfo = stat()
        guard lstat(archiveRoot.path, &rootInfo) == 0 else {
            // No archive directory yet: nothing to prune.
            return 0
        }
        guard rootInfo.st_mode & S_IFMT == S_IFDIR else {
            log("archive retention: \(archiveRoot.path) is not a real directory; nothing pruned")
            return 0
        }

        let cutoff = now - Int64(days) * millisecondsPerDay
        var pruned = 0
        var touchedFolders = Set<String>()

        while true {
            let rows: [ImmichQueueRecord]
            do {
                rows = try store.prunableImmichRows(olderThan: cutoff)
            } catch {
                log("archive retention: cannot read queue: \(error.localizedDescription)")
                break
            }
            guard !rows.isEmpty else { break }

            var passProgress = 0
            for row in rows {
                guard isPlainName(row.date), isPlainName(row.archivePath) else {
                    log("archive retention: refused unsafe path archive/\(row.date)/\(row.archivePath)")
                    continue
                }
                let folder = archiveRoot.appendingPathComponent(row.date, isDirectory: true)
                var folderInfo = stat()
                if lstat(folder.path, &folderInfo) != 0 {
                    if errno == ENOENT {
                        // Session folder already gone: mark pruned so we stop retrying it.
                        if markPruned(store: store, id: row.id, now: now, log: log) {
                            pruned += 1
                            passProgress += 1
                        }
                    } else {
                        log("archive retention: cannot stat \(folder.path): \(String(cString: strerror(errno)))")
                    }
                    continue
                }
                guard folderInfo.st_mode & S_IFMT == S_IFDIR else {
                    log("archive retention: \(folder.path) is not a real directory; skipping \(row.archivePath)")
                    continue
                }

                let file = folder.appendingPathComponent(row.archivePath, isDirectory: false)
                var fileInfo = stat()
                if lstat(file.path, &fileInfo) != 0 {
                    if errno == ENOENT {
                        if markPruned(store: store, id: row.id, now: now, log: log) {
                            pruned += 1
                            passProgress += 1
                            touchedFolders.insert(row.date)
                        }
                    } else {
                        log("archive retention: cannot stat \(file.path): \(String(cString: strerror(errno)))")
                    }
                    continue
                }
                guard fileInfo.st_mode & S_IFMT == S_IFREG else {
                    log("archive retention: \(file.path) is not a regular file; refused")
                    continue
                }

                if unlink(file.path) == 0 || errno == ENOENT {
                    log("archive retention: pruned archive/\(row.date)/\(row.archivePath) (immich \(row.immichAssetID ?? ""))")
                    if markPruned(store: store, id: row.id, now: now, log: log) {
                        pruned += 1
                        passProgress += 1
                        touchedFolders.insert(row.date)
                    }
                } else {
                    log("archive retention: could not unlink \(file.path): \(String(cString: strerror(errno)))")
                }
            }
            if passProgress == 0 { break }
        }

        for name in touchedFolders.sorted() {
            let folder = archiveRoot.appendingPathComponent(name, isDirectory: true)
            var info = stat()
            guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
            if rmdir(folder.path) == 0 {
                log("archive retention: removed empty archive/\(name)")
            }
        }

        return pruned
    }

    private static func markPruned(store: LibraryStore, id: Int64, now: Int64,
                                   log: (String) -> Void) -> Bool {
        do {
            return try store.markImmichArchivedFilePruned(id: id, now: now)
        } catch {
            log("archive retention: could not mark row \(id) pruned: \(error.localizedDescription)")
            return false
        }
    }

    private static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }
}
