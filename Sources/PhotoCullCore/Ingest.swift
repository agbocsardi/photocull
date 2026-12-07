import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Ingest.swift — Phase 1: scan source, read EXIF dates, copy into inbox.

public struct IngestProgress: Sendable, Equatable {
    public var running: Bool
    public var done: Bool
    public var total: Int
    public var copied: Int
    public var skipped: Int
    public var current: String
    public var error: String?
    public init() {
        running = false; done = false; total = 0; copied = 0
        skipped = 0; current = ""; error = nil
    }
}

public struct IngestResult: Sendable, Equatable {
    public var copied: Int
    public var skipped: Int
    /// Date folders created or added to, sorted.
    public var folders: [String]
    public init(copied: Int, skipped: Int, folders: [String]) {
        self.copied = copied; self.skipped = skipped; self.folders = folders
    }
}

public enum IngestError: Error, LocalizedError {
    case noSourceFound
    case scanFailed(String)
    public var errorDescription: String? {
        switch self {
        case .noSourceFound:
            return "No SD card found under /Volumes/ with a DCIM directory."
        case .scanFailed(let m):
            return "Could not scan source: \(m)"
        }
    }
}

public enum Ingest {
    /// `DCIM` paths under `/Volumes/*`, sorted case-insensitively.
    public static func detectSDCards() -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: "/Volumes") else { return [] }
        var found: [URL] = []
        for name in entries {
            var isDir: ObjCBool = false
            let dcim = URL(fileURLWithPath: "/Volumes")
                .appendingPathComponent(name)
                .appendingPathComponent("DCIM")
            if fm.fileExists(atPath: dcim.path, isDirectory: &isDir), isDir.boolValue {
                found.append(dcim)
            }
        }
        return found.sorted {
            $0.path.localizedCaseInsensitiveCompare($1.path) == .orderedAscending
        }
    }

    /// Scan `source` (or auto-detect) and copy matching files into `cfg.paths.inbox/{date}/`.
    /// `onProgress` is called synchronously as the run proceeds (call `run` from a
    /// background task/queue to keep it off the main thread).
    @discardableResult
    public static func run(cfg: PCConfig,
                           source: URL?,
                           onProgress: (@Sendable (IngestProgress) -> Void)?) throws -> IngestResult {
        // App Nap guard: mark CPU+IO as user-initiated so macOS does not
        // throttle the run, while still allowing idle *display* sleep
        // (not idleSystemSleepDisabled).
        #if canImport(Darwin)
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "PhotoCull ingest in progress")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        #endif

        let inboxRoot = URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.inbox))
        let fm = FileManager.default
        // Lock-protected progress: the serial planner and the parallel copy
        // workers both mutate it (B2). All mutations funnel through `update`,
        // which returns the post-update snapshot so callers report a
        // consistent view.
        let progressBox = ProgressBox()
        func report() { onProgress?(progressBox.snapshot()) }

        do {
            let src: URL
            if let source {
                src = source
            } else {
                guard let first = detectSDCards().first else {
                    throw IngestError.noSourceFound
                }
                src = first
            }

            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src.path, isDirectory: &isDir),
                  isDir.boolValue else {
                throw IngestError.scanFailed("source does not exist or is not a directory: \(src.path)")
            }

            let allExts = cfg.jpgExtSet.union(cfg.rawExtSet)
            let files = scanSource(src, exts: allExts)

            _ = progressBox.update {
                $0.total = files.count
                $0.running = true
            }
            report()  // total reported once up front

            var result = IngestResult(copied: 0, skipped: 0, folders: [])

            // ── Phase 1 (serial, sorted file order — unchanged semantics):
            // EXIF captureDate, destination-folder creation, collision-safe
            // names and the sameFile skip decision all stay strictly ordered,
            // because the collision counter map and the createdFolder cache
            // are order-dependent state. Only the byte copies move to phase 2.
            var jobs: [CopyJob] = []
            var inboxDir: FinalizeDirectory?
            // Keep at most one open date descriptor in phase 1 so imports
            // spanning hundreds of dates never hit macOS's 256-FD soft limit.
            var lastDest: (date: String, dir: FinalizeDirectory)?
            var destIdentities: [String: FinalizeIdentity] = [:]

            func pinnedInbox() throws -> FinalizeDirectory {
                if let existing = inboxDir { return existing }
                var st = stat()
                if lstat(inboxRoot.path, &st) != 0, errno == ENOENT {
                    try fm.createDirectory(at: inboxRoot, withIntermediateDirectories: true)
                }
                let pinned = try FinalizeDirectory(inboxRoot)
                inboxDir = pinned
                return pinned
            }

            func openDest(_ date: String) throws -> FinalizeDirectory {
                if let cached = lastDest, cached.date == date { return cached.dir }
                lastDest = nil
                let dir = try pinnedInbox().ensureChildDirectory(date)
                if let planned = destIdentities[date] {
                    guard dir.identity.sameObject(planned) else {
                        throw FinalizeSafetyError("Destination folder replaced: \(date)")
                    }
                } else {
                    destIdentities[date] = dir.identity
                }
                lastDest = (date, dir)
                return dir
            }

            // Group files by (source folder, uppercased stem) BEFORE choosing a
            // capture date, so a JPG+RAW capture from the same camera folder
            // always lands in one date folder with one collision suffix even
            // when their EXIF dates disagree (or one has none). Separate
            // folders with the same stem (e.g. 100FUJI/A.JPG + 101RAW/A.RAF)
            // still pair when unsuffixed.
            enum Kind: Hashable { case jpg, raw }
            struct CaptureItem {
                let file: URL
                let size: Int64?
                let stem: String
                let ext: String
                let kind: Kind
            }
            struct CaptureKey: Hashable {
                let dir: String
                let upperStem: String
            }
            /// A destination slot: one folded stem holds at most one JPG and
            /// one RAW, whatever their extensions, or Library would mis-pair.
            struct Slot: Hashable {
                let upperStem: String
                let kind: Kind
            }
            func kind(of ext: String) -> Kind { cfg.rawExtSet.contains(ext.uppercased()) ? .raw : .jpg }
            var groupOrder: [CaptureKey] = []
            var groups: [CaptureKey: [CaptureItem]] = [:]
            for (file, fileSize) in files {
                let base = file.lastPathComponent
                let ext = file.pathExtension
                let stem = ext.isEmpty ? base : String(base.dropLast(ext.count + 1))
                let key = CaptureKey(dir: file.deletingLastPathComponent().path, upperStem: stem.uppercased())
                if groups[key] == nil { groupOrder.append(key) }
                groups[key, default: []].append(CaptureItem(file: file, size: fileSize, stem: stem, ext: ext,
                                                            kind: kind(of: ext)))
            }

            // Per date: every existing entry by slot (read once through the
            // pinned folder), and the slots this run already reserved.
            var existing: [String: [Slot: Set<String>]] = [:]
            var runReserved: [String: Set<Slot>] = [:]
            func inventory(_ date: String, _ dir: FinalizeDirectory) throws -> [Slot: Set<String>] {
                if let known = existing[date] { return known }
                var slots: [Slot: Set<String>] = [:]
                for name in try dir.entryNames() where !name.hasPrefix(".") {
                    let ext = URL(fileURLWithPath: name).pathExtension
                    guard !ext.isEmpty, allExts.contains(ext.uppercased()) else { continue }
                    let stem = String(name.dropLast(ext.count + 1)).uppercased()
                    slots[Slot(upperStem: stem, kind: kind(of: ext)), default: []].insert(name)
                }
                existing[date] = slots
                return slots
            }
            for key in groupOrder {
                guard let items = groups[key], !items.isEmpty else { continue }
                // The JPG's capture date decides (it carries the EXIF the
                // owner sees); a RAW-only capture uses its own.
                let anchor = items.first(where: { $0.kind == .jpg }) ?? items[0]
                let date = ExifReader.captureDate(url: anchor.file)
                let destDir = try openDest(date)
                let slots = try inventory(date, destDir)
                var reserved = runReserved[date] ?? []

                func candidateName(_ item: CaptureItem, suffix: Int) -> String {
                    if suffix == 1 { return item.file.lastPathComponent }
                    return item.ext.isEmpty ? "\(item.stem)_\(suffix)" : "\(item.stem)_\(suffix).\(item.ext)"
                }
                func slot(_ item: CaptureItem, suffix: Int) -> Slot {
                    let name = candidateName(item, suffix: suffix)
                    let stem = item.ext.isEmpty ? name : String(name.dropLast(item.ext.count + 1))
                    return Slot(upperStem: stem.uppercased(), kind: item.kind)
                }

                // Pick the smallest suffix where every member of this capture is
                // either an exact byte-identical match on disk or a free slot.
                var suffix = 1
                while true {
                    var conflict = false
                    var seen = Set<Slot>()
                    for item in items {
                        let wanted = slot(item, suffix: suffix)
                        // Two members of one capture in one slot (A.JPG + A.JPEG),
                        // or a slot this run already gave away, cannot be shared.
                        guard seen.insert(wanted).inserted, !reserved.contains(wanted) else {
                            conflict = true
                            break
                        }
                        let holders = slots[wanted] ?? []
                        if holders.isEmpty { continue }
                        // Occupied: only the identical file itself may be there.
                        if holders.count != 1 || !sameFile(in: destDir, name: holders.first!, src: item.file, srcSize: item.size) {
                            conflict = true
                            break
                        }
                    }
                    if !conflict { break }
                    suffix += 1
                }

                for item in items {
                    _ = progressBox.update { $0.current = item.file.lastPathComponent }
                    let destName = candidateName(item, suffix: suffix)
                    let wanted = slot(item, suffix: suffix)
                    reserved.insert(wanted)

                    if let holders = slots[wanted], holders.count == 1,
                       sameFile(in: destDir, name: holders.first!, src: item.file, srcSize: item.size) {
                        result.skipped += 1
                        _ = progressBox.update { $0.skipped = result.skipped }
                    } else {
                        jobs.append(CopyJob(src: item.file, date: date,
                                            destIdentity: destDir.identity, destName: destName))
                    }
                    if !result.folders.contains(date) {
                        result.folders.append(date)
                    }
                    report()
                }
                runReserved[date] = reserved
            }
            lastDest = nil

            // ── Phase 2 (parallel copies). Cross-volume copies cannot be
            // APFS-cloned (EXDEV — clonefile is same-volume only), so this
            // streams each file into a pinned staging directory inside `inbox`
            // (same filesystem as every date folder, never following symlinks)
            // and publishes it with an exclusive atomic rename (`renameatx_np`
            // / `renameat2`). Width is capped at 4: SSD fixtures scale to ~5×,
            // real UHS-I cards only to ~1.1–1.4×, and going wider just contends
            // on the card controller.
            if !jobs.isEmpty {
                let pinned = try pinnedInbox()
                // Keep the reserved `.photocull-ingest-tmp` parent so concurrent
                // runs never remove it out from under one another; only each
                // run's own private child directory is removed.
                let stagingRoot = try pinned.ensureChildDirectory(".photocull-ingest-tmp")
                let stagingRun = try stagingRoot.privateDirectory("run-")
                defer {
                    Self.removeAllFiles(in: stagingRun)
                    try? stagingRoot.removeEmptyChild(stagingRun, requireVisible: false)
                }
                try copyAllParallel(jobs: jobs, inbox: PinnedInbox(dir: pinned),
                                    stagingFD: stagingRun.fd,
                                    progressBox: progressBox, onProgress: onProgress)
                // Keep pinned directories open until every worker finishes.
                _ = stagingRun
                _ = stagingRoot
                _ = pinned
            }
            result.copied = progressBox.snapshot().copied

            result.folders.sort()
            _ = progressBox.update {
                $0.running = false
                $0.done = true
            }
            report()
            return result
        } catch {
            _ = progressBox.update {
                $0.running = false
                $0.done = true
                $0.error = error.localizedDescription
            }
            report()
            throw error
        }
    }

    /// All regular files under `source` whose uppercase extension is in `exts`,
    /// sorted by path, with each file's byte size. The size rides the same
    /// directory walk (B4) instead of costing a second stat per file later.
    static func scanSource(_ source: URL, exts: Set<String>) -> [(url: URL, size: Int64?)] {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: source,
                                     includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                     options: [],
                                     errorHandler: { _, _ in true /* skip, keep walking */ }) else {
            return []
        }
        var files: [(url: URL, size: Int64?)] = []
        for case let url as URL in en {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            if exts.contains(url.pathExtension.uppercased()) {
                files.append((url, vals.fileSize.map(Int64.init)))
            }
        }
        return files.sorted { $0.url.path < $1.url.path }
    }

    /// Collision-safe destination filename, mutating `seen`
    /// (uppercased FULL filename -> count).
    ///
    /// Deliberate divergence from the Go app, which keys the counter on the
    /// uppercased *stem* only. That renamed `DSCF0001.RAF` to `DSCF0001_2.RAF`
    /// whenever its `DSCF0001.JPG` was ingested in the same run, which silently
    /// destroyed the JPG+RAW pair the whole workflow depends on. Keying on the
    /// full filename still handles the case the Go tests describe (the same
    /// filename from two different camera folders) while keeping pairs intact.
    public static func safeDestName(_ src: URL, seen: inout [String: Int]) -> String {
        let base = src.lastPathComponent
        let ext = src.pathExtension
        let stem = ext.isEmpty ? base : String(base.dropLast(ext.count + 1))
        let key = base.uppercased()
        seen[key, default: 0] += 1
        let count = seen[key]!
        if count == 1 { return base }
        return ext.isEmpty ? "\(stem)_\(count)" : "\(stem)_\(count).\(ext)"
    }

    /// True when `name` exists inside `dir` as a regular file with the same
    /// byte size AND identical byte contents as `src`.
    static func sameFile(in dir: FinalizeDirectory, name: String, src: URL, srcSize: Int64?) -> Bool {
        guard let srcSize else { return false }
        var st = stat()
        guard fstatat(dir.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
              st.st_mode & S_IFMT == S_IFREG,
              Int64(st.st_size) == srcSize else {
            return false
        }
        let dstFD = openat(dir.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard dstFD >= 0 else { return false }
        defer { close(dstFD) }
        let srcFD = open(src.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard srcFD >= 0 else { return false }
        defer { close(srcFD) }
        return (try? PosixIO.filesIdentical(fdA: dstFD, fdB: srcFD)) ?? false
    }

    private static func removeAllFiles(in dir: FinalizeDirectory) {
        for name in (try? dir.entryNames()) ?? [] { _ = unlinkat(dir.fd, name, 0) }
    }
}

/// One planned byte copy (phase-2 work item). Carries no open FD so large
/// multi-date imports stay well below the per-process file descriptor limit.
private struct CopyJob: Sendable {
    let src: URL
    let date: String
    let destIdentity: FinalizeIdentity
    let destName: String
}

/// Read-only view of the pinned inbox directory held alive by `Ingest.run` for
/// the entire duration of `copyAllParallel`.
private struct PinnedInbox: @unchecked Sendable {
    let dir: FinalizeDirectory
}

/// Lock-protected IngestProgress shared between the serial planner and the
/// parallel copy workers (B2).
private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = IngestProgress()

    func update(_ f: (inout IngestProgress) -> Void) -> IngestProgress {
        lock.lock()
        defer { lock.unlock() }
        f(&value)
        return value
    }

    func snapshot() -> IngestProgress {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

extension Ingest {
    /// Copy `jobs` with at most `min(4, activeProcessorCount)` concurrent
    /// copyItem calls (B2). Throws the first copy error after already-started
    /// copies finish; items not yet started never run. The TaskGroup runs on
    /// a detached task and the synchronous caller waits on a semaphore —
    /// `run` stays a synchronous API (AppState and the CLI call it directly).
    fileprivate static func copyAllParallel(jobs: [CopyJob],
                                inbox: PinnedInbox,
                                stagingFD: Int32,
                                progressBox: ProgressBox,
                                onProgress: (@Sendable (IngestProgress) -> Void)?) throws {
        final class ErrorBox: @unchecked Sendable { var error: Error? }
        let errors = ErrorBox()
        let sem = DispatchSemaphore(value: 0)
        let width = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))
        Task.detached(priority: .userInitiated) {
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    var next = 0
                    var inFlight = 0
                    var firstError: Error?

                    func add(_ i: Int) {
                        let job = jobs[i]
                        group.addTask {
                            try Self.copyAndPublish(job: job, inbox: inbox, stagingFD: stagingFD)
                            let snap = progressBox.update {
                                $0.copied += 1
                                $0.current = job.destName
                            }
                            onProgress?(snap)
                        }
                        inFlight += 1
                    }

                    // Keep exactly `width` children in flight; on the first
                    // error stop handing out new jobs and drain the rest.
                    while next < min(width, jobs.count) { add(next); next += 1 }
                    while inFlight > 0 {
                        do { _ = try await group.next() }
                        catch { if firstError == nil { firstError = error } }
                        inFlight -= 1
                        if firstError == nil && next < jobs.count { add(next); next += 1 }
                    }
                    if let firstError { throw firstError }
                }
            } catch {
                errors.error = error
            }
            sem.signal()
        }
        sem.wait()
        if let error = errors.error { throw error }
    }

    /// Copies `job.src` into a fresh `0o600` `O_EXCL | O_NOFOLLOW` temp file
    /// inside `stagingFD` (preserving macOS metadata/xattrs/mode via `fcopyfile`
    /// or Linux mode via `fchmod`, plus nanosecond mtime via `futimens`), then
    /// reopens the planned date folder relative to `inbox.dir`, verifies its
    /// identity, and publishes via `exclusiveRename`.
    private static func copyAndPublish(job: CopyJob, inbox: PinnedInbox, stagingFD: Int32) throws {
        try FinalizeDirectory.basename(job.destName)
        let srcFD = open(job.src.path, O_RDONLY | O_CLOEXEC)
        guard srcFD >= 0 else { throw finalizePOSIX("open \(job.src.path)") }
        defer { close(srcFD) }
        var srcStat = stat()
        guard fstat(srcFD, &srcStat) == 0, srcStat.st_mode & S_IFMT == S_IFREG else {
            throw IngestError.scanFailed("source is not a regular file: \(job.src.path)")
        }

        let tmpName = ".tmp.\(UUID().uuidString)"
        let dstFD = openat(stagingFD, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard dstFD >= 0 else { throw finalizePOSIX("create ingest staging file") }
        var published = false
        var dstOpen = true
        defer {
            if dstOpen { close(dstFD) }
            if !published { _ = unlinkat(stagingFD, tmpName, 0) }
        }

        #if canImport(Darwin)
        guard fcopyfile(srcFD, dstFD, nil, copyfile_flags_t(COPYFILE_ALL)) == 0 else {
            throw finalizePOSIX("copy \(job.destName)")
        }
        #else
        var buffer = [UInt8](repeating: 0, count: 131072)
        while true {
            let n = read(srcFD, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw finalizePOSIX("read \(job.src.lastPathComponent)")
            }
            if n == 0 { break }
            try buffer.withUnsafeBytes { raw in
                var written = 0
                while written < n {
                    let w = write(dstFD, raw.baseAddress!.advanced(by: written), n - written)
                    if w < 0 {
                        if errno == EINTR { continue }
                        throw finalizePOSIX("write \(job.destName)")
                    }
                    guard w > 0 else { throw finalizePOSIX("short write \(job.destName)", code: EIO) }
                    written += w
                }
            }
        }
        guard fchmod(dstFD, srcStat.st_mode & 0o7777) == 0 else {
            throw finalizePOSIX("chmod \(job.destName)")
        }
        #endif

        let mtime = PreviewStore.modificationTime(srcStat)
        var times = [
            timespec(tv_sec: time_t(mtime.seconds), tv_nsec: Int(mtime.nanos)),
            timespec(tv_sec: time_t(mtime.seconds), tv_nsec: Int(mtime.nanos)),
        ]
        guard futimens(dstFD, &times) == 0 else {
            throw finalizePOSIX("set mtime \(job.destName)")
        }
        guard close(dstFD) == 0 else {
            dstOpen = false
            throw finalizePOSIX("close \(job.destName)")
        }
        dstOpen = false

        guard let destDir = try inbox.dir.openExistingChildDirectory(job.date) else {
            throw FinalizeSafetyError("Destination folder disappeared: \(job.date)")
        }
        guard destDir.identity.sameObject(job.destIdentity) else {
            throw FinalizeSafetyError("Destination folder replaced: \(job.date)")
        }
        guard exclusiveRename(stagingFD, tmpName, destDir.fd, job.destName) == 0 else {
            throw finalizePOSIX("publish \(job.destName)")
        }
        published = true
    }
}
