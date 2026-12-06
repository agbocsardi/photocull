import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// ImmichQueue.swift — the server's durable Finalize → Immich queue
// (docs/REMOTE-CULL.md §9).
//
// One record per finalized date, under `<data root>/.photocull-immich/` beside
// the inbox like `.photocull-finalized/`:
//
//   pending/<date>   queued, still to upload (tiny JSON with the queue time)
//   failed/<date>    dropped for good, with the reason
//   tmp/             the upload client's multipart spool, on the data disk
//
// Writes are the same atomic write and symlink refusal as the finalized
// marker: a record folder or record that is a symlink is refused, never
// followed. Records are removed only when the date's upload finished or was
// dropped; nothing here reads the archive or deletes a photo.

public enum ImmichQueue {
    /// `<parent of inbox>/.photocull-immich`.
    public static let folderName = ".photocull-immich"

    static let pendingFolderName = "pending"
    static let failedFolderName = "failed"
    static let spoolFolderName = "tmp"
    /// Prefix `ImmichMultipart` gives each spool folder.
    static let spoolEntryPrefix = "photocull-immich-"

    public struct Counts: Sendable, Equatable {
        public var pending: Int
        public var failed: Int

        public init(pending: Int, failed: Int) {
            self.pending = pending
            self.failed = failed
        }
    }

    /// Queued record: when the date was enqueued, for an operator looking at
    /// the folder. This date's upload status is not recorded per file.
    struct PendingRecord: Codable {
        let queuedAt: Int64
        private enum CodingKeys: String, CodingKey { case queuedAt = "queued_at" }
    }

    /// Dropped record: why retrying cannot help, for the owner reading the
    /// folder after a date never reached Immich.
    struct FailedRecord: Codable {
        let reason: String
        let failedAt: Int64
        private enum CodingKeys: String, CodingKey { case reason, failedAt = "failed_at" }
    }

    // MARK: - Paths

    public static func root(cfg: PCConfig) throws -> URL {
        URL(fileURLWithPath: try SyncStore.incomingRoot(cfg: cfg).deletingLastPathComponent().path)
            .appendingPathComponent(folderName)
    }

    private static func pendingDirectory(_ cfg: PCConfig, create: Bool) throws -> FinalizeDirectory? {
        guard let root = try directory(try root(cfg: cfg), create: create) else { return nil }
        return try directory(root.url.appendingPathComponent(pendingFolderName), create: create)
    }

    private static func failedDirectory(_ cfg: PCConfig, create: Bool) throws -> FinalizeDirectory? {
        guard let root = try directory(try root(cfg: cfg), create: create) else { return nil }
        return try directory(root.url.appendingPathComponent(failedFolderName), create: create)
    }

    // MARK: - Records

    /// Queues a date after a successful server-side Finalize. Written before
    /// the finalize response so a crash afterwards still resumes the date.
    public static func enqueue(cfg: PCConfig, date: String) throws {
        guard SyncStore.validDate(date) else { throw SyncError.badRequest("invalid date") }
        guard let pending = try pendingDirectory(cfg, create: true) else {
            throw SyncError.failure("cannot open the Immich queue")
        }
        let data = try JSONEncoder().encode(PendingRecord(queuedAt: milliseconds()))
        try SyncStore.writeAtomicFile(data, name: date, in: pending)
        try flush(pending)
    }

    /// The date's files all reached Immich (`created` or `duplicate`).
    public static func complete(cfg: PCConfig, date: String) throws {
        guard SyncStore.validDate(date), let pending = try pendingDirectory(cfg, create: false) else { return }
        try remove(date, from: pending)
        try flush(pending)
    }

    /// Drops a date that can never succeed by retrying, keeping the reason.
    /// The failed record is written before the pending one goes, so a crash in
    /// between leaves the date marked failed rather than silently retried.
    public static func fail(cfg: PCConfig, date: String, reason: String) throws {
        guard SyncStore.validDate(date) else { return }
        guard let failed = try failedDirectory(cfg, create: true) else {
            throw SyncError.failure("cannot open the Immich queue")
        }
        let clipped = reason.count > 500 ? String(reason.prefix(500)) : reason
        let data = try JSONEncoder().encode(FailedRecord(reason: clipped, failedAt: milliseconds()))
        try SyncStore.writeAtomicFile(data, name: date, in: failed)
        try flush(failed)
        // `pendingDates` treats a failed date as dropped either way, so a crash
        // here is harmless.
        if let pending = try pendingDirectory(cfg, create: false) {
            try remove(date, from: pending)
            try flush(pending)
        }
    }

    /// Dates still to upload, oldest first. A date with a failed record is
    /// never returned: the failed record wins over a leftover pending one.
    public static func pendingDates(cfg: PCConfig) throws -> [String] {
        let failed = Set(try failedDates(cfg: cfg))
        return try dates(in: try pendingDirectory(cfg, create: false)).filter { !failed.contains($0) }
    }

    public static func failedDates(cfg: PCConfig) throws -> [String] {
        try dates(in: try failedDirectory(cfg, create: false))
    }

    /// Counts for `GET /api/health`. Tolerant on purpose: an unreadable queue
    /// must not fail the health check.
    public static func counts(cfg: PCConfig) -> Counts {
        Counts(pending: (try? pendingDates(cfg: cfg))?.count ?? 0,
               failed: (try? failedDates(cfg: cfg))?.count ?? 0)
    }

    // MARK: - Spool

    /// Prepares the whole queue and returns its spool folder
    /// (`<data root>/.photocull-immich/tmp`, mode 700 on the data disk, with
    /// every stale `photocull-immich-*` spool folder removed). Each folder is
    /// opened through the same real-directory check as the root, so a symlinked
    /// `pending/` or `failed/` is refused at startup rather than leaving the
    /// host running and silently doing nothing. The client writes each
    /// multipart body into the spool, so a RAM-backed `TMPDIR` (the container's
    /// tmpfs) never holds a RAW.
    public static func prepareSpool(cfg: PCConfig, log: (String) -> Void) throws -> URL {
        guard let root = try directory(try root(cfg: cfg), create: true) else {
            throw SyncError.failure("cannot create the Immich queue folder")
        }
        guard let spool = try directory(root.url.appendingPathComponent(spoolFolderName),
                                        create: true, mode: 0o700) else {
            throw SyncError.failure("cannot create the Immich spool folder")
        }
        try spool.verifyVisible()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: spool.url.path)) ?? []
        var swept = 0
        for name in names where name.hasPrefix(spoolEntryPrefix) {
            var info = stat()
            // lstat: a symlink is never followed. Only a real folder is a spool
            // leftover (one upload that never finished).
            guard fstatat(spool.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFDIR else { continue }
            do {
                try FileManager.default.removeItem(at: spool.url.appendingPathComponent(name))
                swept += 1
            } catch {
                log("immich: could not remove stale spool \(name): \(error.localizedDescription)")
            }
        }
        if swept > 0 { log("immich: removed \(swept) stale spool folder(s)") }
        // Created and pinned here as well: a symlinked record folder is a
        // startup refusal (exit 1), never a queue that quietly never fills.
        guard try pendingDirectory(cfg, create: true) != nil,
              try failedDirectory(cfg, create: true) != nil else {
            throw SyncError.failure("cannot create the Immich queue folders")
        }
        return spool.url
    }

    // MARK: - What to upload

    /// One asset of a finalized date, in upload order (§9).
    public struct UploadItem: Sendable, Equatable {
        public enum Kind: Sendable, Equatable {
            /// A JPG or RAW in `archive/<date>/`, or the archived JPG a render
            /// stands in for after a fallback.
            case original
            /// A render from `.photocull-edits/<date>/` (§7), sent in the place
            /// of the photo's JPG.
            case edit
        }

        public var file: URL
        public var kind: Kind
        /// PhotoCull's stable id for the asset: the uppercased stem. An edited
        /// keeper keeps its photo's id, because it *is* that photo's JPG here.
        public var deviceAssetId: String
        /// The name Immich stores the asset under; nil keeps `file`'s own name.
        /// An edited keeper is sent under its archived JPG's name, so it sits
        /// next to the RAW as the photo's JPG instead of as a second copy.
        public var filename: String?
        /// The archived JPG a render replaces, sent instead when the render is
        /// missing, unreadable or refused for good.
        public var fallback: URL?

        public init(file: URL, kind: Kind, deviceAssetId: String,
                    filename: String? = nil, fallback: URL? = nil) {
            self.file = file; self.kind = kind; self.deviceAssetId = deviceAssetId
            self.filename = filename; self.fallback = fallback
        }
    }

    /// The upper-cased stem of a photo file, this host's stable photo id.
    public static func stem(of file: URL) -> String {
        file.deletingPathExtension().lastPathComponent.uppercased()
    }

    /// What to upload for one finalized date: its archived originals in §9's
    /// order, with an edited keeper's render in the place of that photo's JPG.
    ///
    /// A render is only used for a stem the archive holds as a keeper with
    /// exactly one JPG: a server Finalize never renames a destination, but a
    /// name placed by hand must not attach an edit to a different photo, and a
    /// rejected stem has no archived original at all. The render goes up under
    /// that JPG's own name and id, so the photo reaches Immich as exactly two
    /// assets — the edited JPG and the RAW. The archived JPG stays on the item as
    /// `fallback`, so a render that cannot be uploaded is replaced by it: for a
    /// keeper with a RAW that JPG is the render itself (`CORE-SPEC.md` §7), for a
    /// JPG-only keeper the original frame. A render with no JPG of its stem
    /// is skipped and logged, never uploaded alone; `trash/` is never read.
    public static func uploads(cfg: PCConfig, date: String,
                               log: (String) -> Void) throws -> [UploadItem] {
        let originals = try originals(cfg: cfg, date: date)
        // Derived data: an unreadable edits folder must never cost the date its
        // originals. The reason names that folder, never the archive.
        let stored: [SyncStore.SyncEdit]
        do {
            stored = try SyncStore.edits(cfg: cfg, date: date)
        } catch {
            log("immich: \(date): cannot read \(SyncStore.editsFolderName)/\(date)/: \(error); "
                + "uploading the archive originals without edits")
            stored = []
        }
        let edits = Dictionary(stored.map { ($0.stem, $0.url) },
                               uniquingKeysWith: { first, _ in first })
        guard !edits.isEmpty else {
            return originals.map { UploadItem(file: $0, kind: .original, deviceAssetId: stem(of: $0)) }
        }
        let jpgExts = cfg.jpgExtSet
        var jpgCounts: [String: Int] = [:]
        for file in originals where jpgExts.contains(file.pathExtension.uppercased()) {
            jpgCounts[stem(of: file), default: 0] += 1
        }
        var items: [UploadItem] = []
        var attached = Set<String>()
        for file in originals {
            let photoStem = stem(of: file)
            let isJPG = jpgExts.contains(file.pathExtension.uppercased())
            guard isJPG, jpgCounts[photoStem] == 1, let edit = edits[photoStem] else {
                items.append(UploadItem(file: file, kind: .original, deviceAssetId: photoStem))
                continue
            }
            items.append(UploadItem(file: edit, kind: .edit, deviceAssetId: photoStem,
                                    filename: file.lastPathComponent, fallback: file))
            attached.insert(photoStem)
        }
        for stem in edits.keys.sorted() where !attached.contains(stem) {
            log("immich: \(date): skipped the edit for \(stem): the archive holds no single JPG of that photo")
        }
        return items
    }

    /// The archived originals of one date: top-level JPGs and RAWs in
    /// `<archive>/<date>/`, dotfiles, subfolders and symlinks skipped, sorted
    /// by stem, then a capture's JPG before its RAW, then by name — the order
    /// §9 promises. Only the archive is read; `trash/` is never touched.
    public static func originals(cfg: PCConfig, date: String) throws -> [URL] {
        guard SyncStore.validDate(date) else { throw SyncError.badRequest("invalid date") }
        let archive = PCConfig.expandHome(cfg.paths.archive)
        guard archive.utf8.first == UInt8(ascii: "/") else {
            throw SyncError.failure("archive path is not absolute: \(cfg.paths.archive)")
        }
        let folder: FinalizeDirectory
        do {
            folder = try FinalizeDirectory(
                URL(fileURLWithPath: archive).appendingPathComponent(date))
        } catch {
            throw SyncError.failure("not a readable directory: \(error.localizedDescription)")
        }
        try folder.verifyVisible()
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.url.path)
        } catch {
            throw SyncError.failure("cannot list the folder: \(error.localizedDescription)")
        }
        let jpgExts = cfg.jpgExtSet
        let rawExts = cfg.rawExtSet
        var originals: [URL] = []
        for name in names {
            guard name.utf8.first != UInt8(ascii: ".") else { continue }
            let url = folder.url.appendingPathComponent(name)
            let ext = url.pathExtension.uppercased()
            guard jpgExts.contains(ext) || rawExts.contains(ext) else { continue }
            // lstat relative to the pinned folder: an entry that is a symlink,
            // or anything but a regular file, is never uploaded.
            var info = stat()
            guard fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG else { continue }
            originals.append(url)
        }
        return originals.sorted { left, right in
            let leftStem = Array(left.deletingPathExtension().lastPathComponent.utf8)
            let rightStem = Array(right.deletingPathExtension().lastPathComponent.utf8)
            guard leftStem == rightStem else { return leftStem.lexicographicallyPrecedes(rightStem) }
            let leftIsJPG = jpgExts.contains(left.pathExtension.uppercased())
            let rightIsJPG = jpgExts.contains(right.pathExtension.uppercased())
            guard leftIsJPG == rightIsJPG else { return leftIsJPG }
            return Array(left.lastPathComponent.utf8)
                .lexicographicallyPrecedes(Array(right.lastPathComponent.utf8))
        }
    }

    // MARK: - Safe I/O

    /// Opens a real, non-symlink directory, creating it first when asked.
    private static func directory(_ url: URL, create: Bool, mode: mode_t = 0o755) throws -> FinalizeDirectory? {
        if create, mkdir(url.path, mode) != 0, errno != EEXIST {
            throw SyncError.failure("cannot create \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw SyncError.failure("cannot inspect \(url.lastPathComponent)")
        }
        do { return try FinalizeDirectory(url) } catch {
            throw SyncError.failure("\(url.lastPathComponent) is not a real directory")
        }
    }

    /// Record dates in a pinned folder: real non-symlink regular files only.
    private static func dates(in dir: FinalizeDirectory?) throws -> [String] {
        guard let dir else { return [] }
        try dir.verifyVisible()
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: dir.url.path)
        } catch {
            throw SyncError.failure("cannot read \(dir.url.lastPathComponent)")
        }
        return names.filter { name in
            guard SyncStore.validDate(name) else { return false }
            var info = stat()
            return fstatat(dir.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0
                && info.st_mode & S_IFMT == S_IFREG
        }.sorted()
    }

    /// Removes one record; a missing one is already the desired state.
    private static func remove(_ name: String, from dir: FinalizeDirectory) throws {
        var info = stat()
        if fstatat(dir.fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw SyncError.failure("cannot inspect \(name)")
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw SyncError.failure("\(name) is not a regular file")
        }
        do { try dir.unlink(name) } catch {
            throw SyncError.failure("cannot remove \(name)")
        }
    }

    private static func flush(_ dir: FinalizeDirectory) throws {
        guard fsync(dir.fd) == 0 else {
            throw SyncError.failure("cannot flush \(dir.url.lastPathComponent)")
        }
    }

    private static func milliseconds() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}
