import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// ServerFinalize.swift — Finalize on a host that owns the photos but has none of
// the Mac's frameworks (docs/REMOTE-CULL.md §8).
//
// The Mac app's Finalize moves rejects to the macOS Trash and can render edited
// keepers with ImageIO. A headless host has neither: it keeps rejects in its own
// `<parent of inbox>/trash/<date>/` folder and archives keepers byte for byte.
// Everything else is the Mac's own code: the session lock, the claims directory,
// the recovery record and progress journal, exclusive renames that never replace
// a file, and the emptied-session cleanup.

/// A finalize the host must refuse instead of attempting (HTTP 409).
public enum ServerFinalizeRefusal: Error, CustomStringConvertible, Sendable {
    /// Photos are still undecided. The Mac treats them as keep; a host refuses,
    /// because nobody there can see what would be archived.
    case undecided(String)
    /// A destination already holds a file with that name.
    case collision(String)
    /// Another Finalize owns the session lock.
    case locked(String)

    public var description: String {
        switch self {
        case .undecided(let message), .collision(let message), .locked(let message):
            return message
        }
    }
}

public struct ServerFinalizeResult: Sendable, Equatable {
    /// The session's summary as it was finalized.
    public var stats: FinalizeStats
    /// Session folders kept because they still hold more than a sidecar.
    public var retainedFolders: [String]

    public init(stats: FinalizeStats, retainedFolders: [String]) {
        self.stats = stats
        self.retainedFolders = retainedFolders
    }
}

public enum ServerFinalize {
    /// `<parent of inbox>/trash` — beside the inbox like `.photocull-incoming/`
    /// and `.photocull-previews/`, never inside it. `--trash-retention-days`
    /// empties its date folders (docs/REMOTE-CULL.md §6).
    public static func trashRoot(cfg: PCConfig) throws -> URL {
        let inbox = PCConfig.expandHome(cfg.paths.inbox)
        guard inbox.utf8.first == UInt8(ascii: "/") else {
            throw FinalizeSafetyError("inbox path is not absolute: \(cfg.paths.inbox)")
        }
        return URL(fileURLWithPath: inbox).deletingLastPathComponent().appendingPathComponent("trash")
    }

    /// Finalize one session where it lives. Throws `ServerFinalizeRefusal` for the
    /// three refusals the API reports as 409; anything else is a failure.
    public static func run(cfg: PCConfig, date: String) throws -> ServerFinalizeResult {
        try FinalizeDirectory.basename(date)
        let stats = try Finalize.summary(cfg: cfg, date: date)
        guard stats.undecided == 0 else {
            throw ServerFinalizeRefusal.undecided("session \(date) still has \(stats.undecided) "
                + "undecided photo(s); decide every photo before finalizing")
        }
        try checkDestinations(cfg: cfg, date: date)
        let trash = try trashRoot(cfg: cfg)

        let result: FinalizeResult
        do {
            // No dump: exports need ImageIO. Keepers keep their own bytes.
            result = try Finalize.run(cfg: cfg, date: date, dump: false, cropMode: .original,
                                      dumpOverride: nil,
                                      hooks: FinalizeHooks(trash: { claimed in
                try moveToTrash(claimed, root: trash, date: date)
            }))
        } catch let error as FinalizeSafetyError where error.lockContention {
            throw ServerFinalizeRefusal.locked("another Finalize owns session \(date); retry later")
        }
        return ServerFinalizeResult(stats: stats, retainedFolders: result.retainedFolders)
    }

    /// Refuse before a single claim when a destination already holds that name.
    /// The Mac suffixes (`_2`) while the owner watches; a host has nobody to ask,
    /// and silently renaming an archived photo would be worse than a 409.
    private static func checkDestinations(cfg: PCConfig, date: String) throws {
        let inbox = try Finalize.inboxFolder(cfg: cfg, date: date)
        let (pairs, orphans) = try FilePairs.scan(folder: inbox, jpgExts: cfg.jpgExtSet,
                                                 rawExts: cfg.rawExtSet)
        // Finalize.summary already decoded this sidecar strictly; the strict flag
        // keeps a corrupt file from deciding where a photo goes.
        let session = try Session.load(folder: inbox, strict: true)
        let archive = URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.archive))
            .appendingPathComponent(date)
        let trash = try trashRoot(cfg: cfg).appendingPathComponent(date)

        var destinations: [(root: String, folder: URL, name: String)] = []
        for pair in pairs {
            let rejected = session.get(pair.stem) == .reject
            let root = rejected ? "trash" : "archive"
            let folder = rejected ? trash : archive
            destinations.append((root, folder, pair.jpg.lastPathComponent))
            if let raw = pair.raw { destinations.append((root, folder, raw.lastPathComponent)) }
        }
        for raw in orphans { destinations.append(("archive", archive, raw.lastPathComponent)) }

        for (root, folder, name) in destinations {
            try FinalizeDirectory.basename(name)
            let path = folder.appendingPathComponent(name)
            var st = stat()
            if lstat(path.path, &st) == 0 {
                throw ServerFinalizeRefusal.collision("\(root)/\(date)/\(name) already exists; "
                    + "nothing was moved")
            }
            guard errno == ENOENT else { throw finalizePOSIX("inspect \(path.path)") }
        }
    }

    /// The `FinalizeHooks.trash` seam: the claimed file is inside the session's
    /// private claims directory, so it moves into the server's trash with the
    /// same exclusive rename as every other destination. Runs inside Finalize's
    /// recovery record, which then records where the file went.
    private static func moveToTrash(_ claimed: URL, root: URL, date: String) throws -> URL {
        let name = claimed.lastPathComponent
        try FinalizeDirectory.basename(name)
        let day = try ensureDirectory(root).ensureChildDirectory(date)
        let owned = try FinalizeDirectory(claimed.deletingLastPathComponent())
        try owned.move(name, to: day, name: name)
        return day.url.appendingPathComponent(name)
    }

    /// Creates `url` if needed and pins it: a symlink or file there is refused,
    /// never followed.
    private static func ensureDirectory(_ url: URL) throws -> FinalizeDirectory {
        if mkdir(url.path, 0o755) != 0, errno != EEXIST {
            throw finalizePOSIX("create \(url.path)")
        }
        return try FinalizeDirectory(url)
    }
}
