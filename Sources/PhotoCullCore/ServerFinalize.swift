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
//
// What differs is the policy, and it is opt-in through `FinalizeHooks` so the
// Mac keeps its own behaviour (undecided → keep, `_2` suffix on collision):
// under the session lock, before any destination exists, the host refuses a
// photo set it cannot honestly move — still-arriving files, undecided photos —
// and it refuses a taken destination name instead of renaming around it.

/// A finalize the host must refuse instead of attempting (HTTP 409).
public enum ServerFinalizeRefusal: Error, CustomStringConvertible, Sendable {
    /// §7 files are still on their way: the session on disk is not the session
    /// the manifest describes yet.
    case stillArriving(String)
    /// Photos are still undecided. The Mac treats them as keep; a host refuses,
    /// because nobody there can see what would be archived.
    case undecided(String)
    /// A destination already holds a file with that name.
    case collision(String)
    /// Another Finalize owns the session lock.
    case locked(String)

    public var description: String {
        switch self {
        case .stillArriving(let message), .undecided(let message),
             .collision(let message), .locked(let message):
            return message
        }
    }
}

public struct ServerFinalizeResult: Sendable, Equatable {
    /// The whole session as it was finalized: `total == keep + reject`.
    public var total: Int
    public var keep: Int
    public var reject: Int
    /// Session folders kept because they still hold more than a sidecar.
    public var retainedFolders: [String]

    public init(total: Int, keep: Int, reject: Int, retainedFolders: [String]) {
        self.total = total
        self.keep = keep
        self.reject = reject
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
    /// refusals the API reports as 409; anything else is a failure.
    public static func run(cfg: PCConfig, date: String) throws -> ServerFinalizeResult {
        try FinalizeDirectory.basename(date)
        let mover = TrashMover(root: try trashRoot(cfg: cfg), date: date)
        // Filled by the in-lock policy check below; a finalize that moves
        // anything has passed it.
        var counted: (total: Int, keep: Int, reject: Int)?
        let result: FinalizeResult
        do {
            // No dump: exports need ImageIO. Keepers keep their own bytes.
            result = try Finalize.run(cfg: cfg, date: date, dump: false, cropMode: .original,
                                      dumpOverride: nil,
                                      hooks: FinalizeHooks(trash: { try mover.move($0) },
                                                           prepare: { preparation in
                counted = try readiness(preparation: preparation, cfg: cfg, date: date)
            }, strictDestinations: true))
        } catch let error as FinalizeSafetyError where error.lockContention {
            throw ServerFinalizeRefusal.locked("another Finalize owns session \(date); retry later")
        } catch let error as FinalizeSafetyError where error.destinationTaken {
            throw ServerFinalizeRefusal.collision(error.message)
        }
        guard let counted else {
            throw FinalizeSafetyError("Finalize of \(date) planned nothing to count")
        }
        return ServerFinalizeResult(total: counted.total, keep: counted.keep,
                                    reject: counted.reject,
                                    retainedFolders: result.retainedFolders)
    }

    /// The host's policy, run by Finalize under the session lock and before any
    /// destination folder exists: refuse the session, or return the counts the
    /// response reports.
    private static func readiness(preparation: FinalizePreparation, cfg: PCConfig,
                                  date: String) throws -> (total: Int, keep: Int, reject: Int) {
        do {
            // §7: a date is finished arriving when every declared file is
            // `complete`. Moving a half-synced session would archive a subset
            // and delete the sidecar decisions for the rest.
            let arriving = try SyncStore.arrivingFiles(cfg: cfg, date: date)
            guard arriving.isEmpty else {
                throw ServerFinalizeRefusal.stillArriving("\(arriving.count) file(s) still arriving "
                    + "for \(date); finish syncing first")
            }
            // The same photo set every other route serves (`SyncStore.sessionPhotos`):
            // the files on disk — orphan RAWs included — unioned with the
            // manifest's declarations, which may still add stems.
            let manifest = try SyncStore.manifest(cfg: cfg, date: date)
            var stems = Set(preparation.stems)
            for photo in manifest?.photos ?? [] { stems.insert(photo.stem) }
            var keep = 0, reject = 0, undecided = 0
            for stem in stems {
                switch preparation.session.get(stem) {
                case .keep: keep += 1
                case .reject: reject += 1
                case .undecided: undecided += 1
                }
            }
            guard undecided == 0 else {
                throw ServerFinalizeRefusal.undecided("session \(date) still has \(undecided) "
                    + "undecided photo(s); decide every photo before finalizing")
            }
            return (stems.count, keep, reject)
        } catch let error as SyncError {
            throw FinalizeSafetyError("cannot read this date's upload manifest: \(error)")
        }
    }
}

/// The `FinalizeHooks.trash` seam: a claimed file is inside the session's private
/// claims directory, so it moves into the server's trash with the same exclusive
/// rename as every other destination. Runs inside Finalize's recovery record,
/// which then records where the file went.
///
/// Pins what it opens: the `trash/<date>/` folder is created once per run, not
/// once per rejected file, and the claims directory is reused while it stays
/// the same folder.
private final class TrashMover {
    private let root: URL
    private let date: String
    private var dayFolder: FinalizeDirectory?
    private var claims: FinalizeDirectory?

    init(root: URL, date: String) {
        self.root = root
        self.date = date
    }

    func move(_ claimed: URL) throws -> URL {
        let name = claimed.lastPathComponent
        try FinalizeDirectory.basename(name)
        let target = try dayDirectory()
        if claims?.url.path != claimed.deletingLastPathComponent().path {
            claims = try FinalizeDirectory(claimed.deletingLastPathComponent())
        }
        guard let owned = claims else {
            throw FinalizeSafetyError("cannot open the claims directory for \(name)")
        }
        try owned.move(name, to: target, name: name)
        return target.url.appendingPathComponent(name)
    }

    /// Creates `trash/<date>/` on the first reject and pins it: a symlink or
    /// file there is refused, never followed.
    private func dayDirectory() throws -> FinalizeDirectory {
        if let dayFolder { return dayFolder }
        if mkdir(root.path, 0o755) != 0, errno != EEXIST {
            throw finalizePOSIX("create \(root.path)")
        }
        let created = try FinalizeDirectory(root).ensureChildDirectory(date)
        dayFolder = created
        return created
    }
}
