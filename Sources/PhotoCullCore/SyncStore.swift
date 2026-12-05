import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// SyncStore.swift — the receiving side of Mac → server sync (docs/REMOTE-CULL.md §7).
//
// Layout, all derived from the already mode-gated cfg:
//   <parent of inbox>/.photocull-incoming/<date>/manifest.json   what the Mac holds
//   <parent of inbox>/.photocull-incoming/<date>/<name digest>.part   partial uploads
//   <parent of inbox>/.photocull-incoming/<date>/<name digest>.verified   recently verified files
//   <parent of inbox>/inbox/<date>/<name>                        verified originals
// Session folders keep holding only photos and the sidecar: a file reaches the
// inbox only by one exclusive rename after its SHA-256 matched the manifest.
// Every date and name is validated before it becomes a path component.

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
    public var jpg: SyncFile
    public var raw: SyncFile?

    public init(stem: String, jpg: SyncFile, raw: SyncFile?) {
        self.stem = stem; self.jpg = jpg; self.raw = raw
    }
}

public struct SyncManifest: Codable, Sendable, Equatable {
    public var photos: [SyncPhoto]
    public init(photos: [SyncPhoto]) { self.photos = photos }

    /// Every file, JPG before RAW per photo.
    public var files: [SyncFile] { photos.flatMap { [$0.jpg] + ($0.raw.map { [$0] } ?? []) } }
}

/// Where one original stands on the receiving host.
public struct SyncFileState: Sendable, Equatable {
    public enum State: String, Sendable {
        /// Nothing received.
        case missing
        /// `received` bytes are staged; continue at that offset.
        case partial
        /// In the session folder and verified against the declared SHA-256.
        case complete
        /// A file of that name is in the session folder but was not committed
        /// by sync; an upload compares hashes instead of writing.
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
    /// Stems whose preview matches the manifest's JPG.
    public var previews: [String]
    /// Manifest order, JPG before RAW per photo.
    public var files: [SyncFileState]
}

public enum SyncError: Error, Equatable, CustomStringConvertible {
    case badRequest(String)
    case notFound(String)
    /// Another upload holds the file, the offset is stale, or a different
    /// file already has the name.
    case conflict(String)
    case hashMismatch(String)
    case tooLarge(String)
    case failure(String)

    public var description: String {
        switch self {
        case .badRequest(let m), .notFound(let m), .conflict(let m),
             .hashMismatch(let m), .tooLarge(let m), .failure(let m): return m
        }
    }
}

public enum SyncStore {
    /// `<parent of inbox>/.photocull-incoming`.
    public static let folderName = ".photocull-incoming"
    static let manifestName = "manifest.json"
    /// Largest original accepted (a RAW is typically 20–100 MB).
    public static let maxFileBytes: Int64 = 1 << 30
    /// Largest uploaded preview.
    public static let maxPreviewBytes = 16 << 20
    /// Largest manifest body.
    public static let maxManifestBytes = 8 << 20
    public static let maxPhotos = 20_000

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

    /// Plain path component, no control characters, no leading dot.
    static func plainComponent(_ value: String) -> Bool {
        (try? PreviewStore.validate(value, name: "name")) != nil
            && value.utf8.count <= 255
            && !value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f }
    }

    /// Checks and normalizes a manifest: uppercased stems, names that are plain
    /// components with a configured extension and the photo's stem, unique
    /// names and stems, sane sizes, hex SHA-256.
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
            try check(photo.jpg, stem: photo.stem, extensions: cfg.jpgExtSet, kind: "jpg")
            if let raw = photo.raw { try check(raw, stem: photo.stem, extensions: cfg.rawExtSet, kind: "raw") }
            for file in [photo.jpg] + (photo.raw.map { [$0] } ?? []) {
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

    // MARK: - Paths

    static func incomingRoot(cfg: PCConfig) throws -> URL {
        let inbox = PCConfig.expandHome(cfg.paths.inbox)
        guard inbox.hasPrefix("/") else { throw SyncError.failure("inbox path is not absolute") }
        return URL(fileURLWithPath: inbox).deletingLastPathComponent().appendingPathComponent(folderName)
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

    private static func incomingDirectory(cfg: PCConfig, date: String) throws -> FinalizeDirectory {
        let root = try ensureDirectory(try incomingRoot(cfg: cfg))
        return try ensureDirectory(root.url.appendingPathComponent(date))
    }

    /// The session folder; created only from a manifest, never from a file upload.
    private static func sessionURL(cfg: PCConfig, date: String) -> URL {
        Library.inboxFolder(cfg: cfg, date: date)
    }

    // MARK: - Manifest

    /// Creates the session folder for decisions. Manifests may grow, but
    /// existing declarations are immutable, including during an upload.
    public static func saveManifest(_ manifest: SyncManifest, cfg: PCConfig, date: String) throws -> SyncSessionState {
        try requireDate(date)
        let manifest = try validated(manifest, cfg: cfg)
        let inbox = Library.inboxFolder(cfg: cfg, date: "")
        var st = stat()
        guard lstat(inbox.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
            throw SyncError.failure("the inbox folder does not exist on this host")
        }
        _ = try ensureDirectory(sessionURL(cfg: cfg, date: date))
        let incoming = try incomingDirectory(cfg: cfg, date: date)
        guard directoryFlock(incoming.fd, LOCK_EX) == 0 else {
            throw SyncError.failure("cannot lock manifest for \(date)")
        }
        let merged: SyncManifest
        do {
            defer { _ = directoryFlock(incoming.fd, LOCK_UN) }
            let url = incoming.url.appendingPathComponent(manifestName)
            let previous = try readManifest(at: url)
            var photos = Dictionary(uniqueKeysWithValues: (previous?.photos ?? []).map { ($0.stem, $0) })
            for var photo in manifest.photos {
                if let old = photos[photo.stem] {
                    guard old.jpg == photo.jpg, old.raw == nil || photo.raw == nil || old.raw == photo.raw else {
                        throw SyncError.conflict("the manifest already declares different files for \(photo.stem)")
                    }
                    photo.raw = photo.raw ?? old.raw
                }
                photos[photo.stem] = photo
            }
            merged = try validated(SyncManifest(photos: Array(photos.values)), cfg: cfg)
            if merged != previous {
                let data: Data
                do { data = try JSONEncoder().encode(merged) } catch {
                    throw SyncError.failure("cannot encode manifest for \(date)")
                }
                guard data.count <= maxManifestBytes else { throw SyncError.tooLarge("manifest too large") }
                do { try data.write(to: url, options: .atomic) } catch {
                    throw SyncError.failure("cannot write manifest for \(date)")
                }
            }
        }
        return try state(cfg: cfg, date: date, manifest: merged)
    }

    /// The stored manifest, or nil when this date has none (or it is unreadable).
    public static func manifest(cfg: PCConfig, date: String) -> SyncManifest? {
        guard validDate(date), let root = try? incomingRoot(cfg: cfg) else { return nil }
        return try? readManifest(at: root.appendingPathComponent(date).appendingPathComponent(manifestName))
    }

    private static func readManifest(at url: URL) throws -> SyncManifest? {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            if errno == ENOENT { return nil }
            throw SyncError.failure("cannot stat stored manifest")
        }
        guard st.st_mode & S_IFMT == S_IFREG else {
            throw SyncError.failure("stored manifest is not a regular file")
        }
        do {
            return try JSONDecoder().decode(SyncManifest.self, from: Data(contentsOf: url))
        } catch {
            throw SyncError.failure("stored manifest is unreadable")
        }
    }

    static func nameDigest(_ name: String) -> String { SyncHash.hex(Data(name.utf8)) }

    struct Receipt: Codable {
        let sha256: String
        let stamp: SyncHash.FileStamp
    }

    static func receiptURL(_ file: SyncFile, in incoming: URL) -> URL {
        incoming.appendingPathComponent(nameDigest(file.name) + ".verified")
    }

    /// Pairs on disk plus manifest photos whose JPG has not arrived, and the
    /// declared JPG of each photo still waiting for it. Absent files are given
    /// their future inbox URLs; nothing is created.
    public static func sessionPairs(cfg: PCConfig, date: String,
                                    present: [FilePair], manifest: SyncManifest)
        -> (pairs: [FilePair], declared: [String: SyncFile]) {
        let folder = sessionURL(cfg: cfg, date: date)
        var byStem = Dictionary(uniqueKeysWithValues: present.map { ($0.stem, $0) })
        var declared: [String: SyncFile] = [:]
        for photo in manifest.photos {
            if var pair = byStem[photo.stem] {
                if pair.raw == nil, let raw = photo.raw { pair.raw = folder.appendingPathComponent(raw.name) }
                byStem[photo.stem] = pair
            } else {
                byStem[photo.stem] = FilePair(stem: photo.stem,
                                              jpg: folder.appendingPathComponent(photo.jpg.name),
                                              raw: photo.raw.map { folder.appendingPathComponent($0.name) })
                declared[photo.stem] = photo.jpg
            }
        }
        return (byStem.keys.sorted().compactMap { byStem[$0] }, declared)
    }

    // MARK: - Status

    public static func state(cfg: PCConfig, date: String) throws -> SyncSessionState {
        try requireDate(date)
        guard let manifest = manifest(cfg: cfg, date: date) else {
            throw SyncError.notFound("no manifest for session \(date)")
        }
        return try state(cfg: cfg, date: date, manifest: manifest)
    }

    private static func state(cfg: PCConfig, date: String, manifest: SyncManifest) throws -> SyncSessionState {
        let folder = sessionURL(cfg: cfg, date: date)
        let incoming = try incomingRoot(cfg: cfg).appendingPathComponent(date)
        var verified = Set<String>()
        let files = manifest.files.map { file -> SyncFileState in
            var st = stat()
            if lstat(folder.appendingPathComponent(file.name).path, &st) == 0 {
                let receipt = (try? Data(contentsOf: receiptURL(file, in: incoming)))
                    .flatMap { try? JSONDecoder().decode(Receipt.self, from: $0) }
                let committed = st.st_mode & S_IFMT == S_IFREG && receipt?.sha256 == file.sha256
                    && receipt?.stamp == SyncHash.FileStamp(st)
                if committed { verified.insert(file.name) }
                return SyncFileState(name: file.name, state: committed ? .complete : .present,
                                     received: committed ? file.size : 0)
            }
            if lstat(incoming.appendingPathComponent(nameDigest(file.name) + ".part").path, &st) == 0,
               st.st_mode & S_IFMT == S_IFREG {
                return SyncFileState(name: file.name, state: .partial, received: Int64(st.st_size))
            }
            return SyncFileState(name: file.name, state: .missing, received: 0)
        }
        let previews = manifest.photos
            .filter { photo in
                let source = verified.contains(photo.jpg.name) ? folder.appendingPathComponent(photo.jpg.name) : nil
                return PreviewStore.isCurrent(cfg: cfg, date: date, stem: photo.stem, source: photo.jpg,
                                              verifiedURL: source)
            }
            .map(\.stem)
        return SyncSessionState(date: date, previews: previews, files: files)
    }

    // MARK: - Previews

    /// Stores a Mac-rendered preview for a manifest photo, stamped with the
    /// manifest's JPG so it stays valid once the original arrives.
    public static func storePreview(_ jpeg: Data, cfg: PCConfig, date: String, stem: String) throws {
        try requireDate(date)
        guard let manifest = manifest(cfg: cfg, date: date),
              let photo = manifest.photos.first(where: { $0.stem == stem.uppercased() }) else {
            throw SyncError.notFound("unknown photo \(stem) in the manifest for \(date)")
        }
        guard jpeg.count >= 4, jpeg.prefix(2) == Data([0xFF, 0xD8]) else {
            throw SyncError.badRequest("preview must be a JPEG")
        }
        do {
            let folder = try PreviewStore.directory(cfg: cfg, date: date)
            _ = try ensureDirectory(folder.deletingLastPathComponent())
            _ = try ensureDirectory(folder)
            try PreviewStore.store(cfg: cfg, date: date, stem: photo.stem, jpeg: jpeg, source: photo.jpg)
            let source = sessionURL(cfg: cfg, date: date).appendingPathComponent(photo.jpg.name)
            let receiptURL = try receiptURL(photo.jpg, in: incomingRoot(cfg: cfg).appendingPathComponent(date))
            if let data = try? Data(contentsOf: receiptURL),
               let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
               receipt.sha256 == photo.jpg.sha256, receipt.stamp == (try? SyncHash.stamp(fileAt: source.path)) {
                PreviewStore.adoptSource(cfg: cfg, date: date, stem: photo.stem, declared: photo.jpg, source: source)
            }
        } catch {
            throw SyncError.failure("cannot store preview: \(error)")
        }
    }

    // MARK: - Originals

    /// Starts (or resumes) receiving `name` at `offset`, which must equal the
    /// bytes already staged. Feed the body to `write`, then call `finish`.
    public static func beginUpload(cfg: PCConfig, date: String, name: String, offset: Int64) throws -> SyncUpload {
        try requireDate(date)
        guard let manifest = manifest(cfg: cfg, date: date),
              let file = manifest.files.first(where: { $0.name == name }) else {
            throw SyncError.notFound("unknown file \(name) in the manifest for \(date)")
        }
        let session: FinalizeDirectory
        do { session = try FinalizeDirectory(sessionURL(cfg: cfg, date: date)) } catch {
            throw SyncError.notFound("unknown session \(date)")
        }
        let incoming = try incomingDirectory(cfg: cfg, date: date)
        var st = stat()
        let existing = fstatat(session.fd, file.name, &st, AT_SYMLINK_NOFOLLOW) == 0
        guard offset <= file.size else { throw SyncError.conflict("offset exceeds declared size") }
        let upload = SyncUpload(cfg: cfg, date: date, file: file, session: session, incoming: incoming,
                                existing: existing, offset: offset)
        if !existing { try upload.open(offset: offset) }
        return upload
    }
}

/// One upload request for one original. Not thread-safe; one request owns it.
public final class SyncUpload {
    let cfg: PCConfig
    let date: String
    let file: SyncFile
    let session: FinalizeDirectory
    /// The name is already in the session folder: bytes are counted and
    /// dropped, and `finish` compares the existing file's hash.
    let existing: Bool
    private let incoming: FinalizeDirectory
    private var fd: Int32 = -1
    private var received: Int64 = 0
    private var partName: String { SyncStore.nameDigest(file.name) + ".part" }

    init(cfg: PCConfig, date: String, file: SyncFile, session: FinalizeDirectory,
         incoming: FinalizeDirectory, existing: Bool, offset: Int64) {
        self.cfg = cfg; self.date = date; self.file = file; self.session = session
        self.incoming = incoming; self.existing = existing
        self.received = existing ? offset : 0
    }

    deinit { if fd >= 0 { close(fd) } }

    func open(offset: Int64) throws {
        fd = openat(incoming.fd, partName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw SyncError.failure("cannot open staging file for \(file.name)") }
        guard directoryFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw SyncError.conflict("\(file.name) is already being uploaded")
        }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            throw SyncError.failure("staging file for \(file.name) is not a regular file")
        }
        received = Int64(st.st_size)
        guard offset == received else {
            throw SyncError.conflict("offset \(offset) does not match the \(received) bytes held for \(file.name)")
        }
        guard lseek(fd, off_t(received), SEEK_SET) >= 0 else { throw SyncError.failure("cannot seek staging file") }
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
        if existing { return try compareExisting() }
        guard fsync(fd) == 0 else { throw SyncError.failure("cannot flush staging file") }
        guard received == file.size else {
            return SyncFileState(name: file.name, state: .partial, received: received)
        }
        let hash = try SyncHash.hex(fd: fd)
        guard hash == file.sha256 else {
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
        guard locked.identity.sameObject(session.identity) else { throw SyncError.conflict("session \(date) changed; retry") }
        do { try locked.verifyVisible() } catch {
            throw SyncError.conflict("session \(date) changed; retry")
        }
        if exclusiveRename(incoming.fd, partName, locked.fd, file.name) != 0 {
            guard errno == EEXIST else { throw SyncError.failure("cannot move \(file.name) into the session") }
            try? incoming.unlink(partName)
            return try compareExisting()
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw SyncError.failure("cannot stat committed file") }
        return try recordVerification(SyncHash.FileStamp(st))
    }

    private func lockSession() throws -> FinalizeDirectory {
        let deadline = Date().addingTimeInterval(SessionStore.lockRetryWindow)
        while true {
            do {
                return try FinalizeDirectory(session.url, lock: true)
            } catch let error as FinalizeSafetyError where error.lockContention {
                guard Date() < deadline else { throw SyncError.conflict("session \(date) is locked; retry") }
                Thread.sleep(forTimeInterval: SessionStore.lockRetryInterval)
            } catch {
                throw SyncError.conflict("session \(date) is unavailable; retry")
            }
        }
    }

    /// Same bytes already in the session = done; anything else is never overwritten.
    private func compareExisting() throws -> SyncFileState {
        let path = session.url.appendingPathComponent(file.name).path
        guard let stamp = try? SyncHash.stamp(fileAt: path), stamp.size == file.size,
              let hash = try? SyncHash.hex(fileAt: path), hash == file.sha256,
              stamp == (try? SyncHash.stamp(fileAt: path)) else {
            throw SyncError.conflict("a different or unreadable \(file.name) already exists in session \(date)")
        }
        return try recordVerification(stamp)
    }

    private func recordVerification(_ stamp: SyncHash.FileStamp) throws -> SyncFileState {
        let receipt = SyncStore.Receipt(sha256: file.sha256, stamp: stamp)
        try JSONEncoder().encode(receipt).write(to: SyncStore.receiptURL(file, in: incoming.url), options: .atomic)
        let source = session.url.appendingPathComponent(file.name)
        if cfg.jpgExtSet.contains(source.pathExtension.uppercased()) {
            PreviewStore.adoptSource(cfg: cfg, date: date, stem: source.deletingPathExtension().lastPathComponent.uppercased(),
                                     declared: file, source: source)
        }
        return SyncFileState(name: file.name, state: .complete, received: file.size)
    }
}

/// `write(2)`; the method above shadows the free function.
@inline(__always)
private func posixWrite(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    write(fd, buffer, count)
}
