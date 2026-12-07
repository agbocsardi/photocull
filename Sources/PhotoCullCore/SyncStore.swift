import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// SyncStore.swift — the receiving side of Mac → server sync (docs/REMOTE-CULL.md §7).
//
// Layout, all derived from the already mode-gated cfg:
//   <parent of inbox>/.photocull-incoming/<date>/manifest.json          what the Mac holds
//   <parent of inbox>/.photocull-incoming/<date>/<name digest>.lock     stable per-file upload lock
//   <parent of inbox>/.photocull-incoming/<date>/<name digest>.part     partial uploads
//   <parent of inbox>/.photocull-incoming/<date>/<name digest>.verified recently verified files
//   <parent of inbox>/inbox/<date>/<name>                               verified originals
// Session folders keep holding only photos and the sidecar: a file reaches the
// inbox only by one exclusive rename after its SHA-256 matched the manifest and
// no same-stem same-kind collision exists. Every date and name is validated on
// UTF-8 bytes before it becomes a path component, and every directory and file
// read/write refuses symlinks.

/// One original as the uploading Mac describes it.
public struct SyncFile: Codable, Sendable, Equatable {
    public var name: String
    public var size: Int64
    public var sha256: String
    /// Source modification time, Unix nanoseconds. Applied to the committed
    /// file so preview stamps and ETags match the Mac's.
    public var mtimeNs: Int64

    public init(name: String, size: Int64, sha256: String, mtimeNs: Int64) {
        self.name = name; self.size = size; self.sha256 = sha256; self.mtimeNs = mtimeNs
    }

    private enum CodingKeys: String, CodingKey {
        case name, size, sha256
        case mtimeNs = "mtime_ns"
    }
}

public struct SyncPhoto: Codable, Sendable, Equatable {
    public var stem: String
    /// Present for JPG-only and JPG+RAW photos; nil for RAW-only photos.
    public var jpg: SyncFile?
    public var raw: SyncFile?

    public init(stem: String, jpg: SyncFile? = nil, raw: SyncFile? = nil) {
        self.stem = stem; self.jpg = jpg; self.raw = raw
    }

    /// Source file that previews for this photo are stamped against (JPG when
    /// present, otherwise RAW).
    public var previewSource: SyncFile? { jpg ?? raw }
}

public struct SyncManifest: Codable, Sendable, Equatable {
    public var photos: [SyncPhoto]
    public init(photos: [SyncPhoto]) { self.photos = photos }

    /// Every file, JPG before RAW per photo.
    public var files: [SyncFile] {
        photos.flatMap { [$0.jpg, $0.raw].compactMap { $0 } }
    }
}

/// One photo in a session listing (on disk and/or declared in a manifest).
/// Supports JPG-only, JPG+RAW, and RAW-only stems.
public struct SyncSessionPhoto: Sendable, Equatable {
    public var stem: String
    public var jpg: URL?
    public var raw: URL?
    public var declaredPreviewSource: SyncFile?

    public var hasRAW: Bool { raw != nil }
    public var previewSourceURL: URL? { jpg ?? raw }

    public init(stem: String, jpg: URL?, raw: URL?, declaredPreviewSource: SyncFile? = nil) {
        self.stem = stem
        self.jpg = jpg
        self.raw = raw
        self.declaredPreviewSource = declaredPreviewSource
    }
}

/// Where one original stands on the receiving host.
public struct SyncFileState: Sendable, Equatable {
    public enum State: String, Sendable, Codable {
        /// Nothing received.
        case missing
        /// `received` bytes are staged; continue at that offset.
        case partial
        /// In the session folder and verified against the declared SHA-256,
        /// with no same-stem same-kind file shadowing it.
        case complete
        /// A file of that name is in the session folder but is unverified or
        /// shadowed by a same-stem collision; an upload compares hashes (or
        /// fails with 409 on collision) instead of writing.
        case present
    }

    public var name: String
    public var state: State
    public var received: Int64

    public init(name: String, state: State, received: Int64) {
        self.name = name; self.state = state; self.received = received
    }
}

public struct SyncSessionState: Sendable, Equatable {
    public var date: String
    /// Stems whose preview matches the manifest's preview source.
    public var previews: [String]
    /// Stems whose rendered edited keeper this host holds (docs/REMOTE-CULL.md §7).
    public var edits: [String]
    /// Manifest order, JPG before RAW per photo.
    public var files: [SyncFileState]
}

public enum SyncError: Error, Equatable, CustomStringConvertible {
    case badRequest(String)
    case notFound(String)
    /// Another upload holds the file, the offset is stale, or a different
    /// file already has the name or shares the same stem and kind.
    case conflict(String)
    case hashMismatch(String)
    case tooLarge(String)
    case failure(String)
    /// A server-side Finalize already moved this date, so nothing more may be
    /// uploaded for it. The API adds `"finalized": true` (§7).
    case finalized(String)

    public var description: String {
        switch self {
        case .badRequest(let m), .notFound(let m), .conflict(let m),
             .hashMismatch(let m), .tooLarge(let m), .failure(let m), .finalized(let m): return m
        }
    }
}

public enum SyncStore {
    /// `<parent of inbox>/.photocull-incoming`.
    public static let folderName = ".photocull-incoming"
    /// `<parent of inbox>/.photocull-edits` — the Mac-rendered edited keepers a
    /// server Finalize hands to Immich (§7, §9). Outside the inbox, like the
    /// preview cache: session folders keep holding only photos and the sidecar.
    public static let editsFolderName = ".photocull-edits"
    /// `<parent of inbox>/.photocull-finalized` — one marker file per date a
    /// server-side Finalize moved (§8). Durable, so the Mac's next upload pass
    /// cannot recreate the session that was finalized.
    public static let finalizedFolderName = ".photocull-finalized"
    static let manifestName = "manifest.json"
    /// Largest original accepted (a RAW is typically 20–100 MB).
    public static let maxFileBytes: Int64 = 1 << 30
    /// Largest uploaded preview.
    public static let maxPreviewBytes = 16 << 20
    /// Largest uploaded rendered edit. A render is full resolution at the
    /// export quality, not a preview, so it is sized like a big JPEG; the
    /// pixel limit is the JPEG format's own 16-bit SOF fields.
    public static let maxEditBytes = 64 << 20
    static let maxEditPixel = 65_535
    /// Largest stem whose derived names still fit one 255-byte file-name
    /// component. Sized on the longest of them — `<STEM>-edit.json`, the render's
    /// fingerprint, is one byte longer than `<STEM>-edit.jpg` — so a stem that
    /// fits is never a name that fails on the host (review L1). A longer stem
    /// still syncs its originals; only its derived edit cannot be stored (the
    /// Mac does not render it).
    public static let maxEditStemBytes = 255 - max(editSuffix.utf8.count, fingerprintSuffix.utf8.count)
    /// Largest manifest body.
    public static let maxManifestBytes = 8 << 20
    public static let maxPhotos = 20_000

    enum FileKind: Hashable {
        case jpg
        case raw
    }

    struct StemKind: Hashable {
        let stem: String
        let kind: FileKind
    }

    // MARK: - Validation

    /// An HTTPS origin, or an explicit loopback HTTP address in DEV. Reject
    /// pairing links and credentials in the URL (which is stored in preferences).
    public static func serverOrigin(_ value: String, mode: LibraryMode) -> URL? {
        guard mode != .fixture, var url = URLComponents(string: value), let host = url.host, !host.isEmpty,
              let scheme = url.scheme?.lowercased(),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/",
              url.port.map({ (1...65535).contains($0) }) ?? true,
              scheme == "https" || (mode == .dev && scheme == "http"
                  && ["127.0.0.1", "::1", "[::1]"].contains(host)) else { return nil }
        url.scheme = scheme
        url.path = ""
        return url.url
    }

    /// A session folder name as Ingest creates it: `YYYY-MM-DD` or `undated`.
    public static func validDate(_ date: String) -> Bool {
        if date == "undated" { return true }
        let bytes = Array(date.utf8)
        guard bytes.count == 10 else { return false }
        for (index, byte) in bytes.enumerated() {
            if index == 4 || index == 7 {
                guard byte == UInt8(ascii: "-") else { return false }
            } else {
                guard (48...57).contains(byte) else { return false }
            }
        }
        return true
    }

    static func requireDate(_ date: String) throws {
        guard validDate(date) else { throw SyncError.notFound("unknown session \(date)") }
    }

    /// Plain single path component on UTF-8 bytes: no separators, no NUL, no
    /// ASCII control bytes, no leading dot, <= 255 UTF-8 bytes.
    public static func plainComponent(_ value: String) -> Bool {
        (try? PreviewStore.validate(value, name: "name")) != nil
            && value.utf8.count <= 255
            && !value.utf8.contains(where: { $0 < 0x20 || $0 == 0x7f })
    }

    /// Exact UTF-8 byte equality (never treats NFC and NFD spellings as equal on Linux).
    static func exactBytesEqual(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    static func sameDeclaredFile(_ lhs: SyncFile?, _ rhs: SyncFile?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (a?, b?):
            return exactBytesEqual(a.name, b.name)
                && a.size == b.size
                && a.sha256 == b.sha256
                && a.mtimeNs == b.mtimeNs
        default: return false
        }
    }

    private static func sameManifest(_ lhs: SyncManifest?, _ rhs: SyncManifest?) -> Bool {
        guard let lhs, let rhs, lhs.photos.count == rhs.photos.count else { return lhs == nil && rhs == nil }
        for (a, b) in zip(lhs.photos, rhs.photos) {
            guard exactBytesEqual(a.stem, b.stem),
                  sameDeclaredFile(a.jpg, b.jpg),
                  sameDeclaredFile(a.raw, b.raw) else { return false }
        }
        return true
    }

    static func fileKind(of name: String, cfg: PCConfig) -> FileKind? {
        guard plainComponent(name) else { return nil }
        let ext = URL(fileURLWithPath: "/").appendingPathComponent(name).pathExtension.uppercased()
        if cfg.jpgExtSet.contains(ext) { return .jpg }
        if cfg.rawExtSet.contains(ext) { return .raw }
        return nil
    }

    static func uppercasedStem(of name: String) -> String {
        URL(fileURLWithPath: "/").appendingPathComponent(name)
            .deletingPathExtension().lastPathComponent.uppercased()
    }

    /// Checks and normalizes a manifest: uppercased stems, names that are plain
    /// components with a configured extension and the photo's stem, at least a
    /// JPG or RAW per photo, unique names and stems, sane sizes, hex SHA-256.
    public static func validated(_ manifest: SyncManifest, cfg: PCConfig) throws -> SyncManifest {
        guard manifest.photos.count <= maxPhotos else {
            throw SyncError.badRequest("too many photos (max \(maxPhotos) per session)")
        }
        var stems = Set<String>(), names = Set<String>()
        var photos: [SyncPhoto] = []
        for var photo in manifest.photos {
            photo.stem = photo.stem.uppercased()
            guard plainComponent(photo.stem) else { throw SyncError.badRequest("invalid stem \(photo.stem)") }
            guard stems.insert(photo.stem).inserted else { throw SyncError.badRequest("duplicate stem \(photo.stem)") }
            guard photo.jpg != nil || photo.raw != nil else {
                throw SyncError.badRequest("\(photo.stem) must declare a jpg, a raw, or both")
            }
            if let jpg = photo.jpg { try check(jpg, stem: photo.stem, extensions: cfg.jpgExtSet, kind: "jpg") }
            if let raw = photo.raw { try check(raw, stem: photo.stem, extensions: cfg.rawExtSet, kind: "raw") }
            for file in [photo.jpg, photo.raw].compactMap({ $0 }) {
                guard names.insert(file.name.uppercased()).inserted else {
                    throw SyncError.badRequest("duplicate file name \(file.name)")
                }
            }
            photos.append(photo)
        }
        photos.sort { $0.stem < $1.stem }
        return SyncManifest(photos: photos)
    }

    private static func check(_ file: SyncFile, stem: String, extensions: Set<String>, kind: String) throws {
        guard plainComponent(file.name) else { throw SyncError.badRequest("invalid file name \(file.name)") }
        let url = URL(fileURLWithPath: "/").appendingPathComponent(file.name)
        guard extensions.contains(url.pathExtension.uppercased()) else {
            throw SyncError.badRequest("\(file.name) does not have a configured \(kind) extension")
        }
        guard url.deletingPathExtension().lastPathComponent.uppercased() == stem else {
            throw SyncError.badRequest("\(file.name) does not belong to stem \(stem)")
        }
        guard file.size > 0, file.size <= maxFileBytes else {
            throw SyncError.badRequest("\(file.name): size must be 1…\(maxFileBytes) bytes")
        }
        guard SyncHash.isValid(file.sha256) else {
            throw SyncError.badRequest("\(file.name): sha256 must be 64 lowercase hex digits")
        }
        guard file.mtimeNs >= 0 else { throw SyncError.badRequest("\(file.name): mtime_ns must not be negative") }
    }

    /// Cheap structural JPEG validation without an image library: starts with
    /// SOI (`FF D8`), ends with EOI (`FF D9`), valid marker framing, a SOF
    /// marker with dimensions in `1...maxPixel`, and at least one framed SOS
    /// (`FF DA`) followed by non-empty entropy-coded scan data before EOI.
    public static func isValidPreviewJPEG(_ data: Data, maxPixel: Int = PreviewStore.maxPixel) -> Bool {
        let count = data.count
        guard count >= 4 else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard bytes[0] == 0xFF, bytes[1] == 0xD8,
                  bytes[count - 2] == 0xFF, bytes[count - 1] == 0xD9 else {
                return false
            }
            var i = 2
            var foundSOF = false
            var foundSOS = false
            var hasScanData = false
            while i < count {
                guard bytes[i] == 0xFF else { return false }
                while i < count && bytes[i] == 0xFF { i += 1 }
                guard i < count else { return false }
                let marker = bytes[i]
                i += 1
                if marker == 0x00 || marker == 0xD8 { return false }
                if marker == 0xD9 {
                    return foundSOF && foundSOS && hasScanData && i == count
                }
                if marker == 0x01 || (0xD0...0xD7).contains(marker) {
                    continue
                }
                guard i + 2 <= count else { return false }
                let segLen = (Int(bytes[i]) << 8) | Int(bytes[i + 1])
                guard segLen >= 2, i + segLen <= count else { return false }
                if marker == 0xDA {
                    guard foundSOF, segLen >= 6 else { return false }
                    let components = Int(bytes[i + 2])
                    guard components >= 1, segLen == 6 + 2 * components else { return false }
                    i += segLen
                    foundSOS = true
                    var scanBytes = 0
                    while i < count {
                        if bytes[i] != 0xFF {
                            scanBytes += 1
                            i += 1
                            continue
                        }
                        let markerStart = i
                        while i < count && bytes[i] == 0xFF { i += 1 }
                        guard i < count else { return false }
                        let next = bytes[i]
                        if next == 0x00 {
                            scanBytes += 1
                            i += 1
                            continue
                        }
                        if (0xD0...0xD7).contains(next) {
                            i += 1
                            continue
                        }
                        i = markerStart
                        break
                    }
                    guard scanBytes > 0 else { return false }
                    hasScanData = true
                    continue
                }
                if isSOFMarker(marker) {
                    guard segLen >= 8 else { return false }
                    let height = (Int(bytes[i + 3]) << 8) | Int(bytes[i + 4])
                    let width = (Int(bytes[i + 5]) << 8) | Int(bytes[i + 6])
                    let components = Int(bytes[i + 7])
                    guard components >= 1, segLen == 8 + 3 * components,
                          (1...maxPixel).contains(width),
                          (1...maxPixel).contains(height) else {
                        return false
                    }
                    foundSOF = true
                }
                i += segLen
            }
            return false
        }
    }

    private static func isSOFMarker(_ marker: UInt8) -> Bool {
        switch marker {
        case 0xC0...0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF:
            return true
        default:
            return false
        }
    }

    // MARK: - Paths & safe I/O

    static func incomingRoot(cfg: PCConfig) throws -> URL {
        let inbox = PCConfig.expandHome(cfg.paths.inbox)
        guard inbox.utf8.first == UInt8(ascii: "/") else {
            throw SyncError.failure("inbox path is not absolute")
        }
        return URL(fileURLWithPath: inbox).deletingLastPathComponent().appendingPathComponent(folderName)
    }

    /// Opens an existing real, non-symlink directory, or returns nil on ENOENT.
    private static func openExistingDirectory(_ url: URL) throws -> FinalizeDirectory? {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            if errno == ENOENT { return nil }
            throw SyncError.failure("cannot stat \(url.lastPathComponent)")
        }
        guard st.st_mode & S_IFMT == S_IFDIR else {
            throw SyncError.failure("\(url.lastPathComponent) is not a real directory")
        }
        do { return try FinalizeDirectory(url) } catch {
            throw SyncError.failure("\(url.lastPathComponent) is not a real directory")
        }
    }

    /// Creates (if needed) and pins a real, non-symlink directory.
    private static func ensureDirectory(_ url: URL) throws -> FinalizeDirectory {
        if mkdir(url.path, 0o755) != 0, errno != EEXIST {
            throw SyncError.failure("cannot create \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        do { return try FinalizeDirectory(url) } catch {
            throw SyncError.failure("\(url.lastPathComponent) is not a real directory")
        }
    }

    private static func existingIncomingDirectory(cfg: PCConfig, date: String) throws -> FinalizeDirectory? {
        guard validDate(date) else { return nil }
        guard let root = try openExistingDirectory(try incomingRoot(cfg: cfg)) else { return nil }
        do {
            return try root.openExistingChildDirectory(date)
        } catch {
            throw SyncError.failure("\(date) is not a real directory")
        }
    }

    private static func incomingDirectory(cfg: PCConfig, date: String) throws -> FinalizeDirectory {
        let root = try ensureDirectory(try incomingRoot(cfg: cfg))
        do {
            return try root.ensureChildDirectory(date)
        } catch {
            throw SyncError.failure("\(date) is not a real directory")
        }
    }

    /// Empties `<parent of inbox>/.photocull-incoming/<date>/` — this date's
    /// manifest, partial uploads and receipts — after a server Finalize moved
    /// the session (docs/REMOTE-CULL.md §8). A missing folder is a no-op; a
    /// symlinked or non-directory staging folder is refused like every other
    /// read and write here.
    ///
    /// Takes the same directory flock `saveManifest` takes, and never unlinks a
    /// per-file `.lock` file: a concurrent retry must contend on the same inode
    /// (`acquireFileLock`). A date that was synced therefore keeps an otherwise
    /// empty staging folder holding only those locks; it is inert, because the
    /// finalized marker refuses every later upload for the date.
    public static func removeIncoming(cfg: PCConfig, date: String) throws {
        guard plainComponent(date) else { throw SyncError.badRequest("invalid date") }
        guard let root = try openExistingDirectory(try incomingRoot(cfg: cfg)) else { return }
        let staged: FinalizeDirectory
        do {
            guard let existing = try root.openExistingChildDirectory(date) else { return }
            staged = existing
        } catch {
            throw SyncError.failure("\(date) is not a real directory")
        }
        guard directoryFlock(staged.fd, LOCK_EX) == 0 else {
            throw SyncError.failure("cannot lock upload staging for \(date)")
        }
        defer { _ = directoryFlock(staged.fd, LOCK_UN) }
        // A fresh open file description gives readdir its own offset.
        let fd = dup(staged.fd)
        guard fd >= 0, let stream = fdopendir(fd) else {
            if fd >= 0 { close(fd) }
            throw SyncError.failure("cannot enumerate upload staging \(date)")
        }
        defer { closedir(stream) }
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
            }
            if name == "." || name == ".." || name.hasSuffix(".lock") { continue }
            _ = unlinkat(staged.fd, name, 0)
        }
        if unlinkat(root.fd, date, AT_REMOVEDIR) != 0, errno != ENOTEMPTY {
            throw finalizePOSIX("remove upload staging \(date)")
        }
    }

    /// Takes the cooperative session flock for a write, retrying briefly so a
    /// phone's millisecond-long sidecar save does not reject a finished upload
    /// with 409. A Finalize owns the lock far longer, hence the 409 at the
    /// deadline.
    ///
    /// Lock order is staging → session wherever a write takes both (an upload's
    /// `finish` and `saveManifest`), so neither can deadlock against
    /// `removeIncoming`, which takes only the staging folder.
    static func lockSession(_ dir: FinalizeDirectory, date: String) throws -> FinalizeDirectory {
        let deadline = Date().addingTimeInterval(SessionStore.lockRetryWindow)
        while true {
            do {
                return try FinalizeDirectory(dir.url, lock: true)
            } catch let error as FinalizeSafetyError where error.lockContention {
                guard Date() < deadline else { throw SyncError.conflict("session \(date) is locked; retry") }
                Thread.sleep(forTimeInterval: SessionStore.lockRetryInterval)
            } catch {
                throw SyncError.conflict("session \(date) is unavailable; retry")
            }
        }
    }

    /// `<parent of inbox>/.photocull-finalized`.
    static func finalizedRoot(cfg: PCConfig) throws -> URL {
        URL(fileURLWithPath: try incomingRoot(cfg: cfg).deletingLastPathComponent().path)
            .appendingPathComponent(finalizedFolderName)
    }

    /// Whether a server-side Finalize already moved `date`. Reads the durable
    /// marker directly: a symlinked record folder or marker still counts as
    /// finalized (that is the safe answer), and only ENOENT means "not yet".
    public static func isFinalized(cfg: PCConfig, date: String) throws -> Bool {
        guard plainComponent(date) else { return false }
        let root = try finalizedRoot(cfg: cfg)
        var st = stat()
        if lstat(root.appendingPathComponent(date).path, &st) == 0 { return true }
        guard errno == ENOENT else {
            throw SyncError.failure("cannot inspect the finalized record for \(date)")
        }
        return false
    }

    /// Every write for a finalized date is a 409 that names the reason, so a
    /// Mac pass can skip it instead of failing (§7).
    public static func refuseFinalized(cfg: PCConfig, date: String) throws {
        guard try isFinalized(cfg: cfg, date: date) else { return }
        throw finalizedError(date)
    }

    /// The documented 409 for a finalized date, shared with `SyncUpload.finish`,
    /// which checks the marker again from under the session lock.
    static func finalizedError(_ date: String) -> SyncError {
        .finalized("session \(date) was finalized on this server; "
            + "nothing more can be uploaded for it")
    }

    /// Writes the durable marker that `isFinalized` reads. Idempotent, and
    /// refuses a symlinked record folder or marker like every other write here.
    public static func markFinalized(cfg: PCConfig, date: String) throws {
        guard plainComponent(date) else { throw SyncError.badRequest("invalid date") }
        let root: FinalizeDirectory
        do {
            root = try ensureDirectory(try finalizedRoot(cfg: cfg))
        } catch {
            throw SyncError.failure("cannot create the finalized record folder: \(error)")
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(FinalizedRecord(finalizedAt: Int64(Date().timeIntervalSince1970 * 1000)))
        } catch {
            throw SyncError.failure("cannot encode the finalized record for \(date)")
        }
        do {
            try writeAtomicFile(data, name: date, in: root)
        } catch {
            throw SyncError.failure("cannot record \(date) as finalized: \(error)")
        }
        // The marker's bytes are flushed by `writeAtomicFile`; the folder has to
        // be flushed too, or a power cut can lose the rename and let the Mac
        // recreate the session this date was finalized to protect (§7).
        guard fsync(root.fd) == 0 else {
            throw SyncError.failure("cannot record \(date) as finalized: the record folder was not flushed")
        }
    }

    struct FinalizedRecord: Codable {
        /// Unix milliseconds, for an operator wondering when a date moved.
        let finalizedAt: Int64
        private enum CodingKeys: String, CodingKey { case finalizedAt = "finalized_at" }
    }

    private static func existingSessionDirectory(cfg: PCConfig, date: String) throws -> FinalizeDirectory? {
        guard let inbox = try openExistingDirectory(Library.inboxFolder(cfg: cfg, date: "")) else { return nil }
        do {
            return try inbox.openExistingChildDirectory(date)
        } catch {
            throw SyncError.failure("\(date) is not a real directory")
        }
    }

    private static func ensureSessionDirectory(cfg: PCConfig, date: String) throws -> FinalizeDirectory {
        guard let inbox = try openExistingDirectory(Library.inboxFolder(cfg: cfg, date: "")) else {
            throw SyncError.failure("the inbox folder does not exist on this host")
        }
        do {
            return try inbox.ensureChildDirectory(date)
        } catch {
            throw SyncError.failure("\(date) is not a real directory")
        }
    }

    /// The session folder; created only from a manifest, never from a file upload.
    private static func sessionURL(cfg: PCConfig, date: String) -> URL {
        Library.inboxFolder(cfg: cfg, date: date)
    }

    /// Reads a regular non-symlink file inside a pinned directory, returning
    /// nil on ENOENT. Refuses symlinks and oversized files.
    static func readRegularFile(in dir: FinalizeDirectory, name: String, maxBytes: Int) throws -> Data? {
        let fd = openat(dir.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw SyncError.failure("\(name) is not a readable regular file")
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            throw SyncError.failure("\(name) is not a regular file")
        }
        guard st.st_size <= maxBytes else {
            throw SyncError.tooLarge("\(name) exceeds maximum size")
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR { continue }; throw SyncError.failure("cannot read \(name)") }
            if n == 0 { break }
            guard data.count + n <= maxBytes else {
                throw SyncError.tooLarge("\(name) exceeds maximum size")
            }
            data.append(contentsOf: buffer.prefix(n))
        }
        return data
    }

    /// Atomically writes a regular file inside a pinned directory, refusing to
    /// overwrite a symlink.
    static func writeAtomicFile(_ data: Data, name: String, in dir: FinalizeDirectory) throws {
        var st = stat()
        if fstatat(dir.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            guard st.st_mode & S_IFMT == S_IFREG else {
                throw SyncError.failure("\(name) is not a regular file")
            }
        } else if errno != ENOENT {
            throw SyncError.failure("cannot stat \(name)")
        }
        let tempName = ".tmp.\(UUID().uuidString)"
        let fd = openat(dir.fd, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SyncError.failure("cannot create temp file for \(name)") }
        var committed = false
        defer {
            close(fd)
            if !committed { _ = unlinkat(dir.fd, tempName, 0) }
        }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = posixWrite(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if n < 0 { if errno == EINTR { continue }; throw SyncError.failure("cannot write \(name)") }
                guard n > 0 else { throw SyncError.failure("short write for \(name)") }
                offset += n
            }
        }
        guard fsync(fd) == 0 else { throw SyncError.failure("cannot flush \(name)") }
        guard renameat(dir.fd, tempName, dir.fd, name) == 0 else {
            throw SyncError.failure("cannot rename \(name)")
        }
        committed = true
    }

    // MARK: - Same-stem collision checks

    /// Groups every non-dot, non-directory photo file in `dir` by
    /// `(uppercased stem, kind)`, with filenames sorted alphabetically.
    static func scanStemKinds(in dir: FinalizeDirectory, cfg: PCConfig) throws -> [StemKind: [String]] {
        try dir.verifyVisible()
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: dir.url, includingPropertiesForKeys: nil)
        } catch {
            throw SyncError.failure("cannot read session folder \(dir.url.lastPathComponent)")
        }
        var map: [StemKind: [String]] = [:]
        let sortedNames = entries.map(\.lastPathComponent).sorted {
            $0.utf8.lexicographicallyPrecedes($1.utf8)
        }
        for name in sortedNames {
            if name.utf8.first == UInt8(ascii: ".") { continue }
            var st = stat()
            guard fstatat(dir.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            if st.st_mode & S_IFMT == S_IFDIR { continue }
            guard let kind = fileKind(of: name, cfg: cfg) else { continue }
            let key = StemKind(stem: uppercasedStem(of: name), kind: kind)
            map[key, default: []].append(name)
        }
        return map
    }

    /// Other files in `dir` sharing the same case-insensitive stem and same
    /// kind (JPG or RAW) as `fileName`, compared by exact filename UTF-8 bytes
    /// so canonically equivalent Linux filenames (e.g. NFC vs NFD) collide.
    static func collidingFiles(for fileName: String, in dir: FinalizeDirectory, cfg: PCConfig) throws -> [String] {
        guard let kind = fileKind(of: fileName, cfg: cfg) else { return [] }
        let key = StemKind(stem: uppercasedStem(of: fileName), kind: kind)
        let byStemKind = try scanStemKinds(in: dir, cfg: cfg)
        return (byStemKind[key] ?? []).filter { !exactBytesEqual($0, fileName) }
    }

    // MARK: - Manifest

    /// Creates the session folder for decisions. Manifests may grow, but
    /// existing declarations are immutable, including during an upload.
    public static func saveManifest(_ manifest: SyncManifest, cfg: PCConfig, date: String) throws -> SyncSessionState {
        try requireDate(date)
        try refuseFinalized(cfg: cfg, date: date)
        let manifest = try validated(manifest, cfg: cfg)
        let sessionDir = try ensureSessionDirectory(cfg: cfg, date: date)
        let incoming = try incomingDirectory(cfg: cfg, date: date)
        guard directoryFlock(incoming.fd, LOCK_EX) == 0 else {
            throw SyncError.failure("cannot lock manifest for \(date)")
        }
        let merged: SyncManifest
        do {
            defer { _ = directoryFlock(incoming.fd, LOCK_UN) }
            // Adding a stem is a session change, so it is written under the
            // session lock too: a server-side Finalize reads this manifest under
            // that lock before it moves anything (§8), and a stem landing after
            // that read would be archived as a keep nobody decided. Staging
            // first, then session — the same order as `SyncUpload.finish`.
            let session = try lockSession(sessionDir, date: date)
            defer { session.releaseLock() }
            // Recheck the finalized marker and folder visibility under both
            // locks so a PUT that raced Finalize cannot reopen a finalized date.
            try refuseFinalized(cfg: cfg, date: date)
            try sessionDir.verifyVisible()
            guard session.identity.sameObject(sessionDir.identity) else {
                throw SyncError.conflict("session \(date) changed; retry")
            }
            let previous = try readManifestWithBytes(in: incoming, cfg: cfg)?.manifest
            var photos = Dictionary(uniqueKeysWithValues: (previous?.photos ?? []).map { ($0.stem, $0) })
            for var photo in manifest.photos {
                if let old = photos[photo.stem] {
                    guard (old.jpg == nil || photo.jpg == nil || sameDeclaredFile(old.jpg, photo.jpg)),
                          (old.raw == nil || photo.raw == nil || sameDeclaredFile(old.raw, photo.raw)) else {
                        throw SyncError.conflict("the manifest already declares different files for \(photo.stem)")
                    }
                    photo.jpg = photo.jpg ?? old.jpg
                    photo.raw = photo.raw ?? old.raw
                }
                photos[photo.stem] = photo
            }
            merged = try validated(SyncManifest(photos: Array(photos.values)), cfg: cfg)
            if !sameManifest(merged, previous) {
                let data: Data
                do { data = try JSONEncoder().encode(merged) } catch {
                    throw SyncError.failure("cannot encode manifest for \(date)")
                }
                guard data.count <= maxManifestBytes else { throw SyncError.tooLarge("manifest too large") }
                try writeAtomicFile(data, name: manifestName, in: incoming)
            }
        }
        return try state(cfg: cfg, date: date, manifest: merged, incoming: incoming, session: sessionDir)
    }

    /// The stored, re-validated manifest, or nil when this date has none.
    /// Throws `SyncError.failure` if `.photocull-incoming`, `<date>`, or
    /// `manifest.json` is a symlink, unreadable, or invalid.
    public static func manifest(cfg: PCConfig, date: String) throws -> SyncManifest? {
        try manifestWithBytes(cfg: cfg, date: date)?.manifest
    }

    /// Stored manifest plus its raw bytes (for folding into session `rev`).
    public static func manifestWithBytes(cfg: PCConfig, date: String) throws -> (manifest: SyncManifest, bytes: Data)? {
        guard let incoming = try existingIncomingDirectory(cfg: cfg, date: date) else { return nil }
        return try readManifestWithBytes(in: incoming, cfg: cfg)
    }

    private static func readManifestWithBytes(in incoming: FinalizeDirectory,
                                              cfg: PCConfig) throws -> (manifest: SyncManifest, bytes: Data)? {
        guard let data = try readRegularFile(in: incoming, name: manifestName, maxBytes: maxManifestBytes) else {
            return nil
        }
        let decoded: SyncManifest
        do {
            decoded = try JSONDecoder().decode(SyncManifest.self, from: data)
        } catch {
            throw SyncError.failure("stored manifest is unreadable")
        }
        do {
            return (try validated(decoded, cfg: cfg), data)
        } catch {
            throw SyncError.failure("stored manifest is invalid: \(error)")
        }
    }

    static func nameDigest(_ name: String) -> String { SyncHash.hex(Data(name.utf8)) }

    struct Receipt: Codable {
        let sha256: String
        let stamp: SyncHash.FileStamp
    }

    static func receiptName(_ file: SyncFile) -> String {
        nameDigest(file.name) + ".verified"
    }

    static func readReceipt(for file: SyncFile, in incoming: FinalizeDirectory) throws -> Receipt? {
        guard let data = try readRegularFile(in: incoming, name: receiptName(file), maxBytes: 4096) else {
            return nil
        }
        return try? JSONDecoder().decode(Receipt.self, from: data)
    }

    /// Union of on-disk photos (`presentPairs` + `orphanRAWs`) and manifest
    /// declarations (including JPG-only, JPG+RAW, and RAW-only stems). Absent
    /// files are given their future inbox URLs; nothing is created.
    public static func sessionPhotos(cfg: PCConfig, date: String,
                                     presentPairs: [FilePair], orphanRAWs: [URL],
                                     manifest: SyncManifest?) -> [SyncSessionPhoto] {
        let folder = sessionURL(cfg: cfg, date: date)
        var byStem: [String: SyncSessionPhoto] = [:]
        for pair in presentPairs {
            byStem[pair.stem] = SyncSessionPhoto(stem: pair.stem, jpg: pair.jpg, raw: pair.raw)
        }
        for raw in orphanRAWs {
            let stem = raw.deletingPathExtension().lastPathComponent.uppercased()
            if byStem[stem] == nil {
                byStem[stem] = SyncSessionPhoto(stem: stem, jpg: nil, raw: raw)
            }
        }
        if let manifest {
            for photo in manifest.photos {
                guard plainComponent(photo.stem) else { continue }
                let declaredJPG = photo.jpg.flatMap { plainComponent($0.name) ? $0 : nil }
                let declaredRAW = photo.raw.flatMap { plainComponent($0.name) ? $0 : nil }
                guard declaredJPG != nil || declaredRAW != nil else { continue }
                if var entry = byStem[photo.stem] {
                    if entry.jpg == nil, let jpg = declaredJPG {
                        entry.jpg = folder.appendingPathComponent(jpg.name)
                        entry.declaredPreviewSource = jpg
                    } else if let jpg = declaredJPG,
                              let diskJPG = entry.jpg?.lastPathComponent,
                              exactBytesEqual(diskJPG, jpg.name) {
                        entry.declaredPreviewSource = jpg
                    }
                    if entry.raw == nil, let raw = declaredRAW {
                        entry.raw = folder.appendingPathComponent(raw.name)
                        if entry.jpg == nil { entry.declaredPreviewSource = raw }
                    } else if entry.jpg == nil, let raw = declaredRAW,
                              let diskRAW = entry.raw?.lastPathComponent,
                              exactBytesEqual(diskRAW, raw.name) {
                        entry.declaredPreviewSource = raw
                    }
                    byStem[photo.stem] = entry
                } else {
                    byStem[photo.stem] = SyncSessionPhoto(
                        stem: photo.stem,
                        jpg: declaredJPG.map { folder.appendingPathComponent($0.name) },
                        raw: declaredRAW.map { folder.appendingPathComponent($0.name) },
                        declaredPreviewSource: declaredJPG ?? declaredRAW)
                }
            }
        }
        return byStem.keys.sorted().compactMap { byStem[$0] }
    }

    // MARK: - Status

    public static func state(cfg: PCConfig, date: String) throws -> SyncSessionState {
        try requireDate(date)
        guard let incoming = try existingIncomingDirectory(cfg: cfg, date: date),
              let manifest = try readManifestWithBytes(in: incoming, cfg: cfg)?.manifest else {
            throw SyncError.notFound("no manifest for session \(date)")
        }
        let session = try existingSessionDirectory(cfg: cfg, date: date)
        return try state(cfg: cfg, date: date, manifest: manifest, incoming: incoming, session: session)
    }

    /// Where one manifest-declared file stands, from the same facts `GET
    /// /api/sync/sessions/{date}` reports.
    private static func fileState(_ file: SyncFile, in session: FinalizeDirectory?,
                                  incoming: FinalizeDirectory,
                                  stemKinds: [StemKind: [String]], cfg: PCConfig) throws -> SyncFileState {
        guard plainComponent(file.name) else {
            throw SyncError.failure("invalid file name in manifest")
        }
        var st = stat()
        if let session, fstatat(session.fd, file.name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            let receipt = try readReceipt(for: file, in: incoming)
            let receiptMatches = st.st_mode & S_IFMT == S_IFREG
                && receipt?.sha256 == file.sha256
                && receipt?.stamp == SyncHash.FileStamp(st)
            // Never report complete when another same-stem file of the same
            // kind exists in the session folder (including Unicode-equivalent
            // byte-distinct names on Linux).
            let siblings = fileKind(of: file.name, cfg: cfg)
                .flatMap { stemKinds[StemKind(stem: uppercasedStem(of: file.name), kind: $0)] } ?? []
            let unshadowed = siblings.count == 1 && exactBytesEqual(siblings[0], file.name)
            let committed = receiptMatches && unshadowed
            return SyncFileState(name: file.name, state: committed ? .complete : .present,
                                 received: committed ? file.size : 0)
        }
        if fstatat(incoming.fd, nameDigest(file.name) + ".part", &st, AT_SYMLINK_NOFOLLOW) == 0,
           st.st_mode & S_IFMT == S_IFREG {
            return SyncFileState(name: file.name, state: .partial, received: Int64(st.st_size))
        }
        return SyncFileState(name: file.name, state: .missing, received: 0)
    }

    /// Names of manifest-declared files that are not yet `complete` in the
    /// session folder — missing, partial, or present but unverified. Empty when
    /// this date has no manifest, which is the case for a session that never
    /// synced. A server-side Finalize refuses to move such a session (§8).
    ///
    /// `manifest` is the one the caller already read under the session lock, so
    /// the plan and this check cannot disagree about which declarations exist.
    ///
    /// A declared RAW is not waited for when its stem is in `rejectedStems`:
    /// §7 never uploads the RAW of a photo decided `reject`, because the Mac
    /// keeps that original. Only the RAW is excused — the JPG of a rejected
    /// photo is still required, and so is every file of a keep or undecided
    /// photo. Callers pass the decisions from the snapshot they already hold
    /// under the session lock, never from a separate read (§8).
    static func arrivingFiles(cfg: PCConfig, date: String, manifest: SyncManifest?,
                              skippingRAWsOf rejectedStems: Set<String> = []) throws -> [String] {
        guard let manifest, let incoming = try existingIncomingDirectory(cfg: cfg, date: date) else {
            return []
        }
        let excused = Set(manifest.photos.filter { rejectedStems.contains($0.stem) }
            .compactMap { $0.raw?.name })
        let session = try existingSessionDirectory(cfg: cfg, date: date)
        let stemKinds = try session.map { try scanStemKinds(in: $0, cfg: cfg) } ?? [:]
        return try manifest.files.filter { !excused.contains($0.name) }.compactMap { file in
            try fileState(file, in: session, incoming: incoming, stemKinds: stemKinds, cfg: cfg)
                .state == .complete ? nil : file.name
        }
    }

    private static func state(cfg: PCConfig, date: String, manifest: SyncManifest,
                              incoming: FinalizeDirectory, session: FinalizeDirectory?) throws -> SyncSessionState {
        let stemKinds = try session.map { try scanStemKinds(in: $0, cfg: cfg) } ?? [:]
        let files: [SyncFileState] = try manifest.files.map {
            try fileState($0, in: session, incoming: incoming, stemKinds: stemKinds, cfg: cfg)
        }
        // Use the exact same source-selection rule as session detail and
        // preview serving, so status never disagrees with what gets served.
        let present: (pairs: [FilePair], orphanRAWs: [URL])
        if let session {
            present = (try? FilePairs.scan(folder: session.url,
                                           jpgExts: cfg.jpgExtSet,
                                           rawExts: cfg.rawExtSet)) ?? ([], [])
        } else {
            present = ([], [])
        }
        let resolvedByStem = Dictionary(
            sessionPhotos(cfg: cfg, date: date,
                          presentPairs: present.pairs,
                          orphanRAWs: present.orphanRAWs,
                          manifest: manifest).map { ($0.stem, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var previews: [String] = []
        for photo in manifest.photos {
            guard let item = resolvedByStem[photo.stem],
                  let sourceURL = item.previewSourceURL else { continue }
            let current: Bool
            do {
                current = try PreviewStore.isCurrent(cfg: cfg, date: date, stem: item.stem,
                                                     source: sourceURL, declared: item.declaredPreviewSource)
            } catch {
                throw SyncError.failure("cannot check preview cache: \(error)")
            }
            if current { previews.append(photo.stem) }
        }
        // Derived data, and only for the Mac's own bookkeeping: an unreadable
        // edits folder must not fail the status every other route needs.
        let stored = ((try? edits(cfg: cfg, date: date)) ?? []).map(\.stem)
        return SyncSessionState(date: date, previews: previews, edits: stored, files: files)
    }

    // MARK: - Previews

    /// Stores a Mac-rendered preview for a manifest photo, stamped with the
    /// manifest's preview source (JPG, or RAW for a RAW-only photo) so it
    /// stays valid once the original arrives.
    public static func storePreview(_ jpeg: Data, cfg: PCConfig, date: String, stem: String) throws {
        try requireDate(date)
        try refuseFinalized(cfg: cfg, date: date)
        guard plainComponent(stem) else {
            throw SyncError.notFound("unknown photo \(stem) in the manifest for \(date)")
        }
        guard let manifest = try manifest(cfg: cfg, date: date),
              let photo = manifest.photos.first(where: { $0.stem == stem.uppercased() }),
              let previewSource = photo.previewSource else {
            throw SyncError.notFound("unknown photo \(stem) in the manifest for \(date)")
        }
        guard isValidPreviewJPEG(jpeg, maxPixel: PreviewStore.maxPixel) else {
            throw SyncError.badRequest("preview must be a valid JPEG with dimensions 1…\(PreviewStore.maxPixel) px")
        }
        do {
            try PreviewStore.store(cfg: cfg, date: date, stem: photo.stem, jpeg: jpeg, source: previewSource)
            if let incoming = try existingIncomingDirectory(cfg: cfg, date: date),
               let session = try existingSessionDirectory(cfg: cfg, date: date),
               try collidingFiles(for: previewSource.name, in: session, cfg: cfg).isEmpty,
               let receipt = try readReceipt(for: previewSource, in: incoming) {
                let source = session.url.appendingPathComponent(previewSource.name)
                if receipt.sha256 == previewSource.sha256,
                   receipt.stamp == (try? SyncHash.stamp(fileAt: source.path)) {
                    PreviewStore.adoptSource(cfg: cfg, date: date, stem: photo.stem,
                                             declared: previewSource, source: source)
                }
            }
        } catch let error as SyncError {
            throw error
        } catch {
            throw SyncError.failure("cannot store preview: \(error)")
        }
    }

    // MARK: - Rendered edited keepers

    /// One stem's rendered edited keeper as this host holds it (§7).
    public struct SyncEdit: Sendable, Equatable {
        public var stem: String
        public var url: URL

        public init(stem: String, url: URL) {
            self.stem = stem; self.url = url
        }
    }

    /// `<parent of inbox>/.photocull-edits` — never inside the inbox.
    public static func editsRoot(cfg: PCConfig) throws -> URL {
        URL(fileURLWithPath: try incomingRoot(cfg: cfg).deletingLastPathComponent().path)
            .appendingPathComponent(editsFolderName)
    }

    /// The render and its fingerprint suffixes. Both are appended to the stem,
    /// so the stem limit has to fit the longer one (`maxEditStemBytes`).
    static let editSuffix = "-edit.jpg"
    static let fingerprintSuffix = "-edit.json"

    /// The render's file name for `stem`. Renders are named for the inbox stem,
    /// like the Mac's own cache, so a collision-suffixed archive name (§10) can
    /// never attach an edit to another photo.
    static func editName(_ stem: String) -> String { stem.uppercased() + editSuffix }

    /// The render's fingerprint file name: what the Mac rendered `stem` with,
    /// stored beside the JPEG so a server-side Finalize can refuse a render the
    /// session has moved past (§8).
    static func editFingerprintName(_ stem: String) -> String { stem.uppercased() + fingerprintSuffix }

    /// What a stored render describes (docs/REMOTE-CULL.md §7). The Mac sends
    /// `rotation` with the render; crop and tilt never leave it, so the host can
    /// only check the field both sides share — see `editedKeeperRender`.
    struct EditFingerprint: Codable, Sendable, Equatable {
        /// Quarter turns (0…3) the render was made with.
        var rotation: Int
    }

    /// The edits this host holds for `date`, by ascending stem. Only regular,
    /// non-symlink `<STEM>-edit.jpg` entries inside a real date folder count.
    public static func edits(cfg: PCConfig, date: String) throws -> [SyncEdit] {
        guard validDate(date) else { return [] }
        guard let root = try openExistingDirectory(try editsRoot(cfg: cfg)) else { return [] }
        let folder: FinalizeDirectory?
        do {
            folder = try root.openExistingChildDirectory(date)
        } catch {
            throw SyncError.failure("\(date) is not a real directory")
        }
        guard let folder else { return [] }
        try folder.verifyVisible()
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.url.path)
        } catch {
            throw SyncError.failure("cannot read the edits for \(date)")
        }
        let suffix = editSuffix
        var found: [SyncEdit] = []
        // Exact match, like the name `storeEdit` and `withdrawEdit` use: a
        // hand-placed `-edit.JPG` is not this host's render and is not listed.
        for name in names where name.hasSuffix(suffix) {
            let stem = String(name.dropLast(suffix.count))
            guard plainComponent(stem) else { continue }
            var st = stat()
            guard fstatat(folder.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  st.st_mode & S_IFMT == S_IFREG else { continue }
            found.append(SyncEdit(stem: stem, url: folder.url.appendingPathComponent(name)))
        }
        return found.sorted { $0.stem.utf8.lexicographicallyPrecedes($1.stem.utf8) }
    }

    /// Stores an edited keeper the Mac rendered from its own sidecar (§7).
    /// Compatibility-only for older servers: a host that renders its own edits
    /// at Finalize overwrites or prunes these from the authoritative sidecar (§8).
    ///
    /// The stem must be a JPG the manifest declares, so an edit can only ever
    /// describe a photo this session really holds. `renderedRotation` is the
    /// rotation the render was made with; it is stored beside the JPEG (after
    /// it, so the pair never describes an older render) for the server-side
    /// Finalize's staleness check. Without it the render is still stored — the
    /// Immich hand-off can use it — but the archive keeps the original JPG
    /// (`editedKeeperRender`).
    ///
    /// Written atomically, like every other derived file here; a symlinked
    /// folder or file is refused.
    public static func storeEdit(_ jpeg: Data, cfg: PCConfig, date: String, stem: String,
                                 renderedRotation: Int? = nil) throws {
        try requireDate(date)
        // Ahead of every other validation so a finalized date always answers
        // 409 `finalized`, whatever the stem or body; re-checked under the
        // session lock below.
        try refuseFinalized(cfg: cfg, date: date)
        let stem = try editStem(stem, cfg: cfg, date: date)
        guard jpeg.count <= maxEditBytes else {
            throw SyncError.tooLarge("edit is larger than \(maxEditBytes) bytes")
        }
        guard isValidPreviewJPEG(jpeg, maxPixel: maxEditPixel) else {
            throw SyncError.badRequest("edit must be a valid JPEG with dimensions 1…\(maxEditPixel) px")
        }
        do {
            // Serialized with a Finalize (and with `saveManifest`) like every
            // other write: a render must not land after a Finalize's in-lock
            // readiness check and then outlive it as an orphan folder (L1).
            let session = try lockSessionForEdit(cfg: cfg, date: date)
            defer { session?.releaseLock() }
            let folder = try ensureEditsDirectory(cfg: cfg, date: date)
            try writeAtomicFile(jpeg, name: editName(stem), in: folder)
            let fingerprintName = editFingerprintName(stem)
            if let renderedRotation {
                let normalized = ((renderedRotation % 4) + 4) % 4
                let data = try JSONEncoder().encode(EditFingerprint(rotation: normalized))
                try writeAtomicFile(data, name: fingerprintName, in: folder)
            } else {
                // A render with no fingerprint must not inherit an older one.
                var st = stat()
                if fstatat(folder.fd, fingerprintName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                    guard st.st_mode & S_IFMT == S_IFREG else {
                        throw SyncError.failure("\(fingerprintName) is not a regular file")
                    }
                    try folder.unlink(fingerprintName)
                } else if errno != ENOENT {
                    throw SyncError.failure("cannot inspect \(fingerprintName)")
                }
            }
            guard fsync(folder.fd) == 0 else {
                throw SyncError.failure("cannot flush the edits for \(date)")
            }
        } catch let error as SyncError {
            throw error
        } catch {
            throw SyncError.failure("cannot store the edit for \(stem): \(error)")
        }
    }

    /// Withdraws one stem's stored edit: its edit returned to the identity, or
    /// the photo was decided reject (§7). A missing edit is already the desired
    /// state, so a retry is free.
    public static func withdrawEdit(cfg: PCConfig, date: String, stem: String) throws {
        try requireDate(date)
        // Ahead of the stem checks, so a finalized date always answers the
        // documented 409 `finalized`.
        try refuseFinalized(cfg: cfg, date: date)
        guard plainComponent(stem) else {
            throw SyncError.notFound("unknown photo \(stem) in the manifest for \(date)")
        }
        // Serialized with a Finalize like `storeEdit` (L1).
        let session = try lockSessionForEdit(cfg: cfg, date: date)
        defer { session?.releaseLock() }
        // No render can exist under a name that does not fit one component, so
        // withdrawing it is already the desired state (L2).
        guard editName(stem).utf8.count <= 255 else { return }
        let rootURL = try editsRoot(cfg: cfg)
        guard let root = try openExistingDirectory(rootURL) else { return }
        let folder: FinalizeDirectory?
        do {
            folder = try root.openExistingChildDirectory(date)
        } catch {
            throw SyncError.failure("\(date) is not a real directory")
        }
        guard let folder else { return }
        try folder.verifyVisible()
        // The render and the fingerprint that describes it go together: a
        // leftover fingerprint must never be read as describing a later render.
        // A name too long to exist (the fingerprint of a stem at the boundary) is
        // absent, not a failure (review L1).
        for name in [editName(stem), editFingerprintName(stem)] {
            var st = stat()
            if fstatat(folder.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                guard st.st_mode & S_IFMT == S_IFREG else {
                    throw SyncError.failure("\(name) is not a regular file")
                }
                do { try folder.unlink(name) } catch {
                    throw SyncError.failure("cannot withdraw \(name)")
                }
            } else if errno != ENOENT && errno != ENAMETOOLONG {
                throw SyncError.failure("cannot inspect \(name)")
            }
        }

        // The folder is derived data: drop the date (and an empty root) once
        // its last edit went, so a date with no edits leaves nothing behind.
        if unlinkat(root.fd, date, AT_REMOVEDIR) != 0, errno != ENOENT, errno != ENOTEMPTY {
            throw SyncError.failure("cannot remove the edits for \(date)")
        }
        rmdir(rootURL.path)
    }

    /// Why a stored render cannot stand in for a stem's original JPG in the
    /// archive (docs/REMOTE-CULL.md §8).
    public enum EditRenderIssue: Error, CustomStringConvertible, Sendable, Equatable {
        /// No render stored for this stem.
        case missing
        /// A render is there but is not a readable regular file.
        case unreadable(String)
        /// The render's recorded rotation (nil: stored before a fingerprint was
        /// sent) is not the session's rotation. Crop and tilt never leave the
        /// Mac, so a changed crop is not observable here (docs §7).
        case stale(rendered: Int?, current: Int)
        /// A render can exist for this stem, but the name its fingerprint must
        /// have is longer than 255 bytes, so no fingerprint can sit beside it
        /// and the render can never be checked (review N7).
        case unverifiable

        public var description: String {
            switch self {
            case .missing:
                return "no rendered edit was uploaded"
            case .unreadable(let detail):
                return "the rendered edit is unreadable: \(detail)"
            case .stale(let rendered, let current):
                let was = rendered.map(String.init) ?? "unknown (stored without a fingerprint)"
                return "the rendered edit was made with rotation \(was), the session says \(current)"
            case .unverifiable:
                return "the rendered edit cannot be verified: the name of its fingerprint is too long"
            }
        }
    }

    /// A stored rendered edited keeper as a server-side Finalize may use it.
    public enum EditedKeeperRender: Sendable, Equatable {
        /// The JPEG to archive under the original JPG's name.
        case usable(URL)
        case unusable(EditRenderIssue)
    }

    /// Whether `stem`'s stored render (§7) may replace its original JPG in the
    /// archive (§8): it must exist as a regular non-symlink file, and the
    /// rotation the Mac rendered it with must still be the session's rotation.
    /// Anything else keeps the original: a server-hosted archived photo always
    /// has a JPG, and a possibly stale render is never archived silently.
    /// Crop and tilt are Mac-only, so a crop changed after the last sync pass
    /// is not detectable here (docs §7/§8).
    public static func editedKeeperRender(cfg: PCConfig, date: String, stem: String,
                                          rotation: Int) -> EditedKeeperRender {
        guard validDate(date), plainComponent(stem) else { return .unusable(.missing) }
        let stem = stem.uppercased()
        // The render's own name must fit: a stem the host could never store one
        // for simply has none. A stem whose fingerprint name is too long can
        // still hold a render, but never a verifiable one (review N7).
        guard editName(stem).utf8.count <= 255 else { return .unusable(.missing) }
        guard editFingerprintName(stem).utf8.count <= 255 else { return .unusable(.unverifiable) }
        let current = ((rotation % 4) + 4) % 4
        do {
            guard let root = try openExistingDirectory(try editsRoot(cfg: cfg)),
                  let folder = try root.openExistingChildDirectory(date) else {
                return .unusable(.missing)
            }
            try folder.verifyVisible()
            let name = editName(stem)
            var st = stat()
            guard fstatat(folder.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return .unusable(.missing) }
                return .unusable(.unreadable("\(editsFolderName)/\(date)/\(name)"))
            }
            guard st.st_mode & S_IFMT == S_IFREG, st.st_size > 0 else {
                return .unusable(.unreadable("\(editsFolderName)/\(date)/\(name) is not a regular file"))
            }
            guard let data = try readRegularFile(in: folder, name: editFingerprintName(stem), maxBytes: 4096),
                  let fingerprint = try? JSONDecoder().decode(EditFingerprint.self, from: data) else {
                return .unusable(.stale(rendered: nil, current: current))
            }
            guard ((fingerprint.rotation % 4) + 4) % 4 == current else {
                return .unusable(.stale(rendered: fingerprint.rotation, current: current))
            }
            return .usable(folder.url.appendingPathComponent(name))
        } catch let error as SyncError {
            return .unusable(.unreadable(error.description))
        } catch {
            return .unusable(.unreadable("\(editsFolderName)/\(date)/"))
        }
    }

    /// Drops one stem's stored render, without `withdrawEdit`'s finalized-date
    /// refusal: that call is the API's "the edit returned to the identity",
    /// this is the §9 hand-off's "the archived JPG reached Immich in its place".
    /// The date is finalized and Immich's by then, and the render is derived
    /// data: the JPG slot is filled, so a later pass must not upload the edited
    /// frame beside the original — Immich dedupes by checksum, not by name, so
    /// that would be a second JPG asset for the same photo.
    ///
    /// A missing render is already the desired state, a symlink is never
    /// followed, and the date folder (with an empty root) goes with its last
    /// render, like `removeEdits`.
    public static func removeEdit(cfg: PCConfig, date: String, stem: String) throws {
        try requireDate(date)
        let stem = stem.uppercased()
        // No render can exist under a name that is not one path component. A
        // stem at the limit can still have its render (its fingerprint is the
        // too-long name), so the loop treats that errno as absent (review L1).
        guard plainComponent(stem), editName(stem).utf8.count <= 255 else { return }
        let rootURL = try editsRoot(cfg: cfg)
        guard let root = try openExistingDirectory(rootURL) else { return }
        let folder: FinalizeDirectory?
        do {
            folder = try root.openExistingChildDirectory(date)
        } catch {
            throw SyncError.failure("\(date) is not a real directory")
        }
        guard let folder else { return }
        try folder.verifyVisible()
        // The render and the fingerprint that describes it go together: a
        // leftover fingerprint must never be read as describing a later render.
        for name in [editName(stem), editFingerprintName(stem)] {
            var st = stat()
            if fstatat(folder.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                guard st.st_mode & S_IFMT == S_IFREG else { return }
                do { try folder.unlink(name) } catch {
                    throw SyncError.failure("cannot remove \(name)")
                }
            } else if errno != ENOENT && errno != ENAMETOOLONG {
                throw SyncError.failure("cannot inspect \(name)")
            }
        }
        if unlinkat(root.fd, date, AT_REMOVEDIR) != 0, errno != ENOENT, errno != ENOTEMPTY {
            throw SyncError.failure("cannot remove the edits for \(date)")
        }
        rmdir(rootURL.path)
    }

    /// Drops one date's rendered edits — derived data, like previews. Called
    /// after the §9 hand-off confirmed every asset of the date, on a terminal
    /// Immich failure, and by a Finalize with no hand-off configured. A missing
    /// folder is a no-op; the inbox, archive and trash are never touched.
    public static func removeEdits(cfg: PCConfig, date: String) throws {
        guard plainComponent(date) else { throw SyncError.badRequest("invalid date") }
        let rootURL = try editsRoot(cfg: cfg)
        guard let root = try openExistingDirectory(rootURL) else { return }
        let folder: FinalizeDirectory?
        do {
            folder = try root.openExistingChildDirectory(date)
        } catch {
            throw SyncError.failure("\(date) is not a real directory")
        }
        guard let folder else { return }
        try folder.verifyVisible()
        // A fresh open file description gives readdir its own offset.
        let fd = dup(folder.fd)
        guard fd >= 0, let stream = fdopendir(fd) else {
            if fd >= 0 { close(fd) }
            throw SyncError.failure("cannot enumerate the edits for \(date)")
        }
        defer { closedir(stream) }
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            _ = unlinkat(folder.fd, name, 0)
        }
        if unlinkat(root.fd, date, AT_REMOVEDIR) != 0, errno != ENOENT, errno != ENOTEMPTY {
            throw SyncError.failure("cannot remove the edits for \(date)")
        }
        rmdir(rootURL.path)
    }

    /// Creates `<parent of inbox>/.photocull-edits/<date>/` for a render the
    /// host makes itself (the server's Finalize, §8), refusing a symlinked root
    /// or date folder like every other write here. Nothing else is implied: the
    /// caller writes and replaces the renders inside it.
    public static func prepareEditsDirectory(cfg: PCConfig, date: String) throws -> URL {
        try requireDate(date)
        return try ensureEditsDirectory(cfg: cfg, date: date).url
    }

    /// True when `<parent of inbox>/.photocull-edits/<date>/<name>` exists as a
    /// regular, non-symlink file inside a real date folder.
    public static func hasEditFile(cfg: PCConfig, date: String, name: String) -> Bool {
        guard validDate(date), plainComponent(name),
              let rootURL = try? editsRoot(cfg: cfg),
              let root = try? openExistingDirectory(rootURL),
              let folder = try? root.openExistingChildDirectory(date) else { return false }
        var st = stat()
        return fstatat(folder.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0
            && (st.st_mode & S_IFMT) == S_IFREG
    }

    /// Removes every entry in `<parent of inbox>/.photocull-edits/<date>/` not
    /// in `keeping`, using pinned directory descriptors (`unlinkat`, never
    /// path-based recursive removal). Drops the date folder (and an empty root)
    /// when nothing remains.
    public static func pruneEdits(cfg: PCConfig, date: String, keeping: Set<String>) throws {
        guard plainComponent(date) else { throw SyncError.badRequest("invalid date") }
        let rootURL = try editsRoot(cfg: cfg)
        guard let root = try openExistingDirectory(rootURL) else { return }
        let folder: FinalizeDirectory?
        do {
            folder = try root.openExistingChildDirectory(date)
        } catch {
            throw SyncError.failure("\(date) is not a real directory")
        }
        guard let folder else { return }
        try folder.verifyVisible()
        let fd = dup(folder.fd)
        guard fd >= 0, let stream = fdopendir(fd) else {
            if fd >= 0 { close(fd) }
            throw SyncError.failure("cannot enumerate the edits for \(date)")
        }
        defer { closedir(stream) }
        var remaining = false
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            if keeping.contains(name) {
                remaining = true
                continue
            }
            _ = unlinkat(folder.fd, name, 0)
        }
        if !remaining {
            if unlinkat(root.fd, date, AT_REMOVEDIR) != 0, errno != ENOENT, errno != ENOTEMPTY {
                throw SyncError.failure("cannot remove the edits for \(date)")
            }
            rmdir(rootURL.path)
        }
    }

    /// The uppercased stem of a manifest JPG, so an edit is only stored for a
    /// photo this session declares. Anything else is a 404, like previews.
    /// A stem too long for the render's own and its fingerprint's names is a 400:
    /// neither would fit a file-name component, so only the originals can be
    /// stored (L1).
    private static func editStem(_ stem: String, cfg: PCConfig, date: String) throws -> String {
        guard plainComponent(stem) else {
            throw SyncError.notFound("unknown photo \(stem) in the manifest for \(date)")
        }
        let wanted = stem.uppercased()
        guard plainComponent(wanted),
              let manifest = try manifest(cfg: cfg, date: date),
              manifest.photos.contains(where: { $0.stem == wanted && $0.jpg != nil }) else {
            throw SyncError.notFound("unknown photo \(stem) in the manifest for \(date)")
        }
        guard wanted.utf8.count <= maxEditStemBytes else {
            throw SyncError.badRequest("the stem is too long for an edit: <STEM>\(fingerprintSuffix) "
                + "may be at most 255 UTF-8 bytes, so stems may be at most \(maxEditStemBytes) bytes")
        }
        return wanted
    }

    /// Takes the session folder lock for an edit write or withdrawal and
    /// re-checks the finalized marker under it, like `saveManifest`: the edits
    /// folder lives outside the session folder, so without the lock a render
    /// could land after a Finalize's in-lock readiness check and leave an
    /// orphan folder (L1). Only the session folder is taken here, so the
    /// global staging → session order holds by construction. Returns nil when
    /// this host holds no session folder for `date` (a Finalize cannot be in
    /// flight without one); the marker check is then all a write needs. The
    /// caller releases the lock.
    private static func lockSessionForEdit(cfg: PCConfig, date: String) throws -> FinalizeDirectory? {
        guard let session = try existingSessionDirectory(cfg: cfg, date: date) else {
            try refuseFinalized(cfg: cfg, date: date)
            return nil
        }
        let locked = try lockSession(session, date: date)
        do {
            guard locked.identity.sameObject(session.identity) else {
                throw SyncError.conflict("session \(date) changed; retry")
            }
            try refuseFinalized(cfg: cfg, date: date)
        } catch {
            locked.releaseLock()
            throw error
        }
        return locked
    }

    private static func ensureEditsDirectory(cfg: PCConfig, date: String) throws -> FinalizeDirectory {
        guard validDate(date) else { throw SyncError.notFound("unknown session \(date)") }
        let root = try ensureDirectory(try editsRoot(cfg: cfg))
        do {
            return try root.ensureChildDirectory(date)
        } catch {
            throw SyncError.failure("\(date) is not a real directory")
        }
    }

    // MARK: - Originals

    /// Acquires a stable per-file flock in staging. Lock files are never
    /// unlinked, so concurrent retries contend on the same inode.
    private static func acquireFileLock(in incoming: FinalizeDirectory, fileName: String) throws -> Int32 {
        let lockName = nameDigest(fileName) + ".lock"
        for _ in 0..<2 {
            let fd = openat(incoming.fd, lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw SyncError.failure("cannot open lock file for \(fileName)") }
            guard directoryFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let code = errno
                close(fd)
                if code == EWOULDBLOCK || code == EAGAIN {
                    throw SyncError.conflict("\(fileName) is already being uploaded")
                }
                throw SyncError.failure("cannot lock \(fileName)")
            }
            var openStat = stat(), pathStat = stat()
            guard fstat(fd, &openStat) == 0, openStat.st_mode & S_IFMT == S_IFREG else {
                _ = directoryFlock(fd, LOCK_UN)
                close(fd)
                throw SyncError.failure("lock file for \(fileName) is not a regular file")
            }
            if fstatat(incoming.fd, lockName, &pathStat, AT_SYMLINK_NOFOLLOW) == 0,
               FinalizeIdentity(openStat).sameObject(FinalizeIdentity(pathStat)) {
                return fd
            }
            _ = directoryFlock(fd, LOCK_UN)
            close(fd)
        }
        throw SyncError.conflict("lock file for \(fileName) changed; retry")
    }

    /// Starts (or resumes) receiving `name` at `offset`, which must equal the
    /// bytes already staged. Feed the body to `write`, then call `finish`.
    public static func beginUpload(cfg: PCConfig, date: String, name: String, offset: Int64) throws -> SyncUpload {
        try requireDate(date)
        try refuseFinalized(cfg: cfg, date: date)
        guard plainComponent(name) else {
            throw SyncError.notFound("unknown file \(name) in the manifest for \(date)")
        }
        guard let manifest = try manifest(cfg: cfg, date: date),
              let photo = manifest.photos.first(where: {
                  ($0.jpg.map { exactBytesEqual($0.name, name) } ?? false) ||
                  ($0.raw.map { exactBytesEqual($0.name, name) } ?? false)
              }),
              let file = ((photo.jpg.map { exactBytesEqual($0.name, name) } ?? false) ? photo.jpg : photo.raw) else {
            throw SyncError.notFound("unknown file \(name) in the manifest for \(date)")
        }
        guard plainComponent(file.name) else {
            throw SyncError.failure("invalid file name in manifest")
        }
        guard let session = try existingSessionDirectory(cfg: cfg, date: date) else {
            throw SyncError.notFound("unknown session \(date)")
        }
        let incoming = try incomingDirectory(cfg: cfg, date: date)
        guard offset <= file.size else { throw SyncError.conflict("offset exceeds declared size") }

        // Take the stable per-file lock before checking the destination or
        // opening the partial, and hold it through write/verify/rename/unlink.
        let lockFD = try acquireFileLock(in: incoming, fileName: file.name)
        let isPreviewSource = photo.previewSource.map { exactBytesEqual($0.name, file.name) } ?? false
        let upload = SyncUpload(cfg: cfg, date: date, stem: photo.stem, file: file,
                                isPreviewSource: isPreviewSource, session: session,
                                incoming: incoming, lockFD: lockFD)
        do {
            try upload.prepare(offset: offset)
        } catch {
            upload.closeAll()
            throw error
        }
        return upload
    }
}

/// One upload request for one original. Not thread-safe; one request owns it.
public final class SyncUpload {
    let cfg: PCConfig
    let date: String
    let stem: String
    let file: SyncFile
    let isPreviewSource: Bool
    let session: FinalizeDirectory
    /// The name is already in the session folder: bytes are counted and
    /// dropped, and `finish` compares the existing file's hash.
    private(set) var existing: Bool = false
    private let incoming: FinalizeDirectory
    private var lockFD: Int32
    private var fd: Int32 = -1
    private var received: Int64 = 0
    private var partName: String { SyncStore.nameDigest(file.name) + ".part" }

    init(cfg: PCConfig, date: String, stem: String, file: SyncFile, isPreviewSource: Bool,
         session: FinalizeDirectory, incoming: FinalizeDirectory, lockFD: Int32) {
        self.cfg = cfg; self.date = date; self.stem = stem; self.file = file
        self.isPreviewSource = isPreviewSource
        self.session = session; self.incoming = incoming; self.lockFD = lockFD
    }

    deinit { closeAll() }

    func closeAll() {
        if fd >= 0 {
            close(fd)
            fd = -1
        }
        if lockFD >= 0 {
            _ = directoryFlock(lockFD, LOCK_UN)
            close(lockFD)
            lockFD = -1
        }
    }

    func prepare(offset: Int64) throws {
        try checkNoCollision(in: session)
        var st = stat()
        existing = fstatat(session.fd, file.name, &st, AT_SYMLINK_NOFOLLOW) == 0
        if existing {
            received = offset
            return
        }
        fd = openat(incoming.fd, partName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw SyncError.failure("cannot open staging file for \(file.name)") }
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            throw SyncError.failure("staging file for \(file.name) is not a regular file")
        }
        try verifyPartMatchesOpenFD()
        received = Int64(st.st_size)
        guard offset == received else {
            throw SyncError.conflict("offset \(offset) does not match the \(received) bytes held for \(file.name)")
        }
        guard lseek(fd, off_t(received), SEEK_SET) >= 0 else { throw SyncError.failure("cannot seek staging file") }
    }

    private func verifyPartMatchesOpenFD() throws {
        var openStat = stat(), pathStat = stat()
        guard fd >= 0,
              fstat(fd, &openStat) == 0,
              fstatat(incoming.fd, partName, &pathStat, AT_SYMLINK_NOFOLLOW) == 0,
              FinalizeIdentity(openStat).sameObject(FinalizeIdentity(pathStat)) else {
            throw SyncError.conflict("staging file for \(file.name) changed; retry")
        }
    }

    private func checkNoCollision(in dir: FinalizeDirectory) throws {
        let collisions = try SyncStore.collidingFiles(for: file.name, in: dir, cfg: cfg)
        if let first = collisions.first {
            throw SyncError.conflict("another file (\(first)) already exists for stem \(stem) in session \(date)")
        }
    }

    /// Appends one body chunk. More bytes than the manifest declares are
    /// refused and the chunk is not written. For a name already in the
    /// session the body is ignored (the client sends none).
    public func write(_ bytes: UnsafeRawBufferPointer) throws {
        guard received + Int64(bytes.count) <= file.size else {
            throw SyncError.tooLarge("\(file.name): more bytes than the manifest's \(file.size)")
        }
        if existing { received += Int64(bytes.count); return }
        var offset = 0
        while offset < bytes.count {
            let count = posixWrite(fd, bytes.baseAddress! + offset, bytes.count - offset)
            if count < 0 { if errno == EINTR { continue }; throw SyncError.failure("cannot write staging file") }
            guard count > 0 else { throw SyncError.failure("short write to staging file") }
            offset += count
        }
        received += Int64(bytes.count)
    }

    /// Ends this request: a short file stays staged for the next request; a
    /// complete one is verified, given its mtime, and renamed into the
    /// session folder. A hash mismatch discards the staged bytes.
    public func finish() throws -> SyncFileState {
        defer { closeAll() }
        if existing {
            let locked = try lockSession()
            defer { locked.releaseLock() }
            guard locked.identity.sameObject(session.identity) else {
                throw SyncError.conflict("session \(date) changed; retry")
            }
            do { try locked.verifyVisible() } catch {
                throw SyncError.conflict("session \(date) changed; retry")
            }
            try checkNoCollision(in: locked)
            return try compareExisting(in: locked)
        }
        guard fsync(fd) == 0 else { throw SyncError.failure("cannot flush staging file") }
        guard received == file.size else {
            return SyncFileState(name: file.name, state: .partial, received: received)
        }
        let hash = try SyncHash.hex(fd: fd)
        guard hash == file.sha256 else {
            try verifyPartMatchesOpenFD()
            try incoming.unlink(partName)
            throw SyncError.hashMismatch("\(file.name): SHA-256 mismatch; the staged bytes were discarded")
        }
        let seconds = file.mtimeNs / 1_000_000_000, nanos = file.mtimeNs % 1_000_000_000
        var times = [timespec(tv_sec: time_t(seconds), tv_nsec: Int(nanos)),
                     timespec(tv_sec: time_t(seconds), tv_nsec: Int(nanos))]
        guard futimens(fd, &times) == 0 else { throw SyncError.failure("cannot set the modification time") }

        // Adding a photo is a session change: hold the session lock so it
        // never lands in the middle of a (future server-side) Finalize.
        // Retry briefly like SessionStore so a quick sidecar save from the
        // phone does not reject a finished upload with 409.
        let locked = try lockSession()
        defer { locked.releaseLock() }
        guard locked.identity.sameObject(session.identity) else {
            throw SyncError.conflict("session \(date) changed; retry")
        }
        do { try locked.verifyVisible() } catch {
            throw SyncError.conflict("session \(date) changed; retry")
        }
        // `beginUpload` checked the marker before this body arrived, and a
        // Finalize can run while the upload is in flight. It reads the sidecar
        // and writes its marker under this same session lock, so a marker seen
        // here was written before this section: committing now would drop an
        // original into a folder Finalize already emptied and retained for a
        // foreign file (§7/§8). Discard the staged bytes and answer the
        // documented 409.
        if try SyncStore.isFinalized(cfg: cfg, date: date) {
            try? incoming.unlink(partName)
            throw SyncStore.finalizedError(date)
        }
        try checkNoCollision(in: locked)
        try verifyPartMatchesOpenFD()
        guard SyncStore.plainComponent(file.name) else {
            throw SyncError.failure("invalid file name \(file.name)")
        }
        if exclusiveRename(incoming.fd, partName, locked.fd, file.name) != 0 {
            guard errno == EEXIST else { throw SyncError.failure("cannot move \(file.name) into the session") }
            if (try? verifyPartMatchesOpenFD()) != nil {
                try? incoming.unlink(partName)
            }
            return try compareExisting(in: locked)
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw SyncError.failure("cannot stat committed file") }
        return try recordVerification(SyncHash.FileStamp(st), in: locked)
    }

    private func lockSession() throws -> FinalizeDirectory {
        try SyncStore.lockSession(session, date: date)
    }

    /// Same bytes already in the session = done; anything else is never overwritten.
    private func compareExisting(in locked: FinalizeDirectory) throws -> SyncFileState {
        let path = locked.url.appendingPathComponent(file.name).path
        guard let stamp = try? SyncHash.stamp(fileAt: path), stamp.size == file.size,
              let hash = try? SyncHash.hex(fileAt: path), hash == file.sha256,
              stamp == (try? SyncHash.stamp(fileAt: path)) else {
            throw SyncError.conflict("a different or unreadable \(file.name) already exists in session \(date)")
        }
        return try recordVerification(stamp, in: locked)
    }

    private func recordVerification(_ stamp: SyncHash.FileStamp, in locked: FinalizeDirectory) throws -> SyncFileState {
        let receipt = SyncStore.Receipt(sha256: file.sha256, stamp: stamp)
        let data = try JSONEncoder().encode(receipt)
        try SyncStore.writeAtomicFile(data, name: SyncStore.receiptName(file), in: incoming)
        if isPreviewSource {
            let source = locked.url.appendingPathComponent(file.name)
            PreviewStore.adoptSource(cfg: cfg, date: date, stem: stem, declared: file, source: source)
        }
        return SyncFileState(name: file.name, state: .complete, received: file.size)
    }
}

/// `write(2)`; the method above shadows the free function.
@inline(__always)
private func posixWrite(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    write(fd, buffer, count)
}
