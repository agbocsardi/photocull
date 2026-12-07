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
// Finalize moves the originals, while the inbox sidecar still exists, into a
// derived dot-folder outside the inbox, archive and dump:
//
//     Mac:    <parent of inbox>/.photocull-immich-renders/<date>/<STEM>-edit.jpg
//     Server: <parent of inbox>/.photocull-edits/<date>/<STEM>-edit.jpg
//
// The render is what reaches Immich as that photo's JPG, under the archived
// JPG's own name, so Immich gets one JPG per photo rather than a second edited
// one. A keeper with a RAW is archived as this same render (`CORE-SPEC.md` §7):
// the archive holds the edit, and the RAW its original pixels.
//
// Both dot-folders share the shape of `.photocull-previews/` and
// `.photocull-incoming/`: they are never seen by Library, Ingest or Finalize,
// and live in the already mode-gated library root, so a DEV run can only ever
// write inside the dev library. Nothing here touches the originals.

public enum ImmichEdits {
    /// `<parent of inbox>/.photocull-immich-renders`.
    public static let folderName = ".photocull-immich-renders"

    /// One keeper that needs a rendered copy.
    public struct Job: Sendable, Equatable {
        public var date: String
        /// UPPERCASED filename stem of the inbox file, the render's first name.
        public var stem: String
        /// The inbox JPG the edit was made on.
        public var source: URL
        /// `<cache>/<date>/<STEM>-edit.jpg`. `rekey` may rename it once
        /// Finalize has archived the source under a suffixed name.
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
        /// A render could not be given its archive name; it was dropped rather
        /// than left on a stem Finalize may have reused for another photo.
        case cannotName(String)

        public var errorDescription: String? {
            switch self {
            case .unsafePath(let detail): return "Immich edits: unsafe cache path — \(detail)"
            case .cannotName(let detail): return "Immich edits: could not name a render — \(detail)"
            }
        }
    }

    // MARK: - Cache location

    /// `<parent of inbox>/.photocull-immich-renders` — never inside the inbox.
    public static func root(cfg: PCConfig) throws -> URL {
        let inbox = PCConfig.expandHome(cfg.paths.inbox)
        guard inbox.utf8.first == UInt8(ascii: "/") else {
            throw EditError.unsafePath("inbox path is not absolute: \(cfg.paths.inbox)")
        }
        return URL(fileURLWithPath: inbox)
            .deletingLastPathComponent()
            .appendingPathComponent(folderName)
    }

    /// `<root>/<date>`. `date` must be a plain path component.
    public static func directory(cfg: PCConfig, date: String) throws -> URL {
        try FinalizeDirectory.basename(date)
        return try root(cfg: cfg).appendingPathComponent(date)
    }

    // MARK: - What to render

    /// The keep/undecided photos in one session whose sidecar edit is not the
    /// identity. The Mac rule treats `undecided` as a keeper, so only `reject`
    /// is excluded; a RAW-only stem has no decodable source and is skipped.
    ///
    /// `destinationFolder` defaults to this cache's date folder (the Mac's
    /// pre-Finalize renders, §10). The server's own Finalize passes its
    /// `.photocull-edits/<date>/` so the render lands where the hand-off reads
    /// and uploads from (§7/§8/§9).
    public static func plan(cfg: PCConfig, date: String,
                            destinationFolder: URL? = nil) throws -> [Job] {
        let folder = Library.inboxFolder(cfg: cfg, date: date)
        let session = try Session.load(folder: folder)
        let (pairs, _) = try FilePairs.scan(folder: folder, jpgExts: cfg.jpgExtSet, rawExts: cfg.rawExtSet)
        let cache = try destinationFolder ?? directory(cfg: cfg, date: date)
        return plan(session: session, jpgPairs: pairs.map { ($0.stem, $0.jpg) },
                    date: date, destinationFolder: cache)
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

    /// Plan directly from a session and scanned pairs already captured under a
    /// lock (used by server Finalize's `beforeMoves` hook so the rendered set
    /// describes the exact sidecar Finalize moves, never a racing re-read).
    public static func plan(session: Session, jpgPairs: [(stem: String, jpg: URL)], date: String,
                            destinationFolder: URL) -> [Job] {
        var jobs: [Job] = []
        for pair in jpgPairs where isEdited(session: session, stem: pair.stem) {
            let rawTilt = session.tilt(for: pair.stem)
            let clamped = rawTilt.isFinite ? min(max(rawTilt, -45), 45) : 0
            let tilt = abs(clamped) >= 0.05 ? clamped : 0
            jobs.append(Job(date: date, stem: pair.stem, source: pair.jpg,
                            destination: destinationFolder.appendingPathComponent(pair.stem + "-edit.jpg"),
                            crop: session.crop(for: pair.stem),
                            tilt: tilt,
                            quarterTurns: ((session.quarterTurns(for: pair.stem) % 4) + 4) % 4))
        }
        return jobs
    }

    // MARK: - Rendering

    /// Creates `<cache>/<date>`. Unless `keepingExisting`, renders from an
    /// earlier attempt are dropped first, so a re-finalized session never
    /// uploads a stale stem.
    ///
    /// `keepingExisting` is for a date still queued for an Immich retry: those
    /// renders belong to the session waiting to upload, and its retry may run at
    /// any moment, so nothing is wiped. Only the stems rendered now are replaced
    /// (each `render` replaces its own file atomically); renders of stems that
    /// are no longer in the inbox keep describing the queued session.
    public static func prepare(cfg: PCConfig, date: String, keepingExisting: Bool = false) throws {
        let cacheRoot = try ensureRoot(cfg: cfg)
        let folder = try cacheRoot.ensureChildDirectory(date)
        for name in try folder.entryNames() where isTemporary(name) || (!keepingExisting && isRender(name)) {
            _ = try? folder.unlink(name)
        }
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

    /// A private per-invocation staging folder `<cache>/<date>/.stage-<uuid>`
    /// for pre-Finalize renders. Dot entries are never scanned for upload, so
    /// a render made here cannot be sent by a retry pass of the same date
    /// before Finalize has confirmed the archive name it belongs to. `publish`
    /// moves the renders into the live folder and removes the stage.
    public static func stagingDirectory(cfg: PCConfig, date: String) throws -> URL {
        let cacheRoot = try ensureRoot(cfg: cfg)
        let folder = try cacheRoot.ensureChildDirectory(date)
        return try folder.privateDirectory(".stage-").url
    }

    /// Removes a staging folder made by `stagingDirectory` that has nothing to
    /// publish (every render failed, or the run stopped before Finalize).
    public static func discardStaging(_ stage: URL) {
        guard stage.lastPathComponent.hasPrefix(".stage-"),
              let live = try? FinalizeDirectory(stage.deletingLastPathComponent()) else { return }
        try? removeTree(stage.lastPathComponent, in: live, depth: 1)
    }

    /// Publishes renders staged by `stagingDirectory` into their live date
    /// folder under the archive name Finalize gave each source, and drops
    /// renders whose source was not archived. The staging folders are removed
    /// either way. Like `rekey`, every job is attempted and failures are
    /// reported together after their render was already removed.
    public static func publish(_ jobs: [Job], archivedNames: [String: String]) throws {
        var failures: [String] = []
        let byStage = Dictionary(grouping: jobs, by: { $0.destination.deletingLastPathComponent() })
        for (stageURL, stageJobs) in byStage {
            let liveURL = stageURL.deletingLastPathComponent()
            let live: FinalizeDirectory, stage: FinalizeDirectory
            do {
                live = try FinalizeDirectory(liveURL)
                guard stageURL.lastPathComponent.hasPrefix(".stage-"),
                      let child = try live.openExistingChildDirectory(stageURL.lastPathComponent) else { continue }
                stage = child
            } catch {
                failures.append("\(stageURL.path): \(error.localizedDescription)")
                continue
            }
            for job in stageJobs {
                let renderName = job.destination.lastPathComponent
                guard let archived = archivedNames[job.source.lastPathComponent] else { continue }
                let stem = URL(fileURLWithPath: archived).deletingPathExtension().lastPathComponent
                let wanted = stem.uppercased() + "-edit.jpg"
                // Archive names are unique, so a live render under `wanted` is a
                // stale one for that same archive file: replace it atomically.
                if renameat(stage.fd, renderName, live.fd, wanted) != 0 {
                    failures.append("\(renderName) → \(liveURL.path)/\(wanted): \(String(cString: strerror(errno)))")
                }
            }
            if let names = try? stage.entryNames() {
                for name in names { _ = try? stage.unlink(name) }
            }
            try? live.removeEmptyChild(stage, requireVisible: false)
            if !failures.isEmpty { continue }
            _ = fsync(live.fd)
        }
        guard failures.isEmpty else { throw EditError.cannotName(failures.joined(separator: "; ")) }
    }

    /// Renames each render to the archive name its source was given, using
    /// `FinalizeResult.archivedNames` for the date.
    ///
    /// Finalize suffixes a name that collides with an older archived file
    /// (`IMG_0001.JPG` → `IMG_0001_2.JPG`). A render named for the inbox stem
    /// would then be grouped with the older photo's originals on upload — its
    /// capture date and `deviceAssetId` would describe the wrong photo. Keying
    /// the render on the archive name instead keeps the edit with its own
    /// capture. A render whose source was not archived is removed: an edit is
    /// never attached to somebody else's group, and never sent alone.
    ///
    /// Every job is attempted; the failures are reported together, and each of
    /// them had its render removed already, so a half-finished pass can never
    /// leave an edit on a stem Finalize reused.
    public static func rekey(_ jobs: [Job], archivedNames: [String: String]) throws {
        var failures: [String] = []
        // Group by directory and perform two-phase exclusive renames so
        // rekeying `A-edit.jpg` -> `A_2-edit.jpg` can never overwrite
        // `A_2-edit.jpg` before it is moved to `A_2_2-edit.jpg`.
        let byFolder = Dictionary(grouping: jobs, by: { $0.destination.deletingLastPathComponent() })
        for (folder, folderJobs) in byFolder {
            let directory: FinalizeDirectory
            do { directory = try FinalizeDirectory(folder) } catch {
                failures.append("\(folder.path): \(error.localizedDescription)")
                continue
            }
            struct Staged {
                let job: Job
                let tempName: String
                let wanted: String
            }
            var staged: [Staged] = []
            // Phase 1: remove unarchived renders; move renamed renders to unique temp names.
            for job in folderJobs {
                let renderName = job.destination.lastPathComponent
                guard let archived = archivedNames[job.source.lastPathComponent] else {
                    _ = try? directory.unlink(renderName)
                    continue
                }
                let stem = URL(fileURLWithPath: archived).deletingPathExtension().lastPathComponent
                let wanted = stem.uppercased() + "-edit.jpg"
                guard wanted != renderName else { continue }
                let tempName = ".rekey-\(UUID().uuidString).jpg"
                if exclusiveRename(directory.fd, renderName, directory.fd, tempName) == 0 {
                    staged.append(Staged(job: job, tempName: tempName, wanted: wanted))
                } else {
                    let reason = String(cString: strerror(errno))
                    _ = try? directory.unlink(renderName)
                    failures.append("\(renderName): \(folder.path)/\(renderName) → \(wanted): \(reason)")
                }
            }
            // Phase 2: promote every staged temp render to its final archive stem exclusively.
            for item in staged {
                if exclusiveRename(directory.fd, item.tempName, directory.fd, item.wanted) != 0 {
                    let reason = String(cString: strerror(errno))
                    _ = try? directory.unlink(item.tempName)
                    failures.append("\(item.job.destination.lastPathComponent): \(folder.path)/\(item.wanted): \(reason)")
                }
            }
        }
        guard failures.isEmpty else { throw EditError.cannotName(failures.joined(separator: "; ")) }
    }

    // MARK: - Cleanup

    /// Drops one date's renders after every asset of that session was confirmed.
    /// A missing folder is not an error, and a symlink is never followed.
    public static func remove(cfg: PCConfig, date: String) throws {
        try FinalizeDirectory.basename(date)
        let cacheRoot = try root(cfg: cfg)
        guard let rootDirectory = try openIfPresent(cacheRoot) else { return }
        try removeTree(date, in: rootDirectory)
        rmdir(cacheRoot.path)
    }

    /// Drops one stem's render once its archived JPG reached Immich in its place
    /// (§9/§10). The photo's JPG slot is filled, so a later pass must not upload
    /// the edited frame beside it: Immich dedupes by checksum, not by name, so a
    /// second upload of that name is a second asset for the same photo.
    ///
    /// A missing render is already the desired state, and a symlink is never
    /// followed. The date's folder (and an empty cache root) goes with its last
    /// render, like `remove`; a folder with other renders stays.
    public static func remove(cfg: PCConfig, date: String, stem: String) throws {
        try FinalizeDirectory.basename(date)
        // No render can exist under a name that is not one path component, or
        // that does not fit the host's file-name limit (L2 of the sync API).
        let stem = stem.uppercased()
        guard SyncStore.plainComponent(stem), stem.utf8.count <= SyncStore.maxEditStemBytes else {
            return
        }
        let cacheRoot = try root(cfg: cfg)
        let folder = cacheRoot.appendingPathComponent(date)
        var st = stat()
        guard lstat(folder.path, &st) == 0 else {
            if errno == ENOENT { return }
            throw finalizePOSIX("inspect Immich edit cache \(folder.path)")
        }
        guard st.st_mode & S_IFMT == S_IFDIR else { return }
        let directory = try FinalizeDirectory(folder)
        try directory.verifyVisible()
        let name = SyncStore.editName(stem)
        var entry = stat()
        if fstatat(directory.fd, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 {
            guard entry.st_mode & S_IFMT == S_IFREG else { return }
            guard unlinkat(directory.fd, name, 0) == 0 else {
                throw finalizePOSIX("remove Immich edit \(folder.path)/\(name)")
            }
        } else if errno != ENOENT {
            throw finalizePOSIX("inspect Immich edit \(folder.path)/\(name)")
        }
        rmdir(folder.path)
        rmdir(cacheRoot.path)
    }

    /// Drops the whole render cache (Immich disconnect). The cache is PhotoCull's
    /// own derived data; archive, dump, inbox and trash are never touched.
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
    /// directory is emptied through its own descriptor (one level of staging
    /// folders deep) and removed. Symlinks are unlinked, never followed.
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

    // MARK: - Paths

    private static func ensureRoot(cfg: PCConfig) throws -> FinalizeDirectory {
        let url = try root(cfg: cfg)
        if mkdir(url.path, 0o755) != 0, errno != EEXIST {
            throw finalizePOSIX("create Immich edit cache \(url.path)")
        }
        return try FinalizeDirectory(url)
    }

    private static func isRender(_ name: String) -> Bool {
        name.lowercased().hasSuffix("-edit.jpg")
    }

    private static func isTemporary(_ name: String) -> Bool {
        name.hasPrefix(".tmp-")
    }
}
