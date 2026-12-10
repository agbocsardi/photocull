import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import PhotoCullCore

// TrashRetention.swift — how long a finalized session's rejects stay on the
// server (docs/HOME-SERVER.md §8).
//
// One sweep at startup, no timer: a home server that is restarted runs it every
// time it comes up, and nothing deletes files while the app is idle.
//
// Two kinds of folder are swept, and nothing else:
//   * `trash/<YYYY-MM-DD>/` — the legacy date-keyed layout Finalize still uses
//     for a session whose folder is named by a date;
//   * `trash/<folder_name>/` for a **finalized** session in `state.db` — the
//     upload-declared sessions, whose folder is named by their opaque id. Their
//     rejects are real and must expire like any other session's.
//
// An open session's folder, an unknown name, or any other entry in the trash
// root is never touched. Only real directories are removed: a symlink is never
// followed, at the root or at an entry. The store is read-only here — a library
// without `state.db` keeps its date folders and has no session folders to sweep,
// so the sweep never creates a database.

public enum TrashRetention {
    /// Removes the swept folders under the trash root whose modification time is
    /// older than `days` days. `0` keeps everything. Failures are logged, never
    /// fatal: a host must still start with an unreadable trash folder.
    public static func sweep(cfg: PCConfig, days: Int,
                             log: @escaping (String) -> Void = { _ in }) {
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
        guard let sessions = sessionFolders(cfg: cfg, log: log) else {
            log("trash retention: cannot read the library store; nothing removed")
            return
        }
        let cutoff = Date().timeIntervalSince1970 - Double(days) * 86_400
        for name in names.sorted() where isSwept(name, finalized: sessions.finalized,
                                                  live: sessions.live) {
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

    /// A trash folder is swept when it is a legacy `YYYY-MM-DD` folder or the
    /// folder name of a finalized session, and no open, finalizing or
    /// recovering session owns that name now (folder names are reused after a
    /// finalize, and an interrupted finalize's rejects are what recovery needs).
    /// `undated` is never swept.
    private static func isSwept(_ name: String, finalized: Set<String>, live: Set<String>) -> Bool {
        guard !live.contains(name) else { return false }
        if name != "undated", WireValidation.validDate(name) { return true }
        return finalized.contains(name)
    }

    /// Folder names of finalized sessions, and of sessions that still own their
    /// folder (open, finalizing, recovering). Opened read-only — no migration,
    /// no WAL switch — so the sweep never writes the database. A missing
    /// database means no sessions; an unreadable one returns nil (sweep nothing).
    private static func sessionFolders(cfg: PCConfig, log: (String) -> Void)
        -> (finalized: Set<String>, live: Set<String>)? {
        var finalized = Set<String>(), live = Set<String>()
        let root = URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.inbox))
            .deletingLastPathComponent()
        let path = LibraryStore.databasePath(root: root).path
        guard FileManager.default.fileExists(atPath: path) else { return (finalized, live) }
        do {
            let db = try SQLiteDatabase.openReadOnly(path: path)
            defer { db.close() }
            let statement = try db.prepare("SELECT folder_name, status FROM sessions")
            while try statement.step() == .row {
                guard let name = statement.text(at: 0), let status = statement.text(at: 1) else { continue }
                // A folder name is one path component by construction; anything
                // else in a foreign database is not a folder this sweep may name.
                guard isPlainName(name) else {
                    log("trash retention: refused session folder \(name)")
                    continue
                }
                if status == "finalized" { finalized.insert(name) } else { live.insert(name) }
            }
        } catch {
            log("trash retention: cannot read sessions: \(error.localizedDescription)")
            return nil
        }
        return (finalized, live)
    }

    private static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }

    private static func modificationTime(_ info: stat) -> TimeInterval {
        #if canImport(Darwin)
        return TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
        #else
        return TimeInterval(info.st_mtim.tv_sec) + TimeInterval(info.st_mtim.tv_nsec) / 1e9
        #endif
    }
}
