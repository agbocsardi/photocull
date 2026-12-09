import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Darwin and Glibc both import `struct flock` and flock(2). Bind the libc
// symbol explicitly.
@_silgen_name("flock") func directoryFlock(_ fd: Int32, _ operation: Int32) -> Int32

#if !canImport(Darwin)
// Glibc's renameat2 has no declaration in the module map; bind it and its
// RENAME_NOREPLACE flag (include/uapi/linux/fs.h) directly. This is the
// exclusive rename the Darwin branch spells renameatx_np(RENAME_EXCL).
@_silgen_name("renameat2") private func linuxRenameAt2(
    _ fromFD: Int32, _ from: UnsafePointer<CChar>,
    _ toFD: Int32, _ to: UnsafePointer<CChar>, _ flags: UInt32) -> Int32
private let renameNoReplace: UInt32 = 1
#endif

/// Rename `from` inside `fromFD` to `to` inside `toFD`, failing when `to` exists.
func exclusiveRename(_ fromFD: Int32, _ from: String, _ toFD: Int32, _ to: String) -> Int32 {
    #if canImport(Darwin)
    return renameatx_np(fromFD, from, toFD, to, UInt32(RENAME_EXCL))
    #else
    return from.withCString { fromPtr in
        to.withCString { toPtr in linuxRenameAt2(fromFD, fromPtr, toFD, toPtr, renameNoReplace) }
    }
    #endif
}

/// Kernel spelling of an open descriptor's path, or `fallback` when unavailable.
private func descriptorPath(_ fd: Int32, fallback: String) -> String {
    #if canImport(Darwin)
    var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    return fcntl(fd, F_GETPATH, &bytes) == 0 ? String(cString: bytes) : fallback
    #else
    var bytes = [CChar](repeating: 0, count: Int(PATH_MAX))
    let count = readlink("/proc/self/fd/\(fd)", &bytes, bytes.count - 1)
    return count > 0 ? String(cString: bytes) : fallback
    #endif
}

/// A Finalize refusal or failure. Public so a host can map its lock
/// contention and its strict-destination refusal onto the API's 409
/// (`docs/REMOTE-CULL.md` §8).
public struct FinalizeSafetyError: LocalizedError {
    public let message: String
    /// True when the failure is the cooperative session lock being held
    /// elsewhere; `SessionStore` maps that to `SessionLockedError` (HTTP 409).
    public var lockContention = false
    /// True when the opt-in strict-destination policy refused a name that is
    /// already taken. No destination was touched.
    public var destinationTaken = false
    public init(_ message: String, lockContention: Bool = false, destinationTaken: Bool = false) {
        self.message = message; self.lockContention = lockContention
        self.destinationTaken = destinationTaken
    }
    public var errorDescription: String? { message }
}

func finalizePOSIX(_ action: String, code: Int32 = errno) -> Error {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code),
            userInfo: [NSLocalizedDescriptionKey: "\(action): \(String(cString: strerror(code)))"])
}

public struct FinalizeIdentity: Codable, Equatable, Sendable {
    let device: Int32, inode: UInt64, type: UInt16, size: Int64, seconds: Int64, nanos: Int64
    init(_ st: stat) {
        #if canImport(Darwin)
        device = st.st_dev; inode = st.st_ino; type = st.st_mode & UInt16(S_IFMT)
        size = st.st_size; seconds = Int64(st.st_mtimespec.tv_sec); nanos = Int64(st.st_mtimespec.tv_nsec)
        #else
        device = Int32(truncatingIfNeeded: st.st_dev); inode = UInt64(st.st_ino)
        type = UInt16(truncatingIfNeeded: st.st_mode & S_IFMT)
        size = Int64(st.st_size); seconds = Int64(st.st_mtim.tv_sec); nanos = Int64(st.st_mtim.tv_nsec)
        #endif
    }
    func sameObject(_ other: Self) -> Bool { device == other.device && inode == other.inode && type == other.type }
}

/// A pinned, non-symlink directory. Namespace mutations below are relative to its descriptor.
final class FinalizeDirectory {
    let url: URL
    let fd: Int32
    let identity: FinalizeIdentity
    private var locked = false

    private init(url: URL, fd: Int32, identity: FinalizeIdentity) {
        self.url = url
        self.fd = fd
        self.identity = identity
    }

    init(_ url: URL, lock: Bool = false) throws {
        self.url = url
        var before = stat()
        guard lstat(url.path, &before) == 0 else { throw finalizePOSIX("lstat \(url.path)") }
        guard before.st_mode & S_IFMT == S_IFDIR else { throw FinalizeSafetyError("Not a real directory: \(url.path)") }
        let opened = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { throw finalizePOSIX("open \(url.path)") }
        var pinned = stat()
        guard fstat(opened, &pinned) == 0,
              FinalizeIdentity(before).sameObject(FinalizeIdentity(pinned)) else {
            close(opened); throw FinalizeSafetyError("Directory replaced while opening: \(url.path)")
        }
        fd = opened; identity = FinalizeIdentity(pinned)
        if lock {
            guard directoryFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let code = errno
                // All properties are initialized: deinit alone owns fd on this throw.
                if code == EWOULDBLOCK { throw FinalizeSafetyError("Another Finalize owns \(url.path)", lockContention: true) }
                throw finalizePOSIX("Cannot lock session; refusing Finalize \(url.path)", code: code)
            }
            locked = true
        }
    }
    func releaseLock() {
        if locked { _ = directoryFlock(fd, LOCK_UN); locked = false }
    }
    deinit { releaseLock(); close(fd) }
    var currentPath: String { descriptorPath(fd, fallback: url.path) }
    func verifyVisible() throws {
        var st = stat()
        guard lstat(url.path, &st) == 0, identity.sameObject(FinalizeIdentity(st)) else {
            throw FinalizeSafetyError("Directory renamed/replaced; retained pinned directory: \(currentPath); visible path: \(url.path)")
        }
    }
    static func basename(_ name: String) throws {
        let bytes = name.utf8
        guard !bytes.isEmpty,
              !bytes.elementsEqual([UInt8(ascii: ".")]),
              !bytes.elementsEqual([UInt8(ascii: "."), UInt8(ascii: ".")]),
              !bytes.contains(UInt8(ascii: "/")),
              !bytes.contains(UInt8(ascii: "\\")),
              !bytes.contains(0) else {
            throw FinalizeSafetyError("Invalid filename component")
        }
    }
    func readIdentity(_ name: String, regular: Bool = true) throws -> FinalizeIdentity {
        try Self.basename(name)
        var st = stat()
        guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { throw finalizePOSIX("stat \(currentPath)/\(name)") }
        let value = FinalizeIdentity(st)
        guard !regular || value.type == S_IFREG else { throw FinalizeSafetyError("Not a regular non-symlink input: \(currentPath)/\(name)") }
        return value
    }
    func verify(_ name: String, _ expected: FinalizeIdentity) throws {
        guard try readIdentity(name) == expected else { throw FinalizeSafetyError("Input changed: \(currentPath)/\(name)") }
    }
    func move(_ name: String, to destination: FinalizeDirectory, name newName: String) throws {
        try Self.basename(name); try Self.basename(newName)
        guard exclusiveRename(fd, name, destination.fd, newName) == 0 else {
            throw finalizePOSIX("exclusive rename \(currentPath)/\(name) -> \(destination.currentPath)/\(newName)")
        }
    }
    func privateDirectory(_ prefix: String) throws -> FinalizeDirectory {
        try verifyVisible()
        let name = prefix + UUID().uuidString
        guard mkdirat(fd, name, 0o700) == 0 else { throw finalizePOSIX("mkdir private directory") }
        guard let child = try openExistingChildDirectory(name) else {
            throw FinalizeSafetyError("Private directory disappeared")
        }
        let anchored = try readIdentity(name, regular: false)
        guard anchored.sameObject(child.identity) else { throw FinalizeSafetyError("Private directory replaced") }
        return child
    }
    func removeEmptyChild(_ child: FinalizeDirectory, requireVisible: Bool = true) throws {
        if requireVisible { try verifyVisible(); try child.verifyVisible() }
        guard try readIdentity(child.url.lastPathComponent, regular: false).sameObject(child.identity) else {
            throw FinalizeSafetyError("Private directory changed")
        }
        guard unlinkat(fd, child.url.lastPathComponent, AT_REMOVEDIR) == 0 else { throw finalizePOSIX("remove empty \(child.currentPath)") }
    }
    func unlink(_ name: String) throws {
        try Self.basename(name)
        guard unlinkat(fd, name, 0) == 0 else { throw finalizePOSIX("unlink \(currentPath)/\(name)") }
    }
    /// Opens an existing real, non-symlink child directory relative to `fd`, or returns nil on ENOENT.
    func openExistingChildDirectory(_ name: String) throws -> FinalizeDirectory? {
        try Self.basename(name)
        var before = stat()
        if fstatat(fd, name, &before, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw finalizePOSIX("fstatat \(currentPath)/\(name)")
        }
        guard before.st_mode & S_IFMT == S_IFDIR else {
            throw FinalizeSafetyError("Not a real directory: \(currentPath)/\(name)")
        }
        let opened = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { throw finalizePOSIX("openat \(currentPath)/\(name)") }
        var pinned = stat()
        guard fstat(opened, &pinned) == 0,
              FinalizeIdentity(before).sameObject(FinalizeIdentity(pinned)) else {
            close(opened)
            throw FinalizeSafetyError("Directory replaced while opening: \(currentPath)/\(name)")
        }
        return FinalizeDirectory(url: url.appendingPathComponent(name), fd: opened, identity: FinalizeIdentity(pinned))
    }
    /// Creates (if needed) and pins a real, non-symlink child directory relative to `fd`.
    func ensureChildDirectory(_ name: String, mode: mode_t = 0o755) throws -> FinalizeDirectory {
        try Self.basename(name)
        var created = true
        if mkdirat(fd, name, mode) != 0 {
            guard errno == EEXIST else { throw finalizePOSIX("mkdirat \(currentPath)/\(name)") }
            created = false
        }
        guard let child = try openExistingChildDirectory(name) else {
            throw FinalizeSafetyError("Directory disappeared after creation: \(currentPath)/\(name)")
        }
        // A new entry is durable only once its parent directory is flushed.
        if created, fsync(fd) != 0 { throw finalizePOSIX("fsync directory \(currentPath)") }
        return child
    }
}

struct FinalizeSidecar: Equatable {
    let identity: FinalizeIdentity?
    let bytes: Data?
    static func capture(_ directory: FinalizeDirectory) throws -> Self {
        let name = Session.fileName
        var st = stat()
        if fstatat(directory.fd, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return Self(identity: nil, bytes: nil) }
            throw finalizePOSIX("read sidecar metadata")
        }
        let expected = FinalizeIdentity(st)
        guard expected.type == S_IFREG else { throw FinalizeSafetyError("Sidecar is not a regular non-symlink file") }
        let fd = openat(directory.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw finalizePOSIX("open sidecar") }
        defer { close(fd) }
        guard fstat(fd, &st) == 0, FinalizeIdentity(st) == expected else { throw FinalizeSafetyError("Sidecar replaced while opening") }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 { if errno == EINTR { continue }; throw finalizePOSIX("read sidecar") }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard fstat(fd, &st) == 0, FinalizeIdentity(st) == expected else { throw FinalizeSafetyError("Sidecar changed while reading") }
        try directory.verify(name, expected)
        return Self(identity: expected, bytes: data)
    }
    func session() throws -> Session { try bytes.map { try Session.decode(data: $0, strict: true) } ?? Session.fresh() }
    func verify(_ directory: FinalizeDirectory) throws {
        try directory.verifyVisible()
        guard try Self.capture(directory) == self else { throw FinalizeSafetyError("Sidecar changed; preserved at \(directory.currentPath)/\(Session.fileName)") }
    }
}

/// Durable initial plan; retries require manual inspection. No automatic rollback of completed effects.
final class FinalizeRecovery {
    static let name = ".photocull-recovery.json"
    let directory: FinalizeDirectory
    let claims: FinalizeDirectory
    let fd: Int32
    private(set) var identity: FinalizeIdentity
    private let progressFD: Int32
    private let progressIdentity: FinalizeIdentity
    private let document: [String: Any]
    private static let progressName = ".progress.jsonl"

    init(directory: FinalizeDirectory, claims: FinalizeDirectory, invocation: String, plans: [[String: Any]]) throws {
        self.directory = directory; self.claims = claims
        document = ["invocation": invocation, "sources": plans,
                    "progress": claims.url.appendingPathComponent(Self.progressName).path,
                    "policy": "Manual inspect/repair only; a pair may be partially completed."]
        let journal = openat(claims.fd, Self.progressName, O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard journal >= 0 else { throw finalizePOSIX("create owned progress journal") }
        var journalStat = stat()
        guard fstat(journal, &journalStat) == 0 else { close(journal); throw finalizePOSIX("stat progress journal") }
        progressFD = journal; progressIdentity = FinalizeIdentity(journalStat)
        fd = openat(directory.fd, Self.name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { close(progressFD); throw finalizePOSIX("create recovery record \(directory.currentPath)/\(Self.name)") }
        var st = stat()
        guard fstat(fd, &st) == 0 else { close(fd); close(progressFD); throw finalizePOSIX("stat recovery record") }
        identity = FinalizeIdentity(st)
        // From here self is fully initialized; deinit alone closes both descriptors on error.
        try writeDocument()
        guard fstat(fd, &st) == 0 else { throw finalizePOSIX("stat durable recovery record") }
        identity = FinalizeIdentity(st)
    }
    deinit { close(fd); close(progressFD) }
    private func writeDocument() throws {
        let data = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .prettyPrinted])
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = pwrite(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, off_t(offset))
                if n < 0 { if errno == EINTR { continue }; throw finalizePOSIX("write recovery record") }
                guard n > 0 else { throw FinalizeSafetyError("Short recovery write") }
                offset += n
            }
        }
        guard ftruncate(fd, off_t(data.count)) == 0, fsync(fd) == 0, fsync(progressFD) == 0,
              fsync(claims.fd) == 0, fsync(directory.fd) == 0 else {
            throw finalizePOSIX("sync recovery record")
        }
    }
    func completed(_ source: URL, at destination: URL?, action: String) throws {
        // Keep the complete initial plan immutable. A crash can truncate the last progress line,
        // but cannot tear a rewrite of the recovery plan that preceded the source claims.
        var data = try JSONSerialization.data(withJSONObject: ["source": source.path,
            "location": destination?.path ?? "native Trash (path unavailable)", "action": action], options: [.sortedKeys])
        data.append(10)
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = write(progressFD, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if n < 0 { if errno == EINTR { continue }; throw finalizePOSIX("write progress journal") }
                guard n > 0 else { throw FinalizeSafetyError("Short progress write") }
                offset += n
            }
        }
        guard fsync(progressFD) == 0 else { throw finalizePOSIX("sync progress journal") }
    }
    var currentPath: String {
        descriptorPath(fd, fallback: directory.url.appendingPathComponent(Self.name).path)
    }
    func removeOwned() throws {
        try directory.verifyVisible(); try claims.verifyVisible()
        // Atomically claim the mutable record name, then verify before deleting ANY recovery metadata.
        try directory.move(Self.name, to: claims, name: "recovery-metadata")
        let claimed = try claims.readIdentity("recovery-metadata")
        guard claimed == identity else {
            throw FinalizeSafetyError("Recovery record replaced; replacement retained at \(claims.currentPath)/recovery-metadata; owned plan at \(currentPath)")
        }
        guard try claims.readIdentity(Self.progressName).sameObject(progressIdentity) else {
            throw FinalizeSafetyError("Owned progress journal replaced; retained at \(claims.currentPath)")
        }
        try claims.unlink(Self.progressName)
        try claims.unlink("recovery-metadata")
        guard fsync(directory.fd) == 0 else { throw finalizePOSIX("sync record removal") }
    }
}

/// One keeper JPG whose archive copy may be its edit instead of the original
/// bytes. Only a photo with a RAW is listed: a JPG-only photo has no backup and
/// is always archived unchanged (`docs/CORE-SPEC.md` §7).
public struct FinalizeEditedKeeper: Sendable, Equatable {
    /// UPPERCASED filename stem.
    public let stem: String
    /// The inbox JPG's filename. Its archive copy may become the edit, and the
    /// original JPG would then join this run's trash moves.
    public let jpg: String
    public init(stem: String, jpg: String) {
        self.stem = stem; self.jpg = jpg
    }
}

/// Snapshot of reviewed session decisions and file identities captured when a
/// Finalize confirmation sheet is prepared, verified under the session lock
/// before any file moves.
public struct FinalizeConsentSnapshot: Sendable, Equatable {
    public let date: String
    public let decisions: [String: Decision]
    public let fileIdentities: [String: FinalizeIdentity]
    /// Effective per-stem edit (nil = identity) the owner reviewed; a remote
    /// crop/tilt/rotation change while the sheet is open needs fresh consent.
    public let edits: [String: FinalizeStemEdit]

    public init(date: String, decisions: [String: Decision], fileIdentities: [String: FinalizeIdentity],
                edits: [String: FinalizeStemEdit]) {
        self.date = date
        self.decisions = decisions
        self.fileIdentities = fileIdentities
        self.edits = edits
    }

    package func matches(_ preparation: FinalizePreparation) -> Bool {
        guard date == preparation.date,
              fileIdentities == preparation.identities else { return false }
        let currentStems = Set(preparation.stems)
        guard currentStems == Set(decisions.keys) else { return false }
        for stem in currentStems {
            if decisions[stem] != preparation.session.get(stem) { return false }
            if edits[stem] != FinalizeStemEdit.effective(in: preparation.session, stem: stem) { return false }
        }
        return true
    }
}

/// The edit Finalize would apply to one stem: crop, clamped tilt and
/// normalized quarter turns, or nil when the stem is unedited.
public struct FinalizeStemEdit: Sendable, Equatable {
    public let crop: CropRect?
    public let tilt: Double
    public let turns: Int

    package static func effective(in session: Session, stem: String) -> FinalizeStemEdit? {
        let crop = session.crop(for: stem)
        let rawTilt = session.tilt(for: stem)
        let tilt = rawTilt.isFinite ? min(max(rawTilt, -45), 45) : 0
        let effectiveTilt = abs(tilt) >= 0.05 ? tilt : 0
        let turns = ((session.quarterTurns(for: stem) % 4) + 4) % 4
        guard !(crop?.isFullFrame ?? true) || effectiveTilt != 0 || turns != 0 else { return nil }
        return FinalizeStemEdit(crop: crop, tilt: effectiveTilt, turns: turns)
    }
}

/// Everything the session holds, captured under the session lock and before any
/// destination exists. Handed to `FinalizeHooks.prepare` so a host can refuse a
/// session without moving a byte (`docs/REMOTE-CULL.md` §8).
/// What Finalize is about to move, handed to the host's hooks under the session
/// lock: the sidecar it acts on, the files on disk and the state it read. Public
/// because `ServerFinalize.run` hands it to a host's `beforeMoves` and the Mac's
/// `LibraryClient` stages its Immich rows from it (docs/ARCHITECTURE.md §5).
public struct FinalizePreparation {
    /// Session date folder name.
    public let date: String
    /// The sidecar as Finalize read it.
    public let session: Session
    /// Every scanned source file identity (JPGs, RAWs, orphans) keyed by filename.
    public let identities: [String: FinalizeIdentity]
    /// Every JPG pair on disk in this session folder (uppercased stem, source
    /// JPG path, and the RAW that goes with it when there is one). Uses plain
    /// value fields so `FinalizeSafety.swift` stays standalone for focused check
    /// builds.
    public let jpgPairs: [(stem: String, jpg: URL, raw: URL?)]
    /// Every RAW that has no JPG beside it, keyed by uppercased stem: Finalize
    /// archives those too (unless the host trashes a rejected one), so a host can
    /// describe them the way it describes a JPG pair's files.
    public let orphanRAWs: [(stem: String, raw: URL)]
    /// Every photo on disk, by uppercased stem: JPG pairs and orphan RAWs. A
    /// host adds the upload manifest's stems to get the same photo set the
    /// other API routes serve.
    public let stems: [String]
    /// Filenames this run will move to the host's trash: rejected JPGs, their
    /// RAWs, and (with `rejectOrphanRAWs`) rejected orphan RAWs. Inert for the
    /// Mac; a host checks them against its trash folder before anything moves.
    public let rejectedNames: [String]
    /// Every keeper with a RAW — the JPGs the server's Finalize may replace in
    /// the archive with its own render — so a host can check those trash
    /// destinations too. These are candidates; the sidecar's edits decide
    /// which are really replaced.
    public let editedKeepers: [FinalizeEditedKeeper]
    /// Source filename -> the name this run will give it in `archive/<date>/`,
    /// filled in once every destination is planned and before `beforeMoves`
    /// runs (the same map `FinalizeResult.archivedNames` reports afterwards).
    /// Finalize suffixes a colliding name, so the inbox name is not the archived
    /// one; a host stages its Immich rows from this map (docs/ARCHITECTURE.md 5).
    public var plannedArchiveNames: [String: String] = [:]
}

/// Only per-invocation seams. Production never reads a Trash override from config/environment.
package struct FinalizeHooks {
    package var boundary: ((String, URL) throws -> Void)?
    package var trash: ((URL) throws -> URL?)?
    /// Runs after the session lock is taken and the session is scanned, before
    /// any destination folder is created. Throwing aborts with nothing moved.
    package var prepare: ((FinalizePreparation) throws -> Void)?
    /// Runs under the session lock after every preflight and destination check
    /// (including `strictDestinations`) has passed and before any claims folder
    /// or move starts. A server host renders its edited keepers here so a
    /// refused finalize never renders and no edit can land in between; it stages
    /// the session's Immich queue rows here too, from exactly the sidecar and
    /// pairs about to move, before a byte does.
    package var beforeMoves: ((FinalizePreparation) throws -> Void)?
    /// Opt-in: refuse a destination name that is already taken instead of
    /// suffixing it with `_2`. Off by default — the Mac suffixes while the
    /// owner watches; a headless host has nobody to ask.
    package var strictDestinations: Bool
    /// Runs once every move succeeded and before the emptied session folder and
    /// its sidecar are removed. A host writes its durable finalized marker here
    /// (`docs/REMOTE-CULL.md` §7/§8), so the window between the last move and
    /// the marker is as small as it can be, and a host records its own commit in
    /// the same breath; a throw from either leaves the recovery record the run
    /// still holds in place.
    package var allMoved: (() throws -> Void)?
    /// Opt-in: a RAW-only stem decided `reject` goes through the `trash` seam
    /// like any other reject. Off by default — the Mac archives orphan RAWs
    /// whatever the decision (`docs/CORE-SPEC.md` §7).
    package var rejectOrphanRAWs: Bool
    /// Opt-in: where a decision that is not an error goes — a render that could
    /// not be used so the original JPG was archived. Never a failure path.
    package var log: ((String) -> Void)?
    package init(boundary: ((String, URL) throws -> Void)? = nil,
                 trash: ((URL) throws -> URL?)? = nil,
                 prepare: ((FinalizePreparation) throws -> Void)? = nil,
                 beforeMoves: ((FinalizePreparation) throws -> Void)? = nil,
                 strictDestinations: Bool = false,
                 allMoved: (() throws -> Void)? = nil,
                 rejectOrphanRAWs: Bool = false,
                 log: ((String) -> Void)? = nil) {
        self.boundary = boundary; self.trash = trash
        self.prepare = prepare; self.beforeMoves = beforeMoves
        self.strictDestinations = strictDestinations
        self.allMoved = allMoved; self.rejectOrphanRAWs = rejectOrphanRAWs
        self.log = log
    }
}
