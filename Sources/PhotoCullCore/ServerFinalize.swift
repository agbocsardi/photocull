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
// `<parent of inbox>/trash/<date>/` folder and archives keepers byte for byte,
// except the JPG of a keeper whose stored Mac-rendered edit it can verify (§8).
// Everything else is the Mac's own code: the session lock, the claims directory,
// the recovery record and progress journal, exclusive renames that never replace
// a file, and the emptied-session cleanup.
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

    /// Finalize one session where it lives. Throws `ServerFinalizeRefusal` for the
    /// refusals the API reports as 409; anything else is a failure.
    ///
    /// `log` reports the decisions that are not errors but leave a photo as it
    /// was — today, an edited keeper whose stored render is unreadable or stale
    /// (or a keeper the session rotates with no render at all) keeps its
    /// original JPG — and the opposite: a keeper archived as its stored render
    /// although this host's session shows no edit at all, i.e. a cleared edit
    /// whose withdraw has not arrived yet (docs/REMOTE-CULL.md §8).
    public static func run(cfg: PCConfig, date: String,
                           log: @escaping (String) -> Void = { _ in }) throws -> ServerFinalizeResult {
        try FinalizeDirectory.basename(date)
        let mover = TrashMover(root: try trashRoot(cfg: cfg), date: date)
        // Filled by the in-lock policy check below; a finalize that moves
        // anything has passed it.
        var counted: (total: Int, keep: Int, reject: Int)?
        // The stored renders this host may archive in place of an original JPG,
        // decided under the lock and before any destination exists.
        var renders: [String: URL] = [:]
        let hooks = FinalizeHooks(
            trash: { try mover.move($0) },
            prepare: { preparation in
                counted = try readiness(preparation: preparation, cfg: cfg, date: date)
                renders = usableRenders(preparation: preparation, cfg: cfg, date: date, log: log)
                // The trash side is a destination set too: a symlinked trash
                // folder or a taken reject name is refused here, under the lock
                // and before anything moves, instead of failing the move phase
                // with photos already parked in the claims folder. An edited
                // keeper's original JPG joins that set when its render is used.
                var names = preparation.rejectedNames
                names += preparation.editedKeepers.filter { renders[$0.stem] != nil }.map(\.jpg)
                try mover.verifyDestinations(names)
            },
            strictDestinations: true,
            allMoved: { try recordFinalized(cfg: cfg, date: date) },
            rejectOrphanRAWs: true,
            // Edits are derived data: nil keeps the original JPG and never
            // fails the move phase.
            archiveEdit: { stem in renders[stem.uppercased()] },
            log: { message in log("\(date): \(message)") })
        let result: FinalizeResult
        do {
            // No dump: exports need ImageIO. Keepers keep their own bytes,
            // except an edited keeper whose Mac-rendered edit is stored here.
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
        return ServerFinalizeResult(total: counted.total, keep: counted.keep,
                                    reject: counted.reject,
                                    retainedFolders: result.retainedFolders)
    }

    /// Under the session lock and before any destination exists: for each keeper
    /// whose archive JPG could be its edit, the stored render if it can be
    /// trusted. Anything unusable is logged and its stem is left out, so Finalize
    /// archives the original JPG (docs/REMOTE-CULL.md §8). A render the Mac never
    /// sent for a photo this host sees no rotation for cannot be told from an
    /// unedited photo — crop and tilt never leave the Mac (§7) — so it is silent.
    private static func usableRenders(preparation: FinalizePreparation, cfg: PCConfig,
                                      date: String, log: (String) -> Void) -> [String: URL] {
        // Only the stored renders can replace an original: iterate them, not the
        // candidates, so a date with no edits logs nothing at all.
        let candidateByName = Dictionary(preparation.editedKeepers.map { ($0.stem, $0.jpg) },
                                         uniquingKeysWith: { first, _ in first })
        let stored: [SyncStore.SyncEdit]
        do {
            stored = try SyncStore.edits(cfg: cfg, date: date)
        } catch {
            log("\(date): keeping every original JPG: cannot read "
                + "\(SyncStore.editsFolderName)/\(date)/ (\(error))")
            return [:]
        }
        var usable: [String: URL] = [:]
        for edit in stored {
            guard let jpg = candidateByName[edit.stem] else { continue }
            let rotation = preparation.session.quarterTurns(for: edit.stem)
            switch SyncStore.editedKeeperRender(cfg: cfg, date: date, stem: edit.stem,
                                                rotation: rotation) {
            case .usable(let url):
                usable[edit.stem] = url
            case .unusable(let issue):
                log("\(date): keeping the original \(jpg): \(issue)")
            }
        }
        // A rotation is the one edit this host knows about: a keeper it sees
        // rotated must not be archived unturned without an edit, so say why.
        for keeper in preparation.editedKeepers
        where usable[keeper.stem] == nil && preparation.session.quarterTurns(for: keeper.stem) != 0 {
            log("\(date): keeping the original \(keeper.jpg): it is rotated but has no usable "
                + "rendered edit in \(SyncStore.editsFolderName)/\(date)/")
        }
        return usable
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
        let taken = Set(try FileManager.default.contentsOfDirectory(atPath: day.url.path).map { $0.uppercased() })
        guard let clash = names.first(where: { taken.contains($0.uppercased()) }) else { return }
        throw FinalizeSafetyError("\(day.url.path)/\(clash) already exists; nothing was moved",
                                  destinationTaken: true)
    }
}
