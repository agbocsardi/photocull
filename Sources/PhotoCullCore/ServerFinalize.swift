import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// ServerFinalize.swift — Finalize on a host that owns the photos but has no
// macOS Trash (docs/REMOTE-CULL.md §8).
//
// The Mac app's Finalize moves rejects to the macOS Trash. A headless host
// keeps rejects in its own `<parent of inbox>/trash/<date>/` folder and
// renders edited RAW-backed keepers with the same portable image-core pipeline
// (`ImagePipeline.export`), archiving the edited JPEG under the original JPG's
// name and sending the uncropped original JPG to `trash/<date>/`. Everything
// else is the Mac's own code: the session lock, the claims directory, the
// recovery record and progress journal, exclusive renames that never replace a
// file, and the emptied-session cleanup.
//
// What differs is the policy, and it is opt-in through `FinalizeHooks` so the
// Mac keeps its own behaviour (undecided → keep, `_2` suffix on collision):
// under the session lock, before any destination exists, the host refuses a
// photo set it cannot honestly move — still-arriving files, undecided photos —
// and it refuses a taken destination name, in the archive *and* in its trash,
// instead of renaming around it. It also trashes a RAW-only stem that was
// decided `reject` instead of archiving it like the Mac does.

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

    /// Writes `session` into the session folder's `.photocull.json`.
    ///
    /// The API's store is authoritative for decisions and edits
    /// (docs/ARCHITECTURE.md §2.4), while Finalize's own machinery still reads the
    /// sidecar: a host merges the sidecar and the store per field and calls this
    /// with the result before `run`, so the moves act on exactly that state. The
    /// folder is opened the way `run` opens it (a pinned, no-follow descriptor),
    /// so a symlinked or replaced folder is refused with nothing written.
    public static func writeSidecar(_ session: Session, cfg: PCConfig, date: String) throws {
        try FinalizeDirectory.basename(date)
        // Through the session-folder lock the Mac's saves and Finalize take, as a
        // per-field merge with what is on disk *now* (larger stamp wins): a Mac
        // save that landed after `session` was built is kept, not overwritten.
        let folder = try Finalize.inboxFolder(cfg: cfg, date: date)
        try SessionStore.merge(session, folder: folder, retryFor: 2)
    }

    /// True when another writer (a running Finalize, or a sidecar save) holds the
    /// session folder's lock right now. A missing folder is not locked.
    public static func isLocked(cfg: PCConfig, date: String) -> Bool {
        guard let folder = try? Finalize.inboxFolder(cfg: cfg, date: date) else { return false }
        do {
            let directory = try FinalizeDirectory(folder, lock: true)
            directory.releaseLock()
            return false
        } catch let error as FinalizeSafetyError where error.lockContention {
            return true
        } catch {
            return false
        }
    }

    /// The record Finalize leaves in the session folder when it stops between
    /// two moves (`FinalizeRecovery.name`). `run` refuses a folder that still has
    /// one instead of guessing the state of files it may have moved.
    public static let recoveryRecordName = FinalizeRecovery.name

    /// True when a failed `run` may have moved a file: it left its recovery
    /// record or a claims folder in the session folder. A failure that left
    /// neither moved nothing, and the session may be reopened instead of being
    /// held in `recovering` for a repair nobody needs. A folder that is gone or
    /// unreadable after a failure cannot say, so it counts as interrupted.
    public static func interrupted(cfg: PCConfig, date: String) -> Bool {
        let folder = try? Finalize.inboxFolder(cfg: cfg, date: date)
        guard let folder, let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
            return true
        }
        return names.contains { name in
            name == Self.recoveryRecordName || name.hasPrefix(".photocull-claims-")
        }
    }

    /// Finalize one session where it lives. Throws `ServerFinalizeRefusal` for the
    /// refusals the API reports as 409; anything else is a failure.
    ///
    /// `beforeMoves`, when provided, runs under the session lock after every
    /// refusal check (readiness, trash destinations and strict archive
    /// destinations) has passed and before any photo moves, with the exact
    /// sidecar and files Finalize is about to move: its JPG pairs (each with its
    /// RAW when it has one) and every RAW-only stem. Throwing refuses the
    /// finalize with nothing moved.
    ///
    /// `commit`, when provided, runs from `allMoved`: once every file has moved,
    /// after the durable §7 marker and before the emptied session folder and its
    /// sidecar are removed. Throwing leaves the recovery record this run still
    /// holds in place, which is the state a repair is asked for.
    ///
    /// `log` reports decisions that are not errors — such as an edited keeper
    /// whose render failed or could not preserve EXIF, so its original JPG
    /// stayed in the archive (docs/REMOTE-CULL.md §8).
    public static func run(cfg: PCConfig, date: String,
                           beforeMoves: ((_ session: Session,
                                          _ jpgPairs: [(stem: String, jpg: URL, raw: URL?)],
                                          _ orphanRAWs: [(stem: String, raw: URL)]) throws -> Void)? = nil,
                           commit: (() throws -> Void)? = nil,
                           log: @escaping (String) -> Void = { _ in }) throws -> ServerFinalizeResult {
        try FinalizeDirectory.basename(date)
        let mover = TrashMover(root: try trashRoot(cfg: cfg), date: date)
        // Filled by the in-lock policy check below; a finalize that moves
        // anything has passed it.
        var counted: (total: Int, keep: Int, reject: Int)?
        let hooks = FinalizeHooks(
            trash: { try mover.move($0) },
            prepare: { preparation in
                counted = try readiness(preparation: preparation, cfg: cfg, date: date)
                // The trash side is a destination set too: a symlinked trash
                // folder or a taken reject name is refused here, under the lock
                // and before anything moves, instead of failing the move phase
                // with photos already parked in the claims folder. An edited
                // RAW-backed keeper's original JPG joins that set because
                // Finalize archives its render and trashes the original.
                var names = preparation.rejectedNames
                names += preparation.editedKeepers
                    .filter { ImmichEdits.isEdited(session: preparation.session, stem: $0.stem) }
                    .map(\.jpg)
                try mover.verifyDestinations(names)
            },
            beforeMoves: beforeMoves.map { callback in
                { preparation in
                    try callback(preparation.session, preparation.jpgPairs,
                                 preparation.orphanRAWs)
                }
            },
            strictDestinations: true,
            allMoved: {
                try recordFinalized(cfg: cfg, date: date)
                try commit?()
            },
            rejectOrphanRAWs: true,
            log: { message in log("\(date): \(message)") })
        let result: FinalizeResult
        do {
            // No dump: the server Finalize writes no dump folder. RAW-backed
            // edited keepers are rendered natively via image-core from the
            // authoritative sidecar, and JPG-only keepers keep their original
            // bytes.
            result = try Finalize.run(cfg: cfg, date: date, dump: false, cropMode: .original,
                                      dumpOverride: nil, hooks: hooks)
        } catch let error as FinalizeSafetyError where error.lockContention {
            throw ServerFinalizeRefusal.locked("another Finalize owns session \(date); retry later")
        } catch let error as FinalizeSafetyError where error.destinationTaken {
            throw ServerFinalizeRefusal.collision(error.message)
        }
        guard let counted else {
            throw FinalizeSafetyError("Finalize of \(date) planned nothing to count")
        }
        // A render that could not be used leaves the original JPG archived: say
        // how many, so a keeper archived uncropped is never silent (review L5).
        if result.editFallbacks > 0 {
            log("\(date): \(result.editFallbacks) edited keeper(s) kept their original JPG")
        }
        // The archived names are not reported onward: this run staged its queue
        // rows from the sidecar and pairs it moved (PhotoCullHost's
        // `FinalizeQueue`), so nothing here has to describe the archive again.
        return ServerFinalizeResult(total: counted.total, keep: counted.keep,
                                    reject: counted.reject,
                                    retainedFolders: result.retainedFolders)
    }

    /// The durable §7 marker, written by `FinalizeHooks.allMoved` the moment the
    /// last photo has moved and before the session folder and sidecar are
    /// removed: a crash in that short window leaves an archived date without a
    /// marker (re-create it by hand, §7), never a date the Mac may recreate.
    private static func recordFinalized(cfg: PCConfig, date: String) throws {
        do { try SyncStore.markFinalized(cfg: cfg, date: date) } catch {
            throw FinalizeSafetyError("every photo moved, but this server could not record \(date) as "
                + "finalized: \(error). Do not sync this date again; re-create "
                + "\(SyncStore.finalizedFolderName)/\(date) by hand (docs/REMOTE-CULL.md §7).")
        }
    }

    /// The host's policy, run by Finalize under the session lock and before any
    /// destination folder exists: refuse the session, or return the counts the
    /// response reports.
    private static func readiness(preparation: FinalizePreparation, cfg: PCConfig,
                                  date: String) throws -> (total: Int, keep: Int, reject: Int) {
        do {
            // The same photo set every other route serves (`SyncStore.sessionPhotos`):
            // the files on disk — orphan RAWs included — unioned with the
            // manifest's declarations, which may still add stems.
            let manifest = try SyncStore.manifest(cfg: cfg, date: date)
            // §7 declares every photo's files but deliberately never uploads
            // the RAW of a photo decided `reject` (the Mac keeps that original),
            // so waiting for that RAW would refuse this date forever. The
            // decisions come from the snapshot Finalize read under the session
            // lock (`preparation.session`), not from a second read.
            let rejected = Set((manifest?.photos ?? []).map(\.stem)
                .filter { preparation.session.get($0) == .reject })
            // §7: a date is finished arriving when every declared file is
            // `complete`, except that RAW. Moving a half-synced session would
            // archive a subset and delete the sidecar decisions for the rest.
            let arriving = try SyncStore.arrivingFiles(cfg: cfg, date: date, manifest: manifest,
                                                       skippingRAWsOf: rejected)
            guard arriving.isEmpty else {
                throw ServerFinalizeRefusal.stillArriving("\(arriving.count) file(s) still arriving "
                    + "for \(date); finish syncing first")
            }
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

    /// Checks the reject destinations the way Finalize checks the archive ones:
    /// under the session lock and before any move. `trash/` and `trash/<date>/`
    /// must be absent or real directories, and no reject name may already be
    /// taken. Nothing is created here, so a refusal leaves no destination behind
    /// (`docs/REMOTE-CULL.md` §8).
    func verifyDestinations(_ names: [String]) throws {
        var st = stat()
        if lstat(root.path, &st) != 0 {
            guard errno == ENOENT else { throw finalizePOSIX("inspect \(root.path)") }
            return
        }
        guard st.st_mode & S_IFMT == S_IFDIR else {
            throw FinalizeSafetyError("\(root.path) is not a real directory; refusing to move rejects "
                + "into it; nothing was moved")
        }
        let day: FinalizeDirectory?
        do {
            day = try FinalizeDirectory(root).openExistingChildDirectory(date)
        } catch {
            throw FinalizeSafetyError("\(root.path)/\(date) is not a real directory; refusing to move "
                + "rejects into it; nothing was moved")
        }
        guard let day else { return }
        let taken = Set(try day.entryNames().map { $0.uppercased() })
        guard let clash = names.first(where: { taken.contains($0.uppercased()) }) else { return }
        throw FinalizeSafetyError("\(day.url.path)/\(clash) already exists; nothing was moved",
                                  destinationTaken: true)
    }
}
