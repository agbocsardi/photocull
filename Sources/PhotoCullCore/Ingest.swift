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
            // Collision map per date folder: date → uppercased stem → count.
            var collisions: [String: [String: Int]] = [:]
            var inboxDir: FinalizeDirectory?
            var destDirs: [String: FinalizeDirectory] = [:]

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

            func pinnedDest(_ date: String) throws -> FinalizeDirectory {
                if let existing = destDirs[date] { return existing }
                let dir = try pinnedInbox().ensureChildDirectory(date)
                destDirs[date] = dir
                return dir
            }

            for (file, fileSize) in files {
                _ = progressBox.update { $0.current = file.lastPathComponent }
                let date = ExifReader.captureDate(url: file)
                let destDir = try pinnedDest(date)

                var seen = collisions[date] ?? [:]
                let destName = safeDestName(file, seen: &seen)
                collisions[date] = seen

                if sameFile(in: destDir, name: destName, srcSize: fileSize) {
                    result.skipped += 1
                    _ = progressBox.update { $0.skipped = result.skipped }
                } else {
                    jobs.append(CopyJob(src: file, destFD: destDir.fd, destName: destName))
                }
                if !result.folders.contains(date) {
                    result.folders.append(date)
                }
                report()
            }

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
                let stagingRoot = try pinned.ensureChildDirectory(".photocull-ingest-tmp")
                let stagingRun = try stagingRoot.privateDirectory("run-")
                defer {
                    Self.removeAllFiles(in: stagingRun)
                    try? stagingRoot.removeEmptyChild(stagingRun, requireVisible: false)
                    _ = unlinkat(pinned.fd, ".photocull-ingest-tmp", AT_REMOVEDIR)
                }
                try copyAllParallel(jobs: jobs, stagingFD: stagingRun.fd,
                                    progressBox: progressBox, onProgress: onProgress)
                // Keep pinned directories open until every worker finishes.
                _ = destDirs
                _ = stagingRun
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
    /// byte size as the source.
    static func sameFile(in dir: FinalizeDirectory, name: String, srcSize: Int64?) -> Bool {
        guard let srcSize else { return false }
        var st = stat()
        guard fstatat(dir.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
              st.st_mode & S_IFMT == S_IFREG else {
            return false
        }
        return Int64(st.st_size) == srcSize
    }

    private static func removeAllFiles(in dir: FinalizeDirectory) {
        let dupFD = dup(dir.fd)
        guard dupFD >= 0, let stream = fdopendir(dupFD) else {
            if dupFD >= 0 { close(dupFD) }
            return
        }
        defer { closedir(stream) }
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            _ = unlinkat(dir.fd, name, 0)
        }
    }
}

/// One planned byte copy (phase-2 work item).
private struct CopyJob: Sendable {
    let src: URL
    let destFD: Int32
    let destName: String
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
                            try Self.copyAndPublish(job: job, stagingFD: stagingFD)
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

    /// Streams `job.src` into a fresh `O_EXCL | O_NOFOLLOW` temp file inside
    /// `stagingFD`, preserves modification time via `futimens`, and publishes
    /// it into `job.destFD` via `exclusiveRename` (atomic, no cross-volume copy,
    /// never overwrites an existing file).
    private static func copyAndPublish(job: CopyJob, stagingFD: Int32) throws {
        try FinalizeDirectory.basename(job.destName)
        let srcFD = open(job.src.path, O_RDONLY | O_CLOEXEC)
        guard srcFD >= 0 else { throw finalizePOSIX("open \(job.src.path)") }
        defer { close(srcFD) }
        var srcStat = stat()
        guard fstat(srcFD, &srcStat) == 0, srcStat.st_mode & S_IFMT == S_IFREG else {
            throw IngestError.scanFailed("source is not a regular file: \(job.src.path)")
        }

        let tmpName = ".tmp.\(UUID().uuidString)"
        let dstFD = openat(stagingFD, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard dstFD >= 0 else { throw finalizePOSIX("create ingest staging file") }
        var published = false
        var dstOpen = true
        defer {
            if dstOpen { close(dstFD) }
            if !published { _ = unlinkat(stagingFD, tmpName, 0) }
        }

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

        let mtime = PreviewStore.modificationTime(srcStat)
        var times = [
            timespec(tv_sec: time_t(mtime.seconds), tv_nsec: Int(mtime.nanos)),
            timespec(tv_sec: time_t(mtime.seconds), tv_nsec: Int(mtime.nanos)),
        ]
        _ = futimens(dstFD, &times)
        guard close(dstFD) == 0 else {
            dstOpen = false
            throw finalizePOSIX("close \(job.destName)")
        }
        dstOpen = false

        guard exclusiveRename(stagingFD, tmpName, job.destFD, job.destName) == 0 else {
            throw finalizePOSIX("publish \(job.destName)")
        }
        published = true
    }
}
