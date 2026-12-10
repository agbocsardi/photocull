import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct FinalizeStats: Sendable, Equatable {
    public var date: String
    public var keep: Int
    public var reject: Int
    public var undecided: Int
    public var keepRAW: Int
    public var rejectRAW: Int
    public init(date: String, keep: Int, reject: Int, undecided: Int, keepRAW: Int, rejectRAW: Int) {
        self.date = date; self.keep = keep; self.reject = reject
        self.undecided = undecided; self.keepRAW = keepRAW; self.rejectRAW = rejectRAW
    }
    public var total: Int { keep + reject + undecided }
}

public enum CropExportMode: String, Sendable, CaseIterable {
    case original, applyCrop
}

public struct FinalizeResult: Sendable, Equatable {
    public var sessions: Int
    public var archived: Int
    public var trashed: Int
    public var dumped: Int
    public var cropped: Int
    /// Keeper JPGs archived as their sidecar edit — a crop, tilt or rotation —
    /// instead of the original bytes. Only a keeper with a RAW takes this path:
    /// its original JPG goes to the trash and the RAW keeps those pixels
    /// (docs/CORE-SPEC.md §7).
    public var archivedEdits: Int
    /// Edited keepers whose render could not be produced or read: their
    /// original JPG was archived instead. Reported, never a Finalize failure.
    public var editFallbacks: Int
    public var dumpFolder: String
    public var retainedFolders: [String]
    /// `date` → source file name (as it was in the inbox) → the name the file
    /// was given in `archive/<date>/`. Finalize suffixes a name that collides
    /// with an older one (`IMG_0001_2.JPG`); the Mac's Immich render pass keys an
    /// edited keeper's render on this name, so an edit can never be matched to a
    /// different photo that shares its stem.
    public var archivedNames: [String: [String: String]]
    /// Dates `runMulti` finished, in run order.
    public var completedDates: [String] = []
    public init(sessions: Int, archived: Int, trashed: Int, dumped: Int, cropped: Int, dumpFolder: String,
                archivedEdits: Int = 0, editFallbacks: Int = 0,
                retainedFolders: [String] = [], archivedNames: [String: [String: String]] = [:]) {
        self.sessions = sessions; self.archived = archived; self.trashed = trashed
        self.dumped = dumped; self.cropped = cropped; self.dumpFolder = dumpFolder
        self.archivedEdits = archivedEdits; self.editFallbacks = editFallbacks
        self.retainedFolders = retainedFolders; self.archivedNames = archivedNames
    }
}

/// The session folder's Finalize lock, taken by a host *before* it claims the
/// session in the store and held until the row is settled (`finalized`,
/// `recovering` or `open` again). `Finalize.run` reuses it instead of taking
/// its own, so there is no window in which a session is `finalizing` while its
/// folder is unlocked; crash recovery takes the same lock before it decides a
/// `finalizing` row was abandoned (docs/ARCHITECTURE.md §2.4).
///
/// It is the same cooperative flock every Finalize takes, so it contends with
/// another process and with another open of the folder in this process alike.
public final class FinalizeSessionLock {
    let directory: FinalizeDirectory

    /// Throws `FinalizeSafetyError` with `lockContention` when another owner holds
    /// it, and a POSIX error (ENOENT for a missing folder) when it cannot be taken.
    public init(cfg: PCConfig, date: String) throws {
        directory = try FinalizeDirectory(Finalize.inboxFolder(cfg: cfg, date: date), lock: true)
    }

    /// Releases the lock now; deinit would too, but only once the last reference
    /// (including any a finished worker closure kept) is gone.
    public func release() { directory.releaseLock() }
}

public enum Finalize {
    public static func summary(cfg: PCConfig, date: String) throws -> FinalizeStats {
        try summarySnapshot(cfg: cfg, date: date).stats
    }

    package static func summarySnapshot(cfg: PCConfig, date: String) throws -> (stats: FinalizeStats, snapshot: FinalizeConsentSnapshot) {
        let input = try FinalizeDirectory(inboxFolder(cfg: cfg, date: date))
        let sidecar = try FinalizeSidecar.capture(input)
        let session = try sidecar.session()
        try input.verifyVisible()
        try sidecar.verify(input)
        return try summary(input: input, date: date, cfg: cfg, session: session)
    }

    /// The same baseline for a host whose store is authoritative
    /// (docs/ARCHITECTURE.md 2.4): the decisions, edits and the photo set come
    /// from the store, the file identities from the session folder as it is now.
    /// Nothing is written, and there is no sidecar to be stale.
    package static func summarySnapshot(cfg: PCConfig, date: String,
                                        session: Session) throws -> (stats: FinalizeStats, snapshot: FinalizeConsentSnapshot) {
        let input = try FinalizeDirectory(inboxFolder(cfg: cfg, date: date))
        try input.verifyVisible()
        return try summary(input: input, date: date, cfg: cfg, session: session)
    }

    private static func summary(input: FinalizeDirectory, date: String, cfg: PCConfig,
                                session: Session) throws -> (stats: FinalizeStats, snapshot: FinalizeConsentSnapshot) {
        let (pairs, orphans) = try FilePairs.scan(folder: input.url, jpgExts: cfg.jpgExtSet, rawExts: cfg.rawExtSet)
        let sources = pairs.flatMap { [$0.jpg] + ($0.raw.map { [$0] } ?? []) } + orphans
        let identities = try sources.reduce(into: [String: FinalizeIdentity]()) {
            $0[$1.lastPathComponent] = try input.readIdentity($1.lastPathComponent)
        }
        var keep = 0, reject = 0, undecided = 0, keepRAW = 0, rejectRAW = 0
        var decisions: [String: Decision] = [:]
        for pair in pairs {
            let d = session.get(pair.stem)
            decisions[pair.stem] = d
            switch d {
            case .keep: keep += 1; if pair.hasRAW { keepRAW += 1 }
            case .reject: reject += 1; if pair.hasRAW { rejectRAW += 1 }
            case .undecided: undecided += 1
            }
        }
        // A RAW-only photo is a photo too: count it, so the sheet's reject count
        // covers every file Finalize trashes.
        for raw in orphans {
            let s = stem(of: raw)
            guard decisions[s] == nil else { continue }
            let d = session.get(s)
            decisions[s] = d
            switch d {
            case .keep: keep += 1; keepRAW += 1
            case .reject: reject += 1; rejectRAW += 1
            case .undecided: undecided += 1
            }
        }
        let stats = FinalizeStats(date: date, keep: keep, reject: reject, undecided: undecided,
                                  keepRAW: keepRAW, rejectRAW: rejectRAW)
        let edits = decisions.keys.reduce(into: [String: FinalizeStemEdit]()) {
            $0[$1] = FinalizeStemEdit.effective(in: session, stem: $1)
        }
        let snapshot = FinalizeConsentSnapshot(date: date, decisions: decisions, fileIdentities: identities, edits: edits)
        return (stats, snapshot)
    }

    @discardableResult
    public static func run(cfg: PCConfig, date: String, dump: Bool,
                           cropMode: CropExportMode, dumpOverride: URL?) throws -> FinalizeResult {
        try run(cfg: cfg, date: date, dump: dump, cropMode: cropMode, dumpOverride: dumpOverride,
                hooks: FinalizeHooks())
    }

    package static func run(cfg: PCConfig, date: String, dump: Bool,
                            cropMode: CropExportMode, dumpOverride: URL?,
                            syntheticTrash: ((URL) throws -> Void)?) throws -> FinalizeResult {
        try run(cfg: cfg, date: date, dump: dump, cropMode: cropMode, dumpOverride: dumpOverride,
                hooks: FinalizeHooks(trash: syntheticTrash.map { handler in { url in try handler(url); return nil } }))
    }

    /// `session`, when given, is the culling state to act on: a host whose
    /// store is authoritative (docs/ARCHITECTURE.md §2.4) passes the state it
    /// read from `state.db` after claiming the session, and the folder's legacy
    /// `.photocull.json` is never read for it. Without one, the sidecar is the
    /// state (the stand-alone Core path).
    ///
    /// `lock`, when given, is the session lock the host took before claiming
    /// the session; the run uses it and leaves releasing it to the host, which
    /// holds it until the row is settled. Without one the run takes and
    /// releases its own.
    package static func run(cfg: PCConfig, date: String, dump: Bool,
                            cropMode: CropExportMode, dumpOverride: URL?,
                            hooks: FinalizeHooks, session provided: Session? = nil,
                            lock held: FinalizeSessionLock? = nil) throws -> FinalizeResult {
        // Foreground work assertion; this option still allows idle system sleep.
        #if canImport(Darwin)
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "PhotoCull finalize in progress")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        #endif
        let folder = try inboxFolder(cfg: cfg, date: date)
        if let held, held.directory.url.path != folder.path {
            throw FinalizeSafetyError("Session lock is for \(held.directory.url.path), not \(folder.path)")
        }
        let input = try held?.directory ?? FinalizeDirectory(folder, lock: true)
        // Finished OperationQueue closures may retain descriptors past return; ownership ends here, after drain.
        // A host's lock stays held until the host has settled the session row.
        defer { if held == nil { input.releaseLock() } }
        // Only ENOENT means no record. Dangling links, unreadable records and directories block retries.
        var st = stat()
        if fstatat(input.fd, FinalizeRecovery.name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            throw FinalizeSafetyError("Manual recovery required; inspect \(input.currentPath)/\(FinalizeRecovery.name)")
        }
        guard errno == ENOENT else { throw finalizePOSIX("inspect recovery record") }
        try input.verifyVisible()
        let leftovers = try input.entryNames()
            .filter { $0.hasPrefix(".photocull-claims-") }
        guard leftovers.isEmpty else {
            throw FinalizeSafetyError("Manual recovery required; retained claims in \(input.currentPath): \(leftovers.joined(separator: ", "))")
        }
        try input.verifyVisible()
        // Captured either way: its identity is still checked before every claim
        // and decides the emptied-folder cleanup, even when it is not the state.
        let sidecar = try FinalizeSidecar.capture(input)
        let session = try provided ?? sidecar.session()
        try input.verifyVisible()
        let (pairs, orphans) = try FilePairs.scan(folder: input.url, jpgExts: cfg.jpgExtSet, rawExts: cfg.rawExtSet)
        let sources = pairs.flatMap { [$0.jpg] + ($0.raw.map { [$0] } ?? []) } + orphans
        let identities = try sources.reduce(into: [String: FinalizeIdentity]()) {
            $0[$1.lastPathComponent] = try input.readIdentity($1.lastPathComponent)
        }
        // Keeper JPGs whose archive copy may be their edit, so a host can plan
        // the matching trash destinations before anything moves. Every keeper
        // with a RAW is listed, a superset of the ones this run replaces with
        // an edit, so the host's check never depends on reading the edits.
        let editedStems = Set(pairs.compactMap { pair -> String? in
            guard pair.raw != nil, session.get(pair.stem) != .reject else { return nil }
            return pair.stem
        })
        // Opt-in host policy, under the session lock and before any destination
        // exists: a host that refuses undecided photos, half-arrived sessions or
        // taken destination names aborts here with nothing moved.
        func rejectedOrphan(_ raw: URL) -> Bool {
            session.get(stem(of: raw)) == .reject
        }
        var preparation = FinalizePreparation(
            date: date,
            session: session,
            identities: identities,
            jpgPairs: pairs.map { ($0.stem, $0.jpg, $0.raw) },
            orphanRAWs: orphans.map { (stem(of: $0), $0) },
            stems: pairs.map(\.stem) + orphans.map(stem(of:)),
            rejectedNames: pairs.filter { session.get($0.stem) == .reject }
                .flatMap { [$0.jpg.lastPathComponent] + ($0.raw.map { [$0.lastPathComponent] } ?? []) }
                + orphans.filter(rejectedOrphan).map { $0.lastPathComponent },
            editedKeepers: pairs.filter { editedStems.contains($0.stem) }
                .map { FinalizeEditedKeeper(stem: $0.stem, jpg: $0.jpg.lastPathComponent) })
        try hooks.prepare?(preparation)
        try LibraryMode.requireDevContainment(cfg.paths.archive, "archive")
        try LibraryMode.requireDevContainment(dumpOverride?.path ?? cfg.paths.dump, "export")
        let archiveRootURL = canonical(URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.archive)))
        let dumpTarget = dumpOverride ?? URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.dump)).appendingPathComponent(date)
        let dumpRootURL = canonical(dumpTarget.deletingLastPathComponent())
        let dumpChildName = dumpTarget.lastPathComponent
        try FinalizeDirectory.basename(dumpChildName)
        let plannedArchiveURL = archiveRootURL.appendingPathComponent(date)
        let plannedDumpURL = dumpRootURL.appendingPathComponent(dumpChildName)
        try validateOutputs(input: input.url, outputs: dump ? [plannedArchiveURL, plannedDumpURL] : [plannedArchiveURL])
        let fm = FileManager.default
        if !fm.fileExists(atPath: archiveRootURL.path) {
            try fm.createDirectory(at: archiveRootURL, withIntermediateDirectories: true)
        }
        let archiveRoot = try FinalizeDirectory(archiveRootURL)
        let archive = try archiveRoot.ensureChildDirectory(date)
        let output: FinalizeDirectory?
        if dump {
            if !fm.fileExists(atPath: dumpRootURL.path) {
                try fm.createDirectory(at: dumpRootURL, withIntermediateDirectories: true)
            }
            let dumpRoot = try FinalizeDirectory(dumpRootURL)
            output = try dumpRoot.ensureChildDirectory(dumpChildName)
        } else {
            output = nil
        }
        let archiveURL = archive.url
        let dumpURL = output?.url ?? plannedDumpURL
        try validateOutputs(input: input.url, outputs: dump ? [archive.url, output!.url] : [archive.url])

        // Phase 1: one destination inventory and pair-consistent in-run reservations.
        var reservations = Set<String>(), inventoried = Set<String>()
        for dir in dump ? [archive, output!] : [archive] {
            if inventoried.insert(dir.url.path).inserted { reservations.formUnion(try destinationReservations(in: dir)) }
        }
        var plans: [Plan] = [], jobs: [ExportJob] = []
        for pair in pairs {
            let rejected = session.get(pair.stem) == .reject
            let pairEdit = rejected ? nil : edit(in: session, stem: pair.stem)
            var jpgDst: URL?, rawDst: URL?
            if !rejected, let raw = pair.raw {
                let destinations = try planPair(jpg: pair.jpg, raw: raw, in: archiveURL,
                                                reservations: &reservations, strict: hooks.strictDestinations)
                jpgDst = destinations.jpg; rawDst = destinations.raw
            } else if !rejected {
                jpgDst = try planDestination(for: pair.jpg, in: archiveURL, reservations: &reservations,
                                             strict: hooks.strictDestinations)
            }
            var dumpDst: URL?, dumpJob: Int?
            if !rejected, dump {
                let dst = try planDestination(for: pair.jpg, in: dumpURL, reservations: &reservations,
                                              strict: hooks.strictDestinations)
                if cropMode == .applyCrop, let pairEdit {
                    dumpJob = jobs.count
                    jobs.append(ExportJob(src: pair.jpg, dst: dst, crop: pairEdit.crop, tilt: pairEdit.tilt,
                                          turns: pairEdit.turns, target: .dump))
                } else { dumpDst = dst }
            }
            // An edited keeper is archived as the edit only where a RAW keeps
            // the original pixels.
            var editJob: Int?
            if !rejected, pair.raw != nil, let pairEdit {
                editJob = jobs.count
                jobs.append(ExportJob(src: pair.jpg, dst: jpgDst!, crop: pairEdit.crop, tilt: pairEdit.tilt,
                                      turns: pairEdit.turns, target: .edit))
            }
            plans.append(Plan(rejected: rejected, jpg: pair.jpg, raw: pair.raw, dumpDst: dumpDst,
                              dumpJob: dumpJob, jpgDst: jpgDst, rawDst: rawDst,
                              editedKeeper: pairEdit != nil && pair.raw != nil, editJob: editJob))
        }
        // Raw-only stems are archived unless decided `reject`, which goes to the
        // trash like any other reject. A nil destination marks a reject; it has
        // no archive name to reserve.
        var orphanPlans: [(raw: URL, dst: URL?)] = []
        for raw in orphans {
            var dst: URL?
            if !rejectedOrphan(raw) {
                dst = try planDestination(for: raw, in: archiveURL, reservations: &reservations,
                                          strict: hooks.strictDestinations)
            }
            orphanPlans.append((raw, dst))
        }
        // The archive name every source file will get, from the destinations
        // planned above: a colliding name is suffixed, so an Immich row staged
        // from the inbox name could point at a file the archive does not hold.
        var plannedNames: [String: String] = [:]
        for plan in plans {
            if let dst = plan.jpgDst { plannedNames[plan.jpg.lastPathComponent] = dst.lastPathComponent }
            if let raw = plan.raw, let dst = plan.rawDst {
                plannedNames[raw.lastPathComponent] = dst.lastPathComponent
            }
        }
        for (raw, dst) in orphanPlans {
            if let dst { plannedNames[raw.lastPathComponent] = dst.lastPathComponent }
        }
        preparation.plannedArchiveNames = plannedNames
        try hooks.beforeMoves?(preparation)
        let invocation = UUID().uuidString
        let claims = try input.privateDirectory(".photocull-claims-\(invocation)-")
        var record: FinalizeRecovery?
        // Never recursively clean claims. An empty-only attempt before a record exists is harmless.
        defer { if record == nil { try? input.removeEmptyChild(claims) } }
        // Dump exports stage in the dump folder; an archive edit stages in the
        // claims folder, so the bytes that replace the original never sit in the
        // archive before the exclusive rename.
        var exportDirectory: FinalizeDirectory?
        var editDirectory: FinalizeDirectory?
        defer {
            if let stage = exportDirectory {
                // Only export outputs belong to this cleanup, never claimed originals.
                for index in jobs.indices where jobs[index].target == .dump { try? stage.unlink(String(index)) }
                try? output?.removeEmptyChild(stage, requireVisible: false)
            }
            if let stage = editDirectory { emptyDirectory(stage, in: claims, requireVisible: false) }
        }
        if jobs.contains(where: { $0.target == .dump }) {
            let stage = try output!.privateDirectory(".photocull-stage-")
            exportDirectory = stage
            for index in jobs.indices where jobs[index].target == .dump {
                jobs[index].stage = stage.url.appendingPathComponent(String(index))
            }
        }
        if jobs.contains(where: { $0.target == .edit }) {
            let stage = try claims.privateDirectory(".photocull-edit-stage-")
            editDirectory = stage
            for index in jobs.indices where jobs[index].target == .edit {
                jobs[index].stage = stage.url.appendingPathComponent("edit-\(index)")
            }
        }
        try hooks.boundary?("planned", input.url)
        // Phase 2: fixed-width native workers; drain started jobs after failure.
        let outcomes = exportAllParallel(jobs: jobs, input: input, identities: identities, output: output,
                                         stage: exportDirectory, editStage: editDirectory, hooks: hooks)
        var recoveryPlans: [[String: Any]] = []
        for plan in plans {
            let dumpDestination: URL?
            if let i = plan.dumpJob { dumpDestination = jobs[i].dst } else { dumpDestination = plan.dumpDst }
            for (src, dst) in [(Optional(plan.jpg), plan.jpgDst), (plan.raw, plan.rawDst)] {
                guard let src else { continue }
                let action: String
                if plan.rejected { action = "native Trash" } else { action = "archive" }
                recoveryPlans.append(try recoveryPlan(src, claim: claims.url.appendingPathComponent(src.lastPathComponent),
                                                       destination: dst, dump: src == plan.jpg ? dumpDestination : nil,
                                                       action: action, identity: identities[src.lastPathComponent]!,
                                                       edited: src == plan.jpg && plan.archivesEdit(if: outcomes)))
            }
        }
        for (raw, dst) in orphanPlans {
            recoveryPlans.append(try recoveryPlan(raw, claim: claims.url.appendingPathComponent(raw.lastPathComponent),
                                                   destination: dst, dump: nil,
                                                   action: dst == nil ? "Trash" : "archive orphan",
                                                   identity: identities[raw.lastPathComponent]!))
        }
        try sidecar.verify(input); try archive.verifyVisible(); try output?.verifyVisible()
        do { record = try FinalizeRecovery(directory: input, claims: claims, invocation: invocation, plans: recoveryPlans) }
        catch { throw FinalizeSafetyError("Recovery preparation failed: \(error.localizedDescription); inspect \(input.currentPath)/\(FinalizeRecovery.name) and \(claims.currentPath). No source has been claimed.") }
        var archived = 0, trashed = 0, dumped = 0, cropped = 0, archivedEdits = 0, editFallbacks = 0
        var archivedNames: [String: String] = [:]
        var recordRemoved = false
        do {
            // Phase 3 is serial. A failing pair can retain a completed dump/JPG prefix.
            for plan in plans {
                // A dump that never ran reports the failure that stopped it, not
                // a placeholder; an edit that never ran is a fallback below.
                if let i = plan.dumpJob, let error = outcomes[i].error { throw error }
                try sidecar.verify(input)
                try claim([plan.jpg] + (plan.raw.map { [$0] } ?? []), input: input, claims: claims,
                          identities: identities, sidecar: sidecar, hooks: hooks)
                if plan.rejected {
                    for src in [plan.jpg] + (plan.raw.map { [$0] } ?? []) {
                        try hooks.boundary?(src == plan.jpg ? "rejectJPG" : "rejectRAW", claims.url.appendingPathComponent(src.lastPathComponent))
                        try verifyOwned(src, claims: claims, input: input, expected: identities[src.lastPathComponent]!)
                        let owned = claims.url.appendingPathComponent(src.lastPathComponent)
                        let destination: URL?
                        if let handler = hooks.trash { destination = try handler(owned) }
                        else { destination = try trash(owned) }
                        trashed += 1
                        try record!.completed(src, at: destination, action: "Trash")
                    }
                    continue
                }
                if let dst = plan.dumpDst {
                    try hooks.boundary?("dumpCopy", dst)
                    try copyClaimed(plan.jpg, to: output!, destination: dst, claims: claims,
                                    input: input, expected: identities[plan.jpg.lastPathComponent]!, hooks: hooks)
                    dumped += 1
                    try record!.completed(plan.jpg, at: dst, action: "dump copy")
                }
                if let i = plan.dumpJob {
                    try hooks.boundary?("editedPromotion", jobs[i].dst)
                    try verifyOwned(plan.jpg, claims: claims, input: input, expected: identities[plan.jpg.lastPathComponent]!)
                    try output!.verifyVisible(); try exportDirectory!.verifyVisible()
                    try exportDirectory!.move(String(i), to: output!, name: jobs[i].dst.lastPathComponent)
                    dumped += 1; cropped += 1
                    try record!.completed(plan.jpg, at: jobs[i].dst, action: "edited dump")
                }
                // The keeper JPG. An edited keeper with a RAW is archived as the
                // edit itself and its original goes to the trash: the RAW is the
                // only other copy of those pixels (docs/CORE-SPEC.md §7).
                let jpgDst = plan.jpgDst!, jpgIdentity = identities[plan.jpg.lastPathComponent]!
                var staged: (name: String, directory: FinalizeDirectory)?
                if let i = plan.editJob {
                    // A failed or never-started render falls back to the original
                    // JPG: one photo's render must not decide the fate of the
                    // others (review M1).
                    if outcomes[i].error == nil, !outcomes[i].notRun, let directory = editDirectory {
                        staged = ("edit-\(i)", directory)
                    } else if let error = outcomes[i].error {
                        hooks.log?("\(plan.jpg.lastPathComponent): keeping the original JPG: "
                            + "\(error.localizedDescription)")
                    }
                }
                if let staged {
                    try hooks.boundary?("archiveEdit", jpgDst)
                    try verifyOwned(plan.jpg, claims: claims, input: input, expected: jpgIdentity)
                    try archive.verifyVisible()
                    try promoteEditedJPEG(staged.name, in: staged.directory, to: archive, destination: jpgDst,
                                          modificationTime: jpgIdentity, hooks: hooks)
                    archived += 1; archivedEdits += 1
                    archivedNames[plan.jpg.lastPathComponent] = jpgDst.lastPathComponent
                    try record!.completed(plan.jpg, at: jpgDst, action: "archive edited")
                    try hooks.boundary?("editedOriginalTrash", claims.url.appendingPathComponent(plan.jpg.lastPathComponent))
                    try verifyOwned(plan.jpg, claims: claims, input: input, expected: jpgIdentity)
                    let owned = claims.url.appendingPathComponent(plan.jpg.lastPathComponent)
                    let destination: URL?
                    if let handler = hooks.trash { destination = try handler(owned) }
                    else { destination = try trash(owned) }
                    trashed += 1
                    try record!.completed(plan.jpg, at: destination, action: "edited keeper original to Trash")
                } else {
                    if plan.editedKeeper { editFallbacks += 1 }
                    try hooks.boundary?("archiveJPG", jpgDst)
                    try archiveClaimed(plan.jpg, to: archive, destination: jpgDst, claims: claims, input: input,
                                       expected: jpgIdentity, hooks: hooks)
                    archived += 1
                    archivedNames[plan.jpg.lastPathComponent] = jpgDst.lastPathComponent
                    try record!.completed(plan.jpg, at: jpgDst, action: "archive")
                }
                if let raw = plan.raw, let rawDst = plan.rawDst {
                    try hooks.boundary?("archiveRAW", rawDst)
                    try archiveClaimed(raw, to: archive, destination: rawDst, claims: claims, input: input,
                                       expected: identities[raw.lastPathComponent]!, hooks: hooks)
                    archived += 1
                    archivedNames[raw.lastPathComponent] = rawDst.lastPathComponent
                    try record!.completed(raw, at: rawDst, action: "archive")
                }
            }
            for (raw, dst) in orphanPlans {
                try sidecar.verify(input)
                try claim([raw], input: input, claims: claims, identities: identities, sidecar: sidecar, hooks: hooks)
                if let dst {
                    try hooks.boundary?("orphan", dst)
                    try archiveClaimed(raw, to: archive, destination: dst, claims: claims, input: input,
                                       expected: identities[raw.lastPathComponent]!, hooks: hooks)
                    archived += 1
                    archivedNames[raw.lastPathComponent] = dst.lastPathComponent
                    try record!.completed(raw, at: dst, action: "archive orphan")
                } else {
                    try hooks.boundary?("rejectRAW", claims.url.appendingPathComponent(raw.lastPathComponent))
                    try verifyOwned(raw, claims: claims, input: input, expected: identities[raw.lastPathComponent]!)
                    let owned = claims.url.appendingPathComponent(raw.lastPathComponent)
                    let destination: URL?
                    if let handler = hooks.trash { destination = try handler(owned) }
                    else { destination = try trash(owned) }
                    trashed += 1
                    try record!.completed(raw, at: destination, action: "Trash")
                }
            }
            try sidecar.verify(input)
            // Every photo has moved. A host records its durable finalized marker
            // here, before the session folder and its sidecar disappear (§7/§8).
            try hooks.allMoved?()
            try hooks.boundary?("recordRemoval", input.url.appendingPathComponent(FinalizeRecovery.name))
            // Finalize's own staging folder must be gone before the record and
            // the claims folder: otherwise a failed cleanup leaves a claims
            // folder pointing at a record this run already deleted (review L2).
            if let editDirectory { emptyDirectory(editDirectory, in: claims) }
            try record!.removeOwned()
            recordRemoved = true
            try input.removeEmptyChild(claims)
            let removed = cleanupSessionFolder(input, expected: sidecar.identity.map { .sidecar($0) } ?? .empty)
            return FinalizeResult(sessions: 1, archived: archived, trashed: trashed, dumped: dumped,
                                  cropped: cropped, dumpFolder: dumpURL.path,
                                  archivedEdits: archivedEdits, editFallbacks: editFallbacks,
                                  retainedFolders: removed ? [] : [input.currentPath],
                                  archivedNames: [date: archivedNames])
        } catch {
            // With the record gone, a leftover claims folder is Finalize's own
            // staging leftovers, not a half-moved photo: never send the owner to
            // a record that no longer exists.
            let where_ = recordRemoved
                ? "Every photo has moved and the recovery record is gone; \(claims.currentPath) holds only Finalize's own staging leftovers (safe to delete)."
                : "Manual inspect/repair: record \(record!.currentPath); claims \(claims.currentPath); archive \(archive.currentPath); dump \(output?.currentPath ?? "disabled"). Do not retry before inspecting these locations."
            throw FinalizeSafetyError("Finalize stopped: \(error.localizedDescription). Completed prefix may remain. \(where_)")
        }
    }

    private static func recoveryPlan(_ src: URL, claim: URL, destination: URL?, dump: URL?, action: String,
                                     identity: FinalizeIdentity, edited: Bool = false) throws -> [String: Any] {
        var plan: [String: Any] = ["original": src.path, "claim": claim.path,
                                   "archive": destination?.path ?? "", "dump": dump?.path ?? "",
                                   "action": action,
                                   "identity": try JSONSerialization.jsonObject(with: JSONEncoder().encode(identity))]
        if edited {
            // A plan, not an outcome: this run means to archive the render and
            // send the original to the trash. The progress journal says what
            // actually happened (`archive edited`, then `edited keeper original
            // to Trash`; a plain `archive` means the render was not used).
            plan["plannedEditedJPEG"] = true
            plan["plannedOriginalAfterArchive"] = "Trash"
        }
        return plan
    }

    /// The sidecar edit of one stem, or nil when it is the identity.
    private static func edit(in session: Session, stem: String) -> FinalizeStemEdit? {
        FinalizeStemEdit.effective(in: session, stem: stem)
    }

    /// Keeps the original's modification time on its rendered replacement, so
    /// the archive's stamps and ETags still describe the capture. The staged
    /// file's own access time is handed back unchanged: reading a photo must not
    /// restamp it, and `UTIME_OMIT` is not portable to the Linux toolchain.
    private static func setModificationTime(_ identity: FinalizeIdentity, on url: URL) throws {
        var current = stat()
        guard lstat(url.path, &current) == 0 else {
            throw finalizePOSIX("inspect \(url.lastPathComponent) to set its modification time")
        }
        #if canImport(Darwin)
        let access = current.st_atimespec
        #else
        let access = current.st_atim
        #endif
        var times = [access,
                     timespec(tv_sec: time_t(truncatingIfNeeded: identity.seconds),
                              tv_nsec: Int(truncatingIfNeeded: identity.nanos))]
        guard utimensat(AT_FDCWD, url.path, &times, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw finalizePOSIX("apply the original's modification time to \(url.lastPathComponent)")
        }
    }

    /// Copies a regular, non-symlink file into its own staging area.
    private static func copyRegularFile(_ source: URL, to destination: URL) throws {
        var st = stat()
        guard lstat(source.path, &st) == 0 else { throw finalizePOSIX("inspect \(source.path)") }
        guard st.st_mode & S_IFMT == S_IFREG else { throw FinalizeSafetyError("Not a regular file: \(source.path)") }
        let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw finalizePOSIX("open \(source.path)") }
        defer { close(input) }
        var opened = stat()
        guard fstat(input, &opened) == 0,
              opened.st_mode & S_IFMT == S_IFREG,
              FinalizeIdentity(st).sameObject(FinalizeIdentity(opened)) else {
            throw FinalizeSafetyError("Source changed or not a regular file: \(source.path)")
        }
        let output = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw finalizePOSIX("create \(destination.path)") }
        var complete = false
        defer {
            close(output)
            if !complete { _ = unlink(destination.path) }
        }
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let n = read(input, &buffer, buffer.count)
            if n < 0 { if errno == EINTR { continue }; throw finalizePOSIX("read \(source.path)") }
            if n == 0 { break }
            try buffer.withUnsafeBytes { raw in
                try PosixIO.writeAll(fd: output, bytes: UnsafeRawBufferPointer(rebasing: raw.prefix(n)), action: destination.path)
            }
        }
        try PosixIO.fsyncFD(output, action: destination.path)
        complete = true
    }

    /// Archives a staged edited JPEG under the original JPG's name. Same volume:
    /// one exclusive rename, like every other archive move. Cross volume: a
    /// private copy on the archive's volume, then the exclusive rename, then the
    /// stage is dropped. The destination is never replaced either way.
    private static func promoteEditedJPEG(_ name: String, in stage: FinalizeDirectory, to archive: FinalizeDirectory,
                                          destination: URL, modificationTime: FinalizeIdentity,
                                          hooks: FinalizeHooks) throws {
        try setModificationTime(modificationTime, on: stage.url.appendingPathComponent(name))
        do {
            try stage.move(name, to: archive, name: destination.lastPathComponent)
            try PosixIO.fsyncFD(archive.fd, action: "archive directory \(archive.currentPath)")
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(EXDEV) {
            let copy = try archive.privateDirectory(".photocull-stage-")
            defer { try? copy.unlink("copy"); try? archive.removeEmptyChild(copy, requireVisible: false) }
            try hooks.boundary?("archiveEditCopy", destination)
            try copyRegularFile(stage.url.appendingPathComponent(name),
                                to: copy.url.appendingPathComponent("copy"))
            try setModificationTime(modificationTime, on: copy.url.appendingPathComponent("copy"))
            try copy.verifyVisible(); try archive.verifyVisible()
            try copy.move("copy", to: archive, name: destination.lastPathComponent)
            try PosixIO.fsyncFD(archive.fd, action: "archive directory \(archive.currentPath)")
            try stage.unlink(name)
        }
    }

    /// Unlinks every entry of Finalize's own staging folder, then the folder.
    private static func emptyDirectory(_ directory: FinalizeDirectory, in parent: FinalizeDirectory,
                                       requireVisible: Bool = true) {
        if let names = try? directory.entryNames() {
            for name in names { try? directory.unlink(name) }
        }
        try? parent.removeEmptyChild(directory, requireVisible: requireVisible)
    }

    private static func claim(_ sources: [URL], input: FinalizeDirectory, claims: FinalizeDirectory,
                              identities: [String: FinalizeIdentity], sidecar: FinalizeSidecar, hooks: FinalizeHooks) throws {
        var moved: [String] = []
        do {
            for src in sources {
                try hooks.boundary?("beforeClaim", src)
                try sidecar.verify(input); try claims.verifyVisible()
                try input.move(src.lastPathComponent, to: claims, name: src.lastPathComponent)
                moved.append(src.lastPathComponent)
            }
            // Both members must be claimed AND match the plan before either has effects.
            for src in sources { try claims.verify(src.lastPathComponent, identities[src.lastPathComponent]!) }
            try hooks.boundary?("claimed", claims.url)
            try sidecar.verify(input)
        } catch {
            // Restore every claimed object without overwriting an externally recreated source name.
            var retained: [String] = []
            for name in moved.reversed() {
                do { try claims.move(name, to: input, name: name) }
                catch { retained.append("\(claims.currentPath)/\(name)") }
            }
            throw FinalizeSafetyError("Claim failed: \(error.localizedDescription); retained claims: \(retained.joined(separator: ", "))")
        }
    }

    private static func verifyOwned(_ src: URL, claims: FinalizeDirectory, input: FinalizeDirectory,
                                    expected: FinalizeIdentity) throws {
        try input.verifyVisible(); try claims.verifyVisible()
        try claims.verify(src.lastPathComponent, expected)
    }
    private static func copyClaimed(_ src: URL, to output: FinalizeDirectory, destination: URL,
                                    claims: FinalizeDirectory, input: FinalizeDirectory,
                                    expected: FinalizeIdentity, hooks: FinalizeHooks) throws {
        try verifyOwned(src, claims: claims, input: input, expected: expected); try output.verifyVisible()
        let stage = try output.privateDirectory(".photocull-stage-")
        defer { try? stage.unlink("copy"); try? output.removeEmptyChild(stage, requireVisible: false) }
        try hooks.boundary?("copy", stage.url.appendingPathComponent("copy"))
        try verifyOwned(src, claims: claims, input: input, expected: expected)
        try output.verifyVisible(); try stage.verifyVisible()
        try copyRegularFile(claims.url.appendingPathComponent(src.lastPathComponent),
                            to: stage.url.appendingPathComponent("copy"))
        try setModificationTime(expected, on: stage.url.appendingPathComponent("copy"))
        try verifyOwned(src, claims: claims, input: input, expected: expected)
        let copied = try stage.readIdentity("copy")
        guard copied.size == expected.size else { throw FinalizeSafetyError("Incomplete claimed copy") }
        try hooks.boundary?("copyPromotion", destination)
        try verifyOwned(src, claims: claims, input: input, expected: expected)
        try stage.verifyVisible(); try output.verifyVisible()
        try stage.move("copy", to: output, name: destination.lastPathComponent)
        try PosixIO.fsyncFD(output.fd, action: "output directory \(output.currentPath)")
    }
    private static func archiveClaimed(_ src: URL, to output: FinalizeDirectory, destination: URL,
                                       claims: FinalizeDirectory, input: FinalizeDirectory,
                                       expected: FinalizeIdentity, hooks: FinalizeHooks) throws {
        try verifyOwned(src, claims: claims, input: input, expected: expected); try output.verifyVisible()
        do {
            try hooks.boundary?("archiveMove", destination)
            try claims.move(src.lastPathComponent, to: output, name: destination.lastPathComponent)
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(EXDEV) {
            // Cross-volume archive: promote a private destination-volume copy before unlinking ownership.
            try copyClaimed(src, to: output, destination: destination, claims: claims, input: input,
                            expected: expected, hooks: hooks)
            try hooks.boundary?("archiveUnlink", claims.url.appendingPathComponent(src.lastPathComponent))
            try verifyOwned(src, claims: claims, input: input, expected: expected)
            try claims.unlink(src.lastPathComponent)
        }
    }

    @discardableResult package static func cleanupSessionFolder(_ folder: URL) -> Bool {
        guard let pinned = try? FinalizeDirectory(folder, lock: true),
              let contents = cleanupContents(pinned) else { return false }
        return cleanupSessionFolder(pinned, expected: contents)
    }
    @discardableResult package static func removeEmptyDirectory(_ folder: URL) -> Bool { rmdir(folder.path) == 0 }

    private enum CleanupContents: Equatable {
        case empty, sidecar(FinalizeIdentity)
    }

    private static func singleLinkSidecar(_ input: FinalizeDirectory) -> FinalizeIdentity? {
        var st = stat()
        guard fstatat(input.fd, Session.fileName, &st, AT_SYMLINK_NOFOLLOW) == 0,
              st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else { return nil }
        return FinalizeIdentity(st)
    }

    private static func cleanupContents(_ input: FinalizeDirectory) -> CleanupContents? {
        guard let names = try? input.entryNames() else { return nil }
        if names.isEmpty { return .empty }
        guard names == [Session.fileName] else { return nil }
        return singleLinkSidecar(input).map { .sidecar($0) }
    }

    /// Best effort under the session lock. A late arrival can stop rmdir even
    /// after the sidecar was unlinked. No recursive deletion or rollback.
    private static func cleanupSessionFolder(_ input: FinalizeDirectory, expected: CleanupContents) -> Bool {
        guard let parent = try? FinalizeDirectory(input.url.deletingLastPathComponent()) else { return false }
        let name = input.url.lastPathComponent
        func stillVisible() -> Bool {
            guard (try? parent.verifyVisible()) != nil,
                  let actual = try? parent.readIdentity(name, regular: false) else { return false }
            return input.identity.sameObject(actual)
        }
        guard stillVisible(), cleanupContents(input) == expected, stillVisible() else { return false }
        if case .sidecar(let identity) = expected {
            guard singleLinkSidecar(input) == identity, unlinkat(input.fd, Session.fileName, 0) == 0 else { return false }
        }
        return stillVisible() && unlinkat(parent.fd, name, AT_REMOVEDIR) == 0
    }

    package struct EmptySession: Sendable {
        package var date: String { folder.lastPathComponent }
        fileprivate let folder: URL
        fileprivate let directory: FinalizeIdentity
        fileprivate let sidecar: FinalizeIdentity
    }

    /// Capture the objects being offered so confirmation cannot delete a replacement.
    package static func emptySessions(cfg: PCConfig, dates: [String]) -> [EmptySession] {
        dates.compactMap { date in
            guard let folder = try? inboxFolder(cfg: cfg, date: date),
                  let input = try? FinalizeDirectory(folder, lock: true),
                  case .sidecar(let sidecar)? = cleanupContents(input),
                  (try? input.verifyVisible()) != nil else { return nil }
            return EmptySession(folder: folder, directory: input.identity, sidecar: sidecar)
        }
    }

    package static func removeEmptySessions(_ candidates: [EmptySession]) -> [String] {
        candidates.compactMap { candidate in
            guard let input = try? FinalizeDirectory(candidate.folder, lock: true),
                  input.identity.sameObject(candidate.directory),
                  cleanupSessionFolder(input, expected: .sidecar(candidate.sidecar)) else { return nil }
            return candidate.date
        }
    }

    @discardableResult
    public static func runMulti(cfg: PCConfig, dates: [String], dump: Bool, cropMode: CropExportMode) throws -> FinalizeResult {
        try runMulti(cfg: cfg, dates: dates, dump: dump, cropMode: cropMode, hooks: FinalizeHooks())
    }

    package static func runMulti(cfg: PCConfig, dates: [String], dump: Bool, cropMode: CropExportMode,
                                 hooks: FinalizeHooks) throws -> FinalizeResult {
        let (total, error) = try runMultiPartial(cfg: cfg, dates: dates, dump: dump, cropMode: cropMode, hooks: hooks)
        if let error { throw error }
        return total
    }

    /// Like `runMulti`, but a failure after some dates finished returns those
    /// dates' totals (with `completedDates`) next to the error, so a caller can
    /// still hand completed sessions to their post-Finalize work.
    /// `sessions` maps a date to the state `run` acts on for it (see `run`);
    /// a date without one reads its sidecar.
    package static func runMultiPartial(cfg: PCConfig, dates: [String], dump: Bool, cropMode: CropExportMode,
                                        hooks: FinalizeHooks, sessions: [String: Session] = [:]) throws
        -> (result: FinalizeResult, error: Error?) {
        var total = FinalizeResult(sessions: 0, archived: 0, trashed: 0, dumped: 0, cropped: 0, dumpFolder: "")
        guard !dates.isEmpty else { return (total, nil) }
        for date in dates { try FinalizeDirectory.basename(date) }
        let folder = URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.dump)).appendingPathComponent(dumpFolderName(dates: dates))
        total.dumpFolder = folder.path
        for date in dates {
            let result: FinalizeResult
            do {
                result = try run(cfg: cfg, date: date, dump: dump, cropMode: cropMode, dumpOverride: dump ? folder : nil,
                                 hooks: hooks, session: sessions[date])
            } catch {
                return (total, error)
            }
            total.sessions += result.sessions; total.archived += result.archived; total.trashed += result.trashed
            total.dumped += result.dumped; total.cropped += result.cropped; total.retainedFolders += result.retainedFolders
            total.archivedEdits += result.archivedEdits; total.editFallbacks += result.editFallbacks
            total.archivedNames.merge(result.archivedNames) { _, new in new }
            total.completedDates.append(date)
        }
        return (total, nil)
    }
    /// The export folder a multi-session run writes to: one date's name, or
    /// "first to last". Shared with the Mac's finalize, which names the folder
    /// before it runs each session (`LocalLibraryClient.finalize`).
    package static func dumpFolderName(dates: [String]) -> String {
        let sorted = dates.sorted()
        guard let first = sorted.first else { return "" }
        return sorted.count > 1 ? first + " to " + sorted.last! : first
    }
    @discardableResult static func trash(_ url: URL) throws -> URL? {
        #if canImport(Darwin)
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return result as URL?
        #else
        // No platform Trash here. Never substitute a plain delete for it; the
        // server's own trash folder is a later task.
        throw FinalizeSafetyError("Finalize to Trash is unsupported on this platform")
        #endif
    }
    static func inboxFolder(cfg: PCConfig, date: String) throws -> URL {
        try FinalizeDirectory.basename(date)
        try LibraryMode.requireDevContainment(cfg.paths.inbox, "inbox")
        // Root aliases are permitted; the date component itself must never be a symlink.
        return canonical(URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.inbox))).appendingPathComponent(date)
    }
    private static func canonical(_ url: URL) -> URL {
        // Preserve native canonical /private/tmp spelling; Foundation standardization aliases it to /tmp.
        var ancestor = url, suffix: [String] = []
        while ancestor.path != "/" {
            var st = stat()
            if lstat(ancestor.path, &st) == 0 { break }
            guard errno == ENOENT else { return url }
            suffix.insert(ancestor.lastPathComponent, at: 0)
            ancestor = ancestor.deletingLastPathComponent()
        }
        guard let resolved = realpath(ancestor.path, nil) else { return url }
        defer { free(resolved) }
        return suffix.reduce(URL(fileURLWithPath: String(cString: resolved))) { $0.appendingPathComponent($1) }
    }
    private static func validateOutputs(input: URL, outputs: [URL]) throws {
        let src = canonical(input).path
        for output in outputs {
            let dst = canonical(output).path
            if src == dst || dst.hasPrefix(src + "/") || src.hasPrefix(dst + "/") {
                throw FinalizeSafetyError("Output folder overlaps input: \(output.path)")
            }
        }
    }
    private struct Plan {
        let rejected: Bool
        let jpg: URL, raw: URL?
        let dumpDst: URL?
        let dumpJob: Int?
        let jpgDst: URL?, rawDst: URL?
        /// A non-identity crop/tilt/rotation on a keeper whose RAW keeps the
        /// original pixels (docs/CORE-SPEC.md §7).
        let editedKeeper: Bool
        /// This run renders the edit (`ImagePipeline.export`).
        let editJob: Int?
        /// Whether this run means to archive a render instead of the original:
        /// a render job that finished. A render job that failed or never ran
        /// keeps the original, and the recovery record then plans no trash move
        /// for it (review M2).
        func archivesEdit(if outcomes: [ExportOutcome]) -> Bool {
            // A render job exists only for an edited RAW-backed keeper.
            if let editJob { return outcomes[editJob].error == nil && !outcomes[editJob].notRun }
            return false
        }
    }
    private struct ExportJob: Sendable {
        let src: URL, dst: URL
        var stage: URL?
        let crop: CropRect?
        let tilt: Double
        let turns: Int
        let target: Target
        enum Target: Sendable, Equatable {
            /// A `.applyCrop` dump export (fatal on failure, as always).
            case dump
            /// The archive copy of an edited keeper (falls back to the original).
            case edit
        }
    }
    private struct ExportOutcome {
        /// The job's own error; nil when it succeeded or never ran.
        let error: Error?
        /// The job never started: a fatal failure stopped admission. A dump job
        /// then throws the error that stopped it; an edit job falls back to the
        /// original like any other failed render, counted in `editFallbacks`.
        let notRun: Bool
    }
    /// Runs export jobs on a fixed set of native workers.
    ///
    /// A `.dump` failure is fatal: it stops admitting new jobs, because a dump
    /// is the owner's copy and a half-written dump run that reports success
    /// would be worse than stopping. An `.edit` failure is not — the archive's
    /// JPG has a fallback (the original), so one failed render must neither
    /// stop the other edits nor stop any dump (review M1).
    private final class ExportWork: @unchecked Sendable {
        private let lock = NSLock()
        private let fatal: [Bool]
        private var next = 0
        private var errors: [Int: Error] = [:]
        private var completed = Set<Int>()
        init(fatal: [Bool]) { self.fatal = fatal }
        func admit(count: Int) -> Int? {
            lock.lock(); defer { lock.unlock() }
            let stopped = errors.contains { fatal[$0.key] }
            guard !stopped, next < count else { return nil }
            let index = next; next += 1; return index
        }
        func finish(_ index: Int, error: Error?) {
            lock.lock(); defer { lock.unlock() }
            completed.insert(index)
            if let error { errors[index] = error }
        }
        func outcomes(count: Int) -> [ExportOutcome] {
            lock.lock(); defer { lock.unlock() }
            // The error that stopped admission, so a dump job that never ran
            // reports the failure that caused it rather than a placeholder.
            let stopping = errors.filter { fatal[$0.key] }.keys.min().flatMap { errors[$0] }
            return (0..<count).map { index in
                if let error = errors[index] { return ExportOutcome(error: error, notRun: false) }
                if completed.contains(index) { return ExportOutcome(error: nil, notRun: false) }
                return ExportOutcome(error: fatal[index] ? stopping : nil, notRun: true)
            }
        }
    }
    private static func exportAllParallel(jobs: [ExportJob], input: FinalizeDirectory,
                                          identities: [String: FinalizeIdentity], output: FinalizeDirectory?,
                                          stage: FinalizeDirectory?, editStage: FinalizeDirectory?,
                                          hooks: FinalizeHooks) -> [ExportOutcome] {
        guard !jobs.isEmpty else { return [] }
        let work = ExportWork(fatal: jobs.map { $0.target == .dump }), queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        let width = max(1, min(2, ProcessInfo.processInfo.activeProcessorCount))
        queue.maxConcurrentOperationCount = width
        // Only width worker operations exist; pending native jobs stop being admitted on observed failure.
        for _ in 0..<width {
            queue.addOperation {
                while let index = work.admit(count: jobs.count) {
                    let job = jobs[index]
                    let exportBody = {
                        try hooks.boundary?("export", job.src)
                        try input.verifyVisible()
                        switch job.target {
                        case .dump: try output?.verifyVisible(); try stage?.verifyVisible()
                        // A separate seam for the archive copy: an edit failure
                        // is not fatal, so a check (and a host) can inject one
                        // without also failing the dump of the same photo.
                        case .edit: try editStage?.verifyVisible(); try hooks.boundary?("editExport", job.src)
                        }
                        try input.verify(job.src.lastPathComponent, identities[job.src.lastPathComponent]!)
                        try ImagePipeline.export(src: job.src, crop: job.crop, to: job.stage!,
                                                 tilt: job.tilt, quarterTurns: job.turns,
                                                 requireMetadata: job.target == .edit)
                        try hooks.boundary?("exported", job.src)
                        try input.verifyVisible(); try input.verify(job.src.lastPathComponent, identities[job.src.lastPathComponent]!)
                    }
                    do {
                        #if canImport(Darwin)
                        try autoreleasepool { try exportBody() }
                        #else
                        try exportBody()
                        #endif
                        work.finish(index, error: nil)
                    } catch {
                        work.finish(index, error: error)
                        try? hooks.boundary?("exportFailed", job.src)
                    }
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return work.outcomes(count: jobs.count)
    }

    private static func reservationKey(for url: URL) -> String {
        url.deletingLastPathComponent().standardizedFileURL.path + "/" + url.lastPathComponent.uppercased()
    }
    /// The session's key for a file: its extension-less name, uppercased.
    private static func stem(of url: URL) -> String {
        url.deletingPathExtension().lastPathComponent.uppercased()
    }
    private static func destinationReservations(in dir: FinalizeDirectory) throws -> Set<String> {
        Set(try dir.entryNames().map { reservationKey(for: dir.url.appendingPathComponent($0)) })
    }
    /// Plans one destination. With `strict` (opt-in, server hosts) a name that
    /// is already in the inventory is refused instead of suffixed.
    private static func planDestination(for src: URL, in dir: URL, reservations: inout Set<String>,
                                        strict: Bool) throws -> URL {
        guard strict else { return reserveDestination(for: src, in: dir, reservations: &reservations) }
        let candidate = named(src, in: dir, suffix: 1)
        guard !reservations.contains(reservationKey(for: candidate)) else {
            throw FinalizeSafetyError("\(candidate.path) already exists; nothing was moved",
                                      destinationTaken: true)
        }
        reservations.insert(reservationKey(for: candidate))
        return candidate
    }
    private static func planPair(jpg: URL, raw: URL, in dir: URL, reservations: inout Set<String>,
                                 strict: Bool) throws -> (jpg: URL, raw: URL) {
        guard strict else { return reservePair(jpg: jpg, raw: raw, in: dir, reservations: &reservations) }
        let jpgDst = named(jpg, in: dir, suffix: 1), rawDst = named(raw, in: dir, suffix: 1)
        let jpgKey = reservationKey(for: jpgDst), rawKey = reservationKey(for: rawDst)
        guard !reservations.contains(jpgKey), !reservations.contains(rawKey) else {
            throw FinalizeSafetyError("\(dir.path)/\(jpgDst.lastPathComponent) already exists; "
                + "nothing was moved", destinationTaken: true)
        }
        reservations.insert(jpgKey); reservations.insert(rawKey)
        return (jpgDst, rawDst)
    }
    private static func reserveDestination(for src: URL, in dir: URL, reservations: inout Set<String>) -> URL {
        var suffix = 1
        while true {
            let candidate = named(src, in: dir, suffix: suffix)
            if reservations.insert(reservationKey(for: candidate)).inserted { return candidate }
            suffix += 1
        }
    }
    private static func named(_ src: URL, in dir: URL, suffix: Int) -> URL {
        let ext = src.pathExtension, base = src.lastPathComponent
        let stem = ext.isEmpty ? base : String(base.dropLast(ext.count + 1))
        return dir.appendingPathComponent(suffix == 1 ? base : (ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)"))
    }
    private static func reservePair(jpg: URL, raw: URL, in dir: URL, reservations: inout Set<String>) -> (jpg: URL, raw: URL) {
        var suffix = 1
        while true {
            let jpgDst = named(jpg, in: dir, suffix: suffix), rawDst = named(raw, in: dir, suffix: suffix)
            let jpgKey = reservationKey(for: jpgDst), rawKey = reservationKey(for: rawDst)
            if !reservations.contains(jpgKey), !reservations.contains(rawKey) {
                reservations.insert(jpgKey); reservations.insert(rawKey); return (jpgDst, rawDst)
            }
            suffix += 1
        }
    }
    static func collisionFreeDestination(for src: URL, in dir: URL) -> URL {
        var reservations = (try? FinalizeDirectory(dir)).flatMap { try? destinationReservations(in: $0) } ?? []
        return reserveDestination(for: src, in: dir, reservations: &reservations)
    }
}
