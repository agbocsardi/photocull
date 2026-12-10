import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// UploadSessions.swift — the host side of the v2 upload flow
// (docs/ARCHITECTURE.md §3.2 upload routes, §2.1 staging).
//
// A client (the Mac in Home Server mode) ingests an SD card into a local spool,
// chooses the session id itself and declares what it is about to send:
//
//   POST /api/uploads/sessions  →  LibraryUploads.declare(_:in:)
//   GET  /api/uploads/sessions/{id}  →  LibraryUploads.status(sessionID:in:)
//   PUT  .../files/{name}?offset=N   →  LibraryUploads.beginWrite(...) + write + finish
//
// The declaration creates the session (an opaque id, so two shoots on one
// calendar day never collide) and writes its `photos` rows with the declared
// name, size, SHA-256 and mtime in the `missing` state. Bytes are then streamed
// into `<root>/.photocull/staging/`; the final byte verifies SHA-256, applies
// the declared mtime, moves the file into `inbox/<session-folder>/` without ever
// overwriting an existing name, and only then records the slot `complete` (with
// `received`) in one transaction, bumping `rev`.
//
// Invariants this file owns:
//   • Every operation first asks `LibraryStore.requireWritable`, so a
//     `finalizing`/`recovering` session refuses uploads (409) and a `finalized`
//     one is gone (410).
//   • A declaration is immutable once made: re-declaring the same file is a
//     no-op, re-declaring it with different bytes is a conflict, and a complete
//     file is write-once.
//   • The staged bytes are truth for how far a file got: an offset must equal
//     them, so a retry after a crash resumes exactly where it stopped.
//   • A file is never placed over an existing name, and a file is never
//     recorded `complete` unless its bytes are on disk with the declared hash.
//     A destination that already holds those exact bytes (an earlier request
//     died between its move and its commit) is adopted, not rewritten — and
//     stamped with the declared mtime, so the row and the file agree.
//   • One request writes one declared file at a time, guarded by a per-file
//     flock in staging that is held from `beginWrite` through the commit and
//     is never unlinked (so every request contends on the same inode). The
//     lock is not the staging inode: it survives the move that frees `.part`.
//   • Nothing in the inbox is ever unlinked here. A commit the store refuses
//     (the session stopped accepting writes, say) leaves the landed file in
//     the session folder and returns the store's error: the bytes are the
//     client's original, a retried request adopts them, and nothing in this
//     file can lose them.
//   • A declaration never supplies the hash of a file that is already on disk:
//     the bytes are read and hashed first, and other bytes are a conflict. A
//     slot is never reported complete on an unverified hash, because the
//     client may then evict its only verified copy.
//   • Hashing never happens under the store's write lock: the bytes are hashed
//     through a descriptor before the transaction, and the transaction records
//     the hash only after checking that the name still resolves to that very
//     dev+inode, size and mtime. Other bytes are a conflict, nothing recorded.
//   • Every step is ordered write → fsync → verify → mtime → fsync → rename →
//     fsync of the destination directory, and a directory this file creates is
//     flushed in its parent.
//   • `status` reads progress from the staged bytes instead of a stored
//     counter, so a crashed request cannot leave a stale `received` behind.
//
// Interaction with InboxReconcile: a declared slot (`*_name` set, state
// `missing`/`partial`) is an upload in flight, and the scan leaves such a slot
// exactly as this file wrote it — including a declared stem that has no bytes
// yet, which is never mistaken for a deleted photo.

/// One file of a manifest: the bytes the client will send and how to check them.
public struct UploadFile: Sendable, Equatable {
    /// File name inside the session folder, e.g. `DSCF1234.RAF`.
    public var name: String
    public var size: Int64
    /// 64 lowercase hex digits.
    public var sha256: String
    /// Modification time to stamp on the landed file, in nanoseconds since the epoch.
    public var mtimeNS: Int64

    public init(name: String, size: Int64, sha256: String, mtimeNS: Int64) {
        self.name = name
        self.size = size
        self.sha256 = sha256
        self.mtimeNS = mtimeNS
    }
}

/// One declared photo pair. At least one of `jpg`/`raw` is normally set; a photo
/// with neither declares nothing and is refused.
public struct UploadPhoto: Sendable, Equatable {
    /// Stem of the pair; must be the uppercased stem of each declared file name.
    public var stem: String
    public var jpg: UploadFile?
    public var raw: UploadFile?

    public init(stem: String, jpg: UploadFile? = nil, raw: UploadFile? = nil) {
        self.stem = stem
        self.jpg = jpg
        self.raw = raw
    }
}

/// `POST /api/uploads/sessions`: the client's session id, its archive date and
/// everything it is going to upload. Declaring the same manifest again is a
/// no-op, which is what makes the route safe to retry.
public struct UploadManifest: Sendable, Equatable {
    /// Client-generated opaque id; also the session's `inbox/` folder name.
    public var id: String
    /// `YYYY-MM-DD` or `undated`, the `archive/<date>/` bucket Finalize uses.
    public var date: String
    public var photos: [UploadPhoto]

    public init(id: String, date: String, photos: [UploadPhoto]) {
        self.id = id
        self.date = date
        self.photos = photos
    }
}

/// The two slots of a `photos` row, i.e. `jpg_*` and `raw_*`.
public enum UploadSlot: String, Sendable, CaseIterable {
    case jpg, raw
}

/// Upload state of one declared file.
public struct UploadFileStatus: Sendable, Equatable {
    public var slot: UploadSlot
    public var name: String
    public var size: Int64
    public var state: PhotoFileState
    /// Bytes accepted so far; equals `size` once `state` is `complete`.
    public var received: Int64

    public init(slot: UploadSlot, name: String, size: Int64,
                state: PhotoFileState, received: Int64) {
        self.slot = slot
        self.name = name
        self.size = size
        self.state = state
        self.received = received
    }
}

/// Upload state of one stem, mirroring the `photos` row.
public struct UploadPhotoStatus: Sendable, Equatable {
    public var stem: String
    public var jpg: UploadFileStatus?
    public var raw: UploadFileStatus?

    public init(stem: String, jpg: UploadFileStatus?, raw: UploadFileStatus?) {
        self.stem = stem
        self.jpg = jpg
        self.raw = raw
    }
}

/// `GET /api/uploads/sessions/{id}`: the session and, per file, whether it is
/// still missing, partially staged (and how much), or complete on disk.
public struct UploadSessionStatus: Sendable, Equatable {
    public var session: SessionRecord
    /// Sorted by stem, like `LibraryStore.photos(sessionID:)`.
    public var photos: [UploadPhotoStatus]

    public init(session: SessionRecord, photos: [UploadPhotoStatus]) {
        self.session = session
        self.photos = photos
    }
}

/// An upload refusal. The routes map `conflict`/`offsetMismatch`/
/// `exceedsDeclaredSize` to 409, `unknownFile` to 404 and the rest to 400/500;
/// session-state refusals stay `LibraryStoreError` (409 finalizing/recovering,
/// 410 finalized, 404 unknown).
public enum UploadError: Error, Equatable, Sendable {
    /// The manifest itself is unusable (bad id, bad file name, bad hash...).
    case invalidDeclaration(String)
    /// The request contradicts state the host already committed: a different
    /// file is declared for this slot, the file is complete, the destination
    /// name is taken, or another writer holds the staging file.
    case conflict(String)
    /// No declared file has this name in this session.
    case unknownFile(String)
    /// `offset` is not the number of bytes staged for this file.
    case offsetMismatch(name: String, expected: Int64, held: Int64)
    /// A write would go past the declared size.
    case exceedsDeclaredSize(name: String, declared: Int64, attempted: Int64)
    /// The staged bytes do not hash to the declared SHA-256; they were discarded.
    case hashMismatch(name: String, expected: String, actual: String)
    /// A filesystem step failed (open, read, write, fsync, rename).
    case storage(String)
}

/// The v2 upload flow over a `LibraryStore`. Stateless: every call takes the
/// store, so two hosts (or two requests) can share one library.
public enum LibraryUploads {
    // MARK: Locations

    /// `<root>/.photocull/staging/`, where partial uploads live (§2.1).
    public static func stagingDirectory(in store: LibraryStore) -> URL {
        store.rootURL.appendingPathComponent(".photocull", isDirectory: true)
            .appendingPathComponent("staging", isDirectory: true)
    }

    /// `<root>/inbox/<session-folder>`.
    public static func inboxFolder(in store: LibraryStore, folderName: String) -> URL {
        store.rootURL.appendingPathComponent("inbox", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
    }

    /// `<root>/inbox/<session-folder>`, pinned. Any directory that has to be
    /// created is flushed in its parent (`ensureChildDirectory`), because a new
    /// directory entry is durable only once its parent is synced.
    static func pinnedInboxFolder(in store: LibraryStore, folderName: String) throws -> FinalizeDirectory {
        let root = try FinalizeDirectory(store.rootURL)
        let inbox = try root.ensureChildDirectory("inbox")
        return try inbox.ensureChildDirectory(folderName)
    }

    /// `<root>/.photocull/staging/`, pinned and created the same durable way.
    static func pinnedStaging(in store: LibraryStore) throws -> FinalizeDirectory {
        let root = try FinalizeDirectory(store.rootURL)
        let photocull = try root.ensureChildDirectory(".photocull")
        return try photocull.ensureChildDirectory("staging")
    }

    // MARK: Declare / resume

    /// Creates (or resumes) an upload session and declares its files.
    ///
    /// The session row, the `inbox/<id>` folder and the declared `photos` rows
    /// are created only as far as they are missing, so a client retrying after
    /// a lost response gets the same session back with the same `rev`. Any
    /// declaration that would change a file already declared — or describe a
    /// complete one differently — throws `UploadError.conflict` and writes
    /// nothing.
    ///
    /// `jpgExtensions`/`rawExtensions` are the configured sets `FilePairs` and
    /// `InboxReconcile` classify a folder with (uppercased, without the dot): a
    /// name in the wrong set would be recorded `complete` here and paired
    /// differently on the next scan, so it is refused instead.
    @discardableResult
    public static func declare(_ manifest: UploadManifest, in store: LibraryStore,
                               jpgExtensions: Set<String>, rawExtensions: Set<String>,
                               now: Int64 = LibraryStore.nowMilliseconds()) throws -> UploadSessionStatus {
        let manifest = try validated(manifest, jpgExtensions: jpgExtensions,
                                    rawExtensions: rawExtensions)

        let session: SessionRecord
        if let existing = try store.session(id: manifest.id) {
            session = try resumable(existing, date: manifest.date, in: store)
        } else {
            do {
                session = try store.createSession(id: manifest.id, date: manifest.date,
                                                  folderName: manifest.id, now: now)
            } catch {
                // Two declares raced: the loser adopts the winner's session.
                guard let existing = try store.session(id: manifest.id) else { throw error }
                session = try resumable(existing, date: manifest.date, in: store)
            }
        }

        // The session is the truth; the folder is what makes the files land.
        let folder = try pinnedInboxFolder(in: store, folderName: session.folderName)

        // Read the manifest's on-disk files before the write lock is taken: a
        // hash taken inside `updatePhotos` would hold the store's write lock
        // for the whole read of a RAW, far past the 5 s other writers wait.
        let hashes = try onDiskHashes(of: manifest, sessionID: session.id,
                                      in: store, folder: folder)
        LibraryUploads.beforeCommit?()

        try store.updatePhotos(sessionID: session.id) { rows in
            var upserts: [PhotoRecord] = []
            for photo in manifest.photos {
                var row = rows[photo.stem] ?? PhotoRecord(sessionID: session.id, stem: photo.stem)
                try declare(.jpg, photo.jpg, in: &row, folder: folder, hashes: hashes)
                try declare(.raw, photo.raw, in: &row, folder: folder, hashes: hashes)
                upserts.append(row)
            }
            return (upserts, [])
        }
        return try status(sessionID: session.id, in: store)
    }

    /// Test seam: called after the bytes are hashed and before the transaction
    /// that records them (a declaration's on-disk files, and a finished
    /// upload's move or adoption), so a test can change a name — or the
    /// session — in between. Never set in production.
    package nonisolated(unsafe) static var beforeCommit: (() -> Void)?

    /// The hash of every file this declaration is about to record one for, read
    /// outside the store's write lock. Keyed by the row and slot that declared
    /// it; the transaction re-checks each name against the identity held here.
    private static func onDiskHashes(of manifest: UploadManifest, sessionID: String,
                                     in store: LibraryStore,
                                     folder: FinalizeDirectory) throws -> [OnDiskHashKey: OnDiskHash] {
        let rows = try store.photos(sessionID: sessionID)
        var hashes: [OnDiskHashKey: OnDiskHash] = [:]
        for photo in manifest.photos {
            guard let row = rows.first(where: { $0.stem == photo.stem }) else { continue }
            for (slot, file) in [(UploadSlot.jpg, photo.jpg), (.raw, photo.raw)] {
                guard let file else { continue }
                let stored = row[slot]
                // Only a file a scan found complete can need a hash the scan
                // could not know; everything else is declared or refused.
                guard stored.name == file.name, stored.state == .complete,
                      stored.sha256 == nil, stored.size == file.size,
                      stored.mtimeNS == file.mtimeNS else { continue }
                // A file that cannot be read as declared gets no claim, and the
                // transaction refuses the declaration as a conflict.
                if let hash = hashOnDisk(file, in: folder) {
                    hashes[OnDiskHashKey(stem: photo.stem, slot: slot)] = hash
                }
            }
        }
        return hashes
    }

    /// `declare` with the running configuration's extension sets.
    @discardableResult
    public static func declare(_ manifest: UploadManifest, in store: LibraryStore,
                               config: PCConfig,
                               now: Int64 = LibraryStore.nowMilliseconds()) throws -> UploadSessionStatus {
        try declare(manifest, in: store, jpgExtensions: config.jpgExtSet,
                    rawExtensions: config.rawExtSet, now: now)
    }

    /// The session a declaration continues: it must be dated like the manifest
    /// and must still be `open` (a finalize in flight owns the folder).
    private static func resumable(_ session: SessionRecord, date: String,
                                  in store: LibraryStore) throws -> SessionRecord {
        guard session.date == date else {
            throw UploadError.conflict(
                "session \(session.id) is dated \(session.date), not \(date)")
        }
        return try store.requireWritable(sessionID: session.id)
    }

    // MARK: Status

    /// Per-file upload state of a session. Read-only, so it answers for any
    /// status; a write against a non-`open` session is refused instead.
    ///
    /// Progress is read from the staged bytes rather than stored, so it can
    /// never freeze at a value a crashed request left behind: `partial` means
    /// "bytes are in staging", and `received` is exactly what a resume must
    /// start at.
    public static func status(sessionID: String, in store: LibraryStore) throws -> UploadSessionStatus {
        guard let session = try store.session(id: sessionID) else {
            throw LibraryStoreError.sessionNotFound(sessionID)
        }
        let staging = stagingDirectory(in: store)
        let photos = try store.photos(sessionID: sessionID).map { row in
            UploadPhotoStatus(stem: row.stem,
                              jpg: fileStatus(.jpg, of: row, sessionID: sessionID, staging: staging),
                              raw: fileStatus(.raw, of: row, sessionID: sessionID, staging: staging))
        }
        return UploadSessionStatus(session: session, photos: photos)
    }

    private static func fileStatus(_ slot: UploadSlot, of row: PhotoRecord, sessionID: String,
                                   staging: URL) -> UploadFileStatus? {
        let stored = row[slot]
        guard let name = stored.name, let size = stored.size else { return nil }
        if stored.state == .complete {
            return UploadFileStatus(slot: slot, name: name, size: size,
                                    state: .complete, received: size)
        }
        let held = stagedBytes(sessionID: sessionID, name: name, staging: staging)
        return UploadFileStatus(slot: slot, name: name, size: size,
                                state: held > 0 ? .partial : .missing, received: held)
    }

    /// The size of a file's staging file, or 0 when it has none (or the entry
    /// is not a plain regular file).
    private static func stagedBytes(sessionID: String, name: String, staging: URL) -> Int64 {
        var st = stat()
        let path = staging.appendingPathComponent(partName(sessionID: sessionID, name: name)).path
        guard lstat(path, &st) == 0, isRegularFile(st) else { return 0 }
        return Int64(st.st_size)
    }

    // MARK: Write

    /// Opens the staging file of one declared file for an append at `offset`,
    /// which must equal the bytes already staged. Feed the body to
    /// `UploadWriter.write` and call `finish()` at the end of the request.
    ///
    /// Refuses a session that is not `open`, a name the manifest did not
    /// declare, a completed file (write-once), an offset that disagrees with
    /// the staged bytes, and a file another request is already appending to.
    ///
    /// The request holds the file's staging lock until the writer closes, so no
    /// second request can be between its move and its commit on this name.
    public static func beginWrite(sessionID: String, name: String, offset: Int64,
                                  in store: LibraryStore) throws -> UploadWriter {
        _ = try store.requireWritable(sessionID: sessionID)
        guard let declared = try declaredFile(sessionID: sessionID, name: name, in: store) else {
            throw UploadError.unknownFile(name)
        }
        guard offset >= 0, offset <= declared.file.size else {
            throw UploadError.exceedsDeclaredSize(name: name, declared: declared.file.size,
                                                 attempted: offset)
        }

        let staging = try pinnedStaging(in: store)
        let partName = Self.partName(sessionID: sessionID, name: name)
        // The lock file is not the `.part` file and is never unlinked: the move
        // into the inbox frees the `.part` name, and a retry that starts then
        // must contend on the same inode instead of locking a new one.
        let lockFD = try acquireFileLock(in: staging, part: partName, name: name)
        do {
            // Read again under the lock: a request that finished while this one
            // was waiting has committed (or been refused) already.
            guard let latest = try declaredFile(sessionID: sessionID, name: name, in: store) else {
                throw UploadError.unknownFile(name)
            }
            guard latest.state != .complete else {
                throw UploadError.conflict("\(name) is already complete and is write-once")
            }
            guard latest.file == declared.file, latest.stem == declared.stem else {
                throw UploadError.conflict("the declaration of \(name) changed; retry")
            }
            let fd = openat(staging.fd, partName,
                            O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
            guard fd >= 0 else {
                throw UploadError.storage("cannot open the staging file for \(name)")
            }
            do {
                var openStat = stat(), pathStat = stat()
                guard fstat(fd, &openStat) == 0, isRegularFile(openStat) else {
                    throw UploadError.storage("the staging file for \(name) is not a regular file")
                }
                // The name must still be the file we opened: a swapped staging
                // file would otherwise be appended to, hashed and renamed.
                guard fstatat(staging.fd, partName, &pathStat, AT_SYMLINK_NOFOLLOW) == 0,
                      FinalizeIdentity(openStat).sameObject(FinalizeIdentity(pathStat)) else {
                    throw UploadError.conflict("the staging file for \(name) changed; retry")
                }
                let held = Int64(openStat.st_size)
                guard held <= declared.file.size else {
                    throw UploadError.conflict(
                        "\(name) holds \(held) staged bytes, more than its declared \(declared.file.size)")
                }
                guard held == offset else {
                    throw UploadError.offsetMismatch(name: name, expected: offset, held: held)
                }
                guard lseek(fd, off_t(held), SEEK_SET) >= 0 else {
                    throw UploadError.storage("cannot seek the staging file for \(name)")
                }
                return UploadWriter(store: store, sessionID: sessionID, stem: latest.stem,
                                    slot: latest.slot, file: latest.file, partName: partName,
                                    staging: staging, fd: fd, lockFD: lockFD, received: held)
            } catch {
                close(fd)
                throw error
            }
        } catch {
            _ = directoryFlock(lockFD, LOCK_UN)
            close(lockFD)
            throw error
        }
    }

    /// Takes the declared file's stable flock in `staging` and returns its
    /// descriptor; the caller holds it until the request ends.
    private static func acquireFileLock(in staging: FinalizeDirectory, part: String,
                                       name: String) throws -> Int32 {
        let lockName = (part as NSString).deletingPathExtension + ".lock"
        for _ in 0..<2 {
            let fd = openat(staging.fd, lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                throw UploadError.storage("cannot open the lock file of \(name)")
            }
            guard directoryFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let code = errno
                close(fd)
                guard code == EWOULDBLOCK || code == EAGAIN else {
                    throw UploadError.storage("cannot lock \(name)")
                }
                throw UploadError.conflict("\(name) is already being written")
            }
            var opened = stat(), onDisk = stat()
            guard fstat(fd, &opened) == 0, isRegularFile(opened) else {
                _ = directoryFlock(fd, LOCK_UN)
                close(fd)
                throw UploadError.storage("the lock file of \(name) is not a regular file")
            }
            if fstatat(staging.fd, lockName, &onDisk, AT_SYMLINK_NOFOLLOW) == 0,
               FinalizeIdentity(opened).sameObject(FinalizeIdentity(onDisk)) {
                return fd
            }
            _ = directoryFlock(fd, LOCK_UN)
            close(fd)
        }
        throw UploadError.conflict("the lock of \(name) changed; retry")
    }

    /// Removes a finalized session's leftovers from `.photocull/staging/` — the
    /// `.part` and `.lock` file of every file it declared (§2.4: a finalized
    /// date keeps no upload staging). Only those names are touched, through the
    /// pinned, no-follow staging folder, and `unlinkat` removes a symlink itself,
    /// never what it points at. A lock another request still holds is left
    /// alone with its `.part`. Best effort: a leftover is inert.
    public static func removeStaging(sessionID: String, in store: LibraryStore) {
        guard let root = try? FinalizeDirectory(store.rootURL),
              let photocull = try? root.openExistingChildDirectory(".photocull"),
              let staging = try? photocull.openExistingChildDirectory("staging"),
              let rows = try? store.photos(sessionID: sessionID) else { return }
        for row in rows {
            for slot in UploadSlot.allCases {
                guard let name = row[slot].name else { continue }
                let part = partName(sessionID: sessionID, name: name)
                let lockName = (part as NSString).deletingPathExtension + ".lock"
                let fd = openat(staging.fd, lockName, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                if fd >= 0 {
                    defer { close(fd) }
                    // A writer still holds it: not ours to remove.
                    guard directoryFlock(fd, LOCK_EX | LOCK_NB) == 0 else { continue }
                    _ = unlinkat(staging.fd, part, 0)
                    _ = unlinkat(staging.fd, lockName, 0)
                } else if errno == ENOENT {
                    // No lock file: no writer can hold it. Any other open
                    // error is uncertain, so the `.part` stays.
                    _ = unlinkat(staging.fd, part, 0)
                }
            }
        }
    }

    /// The staging file shared by every request writing one declared file.
    private static func partName(sessionID: String, name: String) -> String {
        SyncHash.hex(Data("\(sessionID)\u{0}\(name)".utf8)) + ".part"
    }

    // MARK: Declared files

    private struct DeclaredFile {
        var stem: String
        var slot: UploadSlot
        var file: UploadFile
        var state: PhotoFileState
    }

    private static func declaredFile(sessionID: String, name: String,
                                     in store: LibraryStore) throws -> DeclaredFile? {
        for row in try store.photos(sessionID: sessionID) {
            for slot in UploadSlot.allCases {
                let stored = row[slot]
                guard stored.name == name else { continue }
                guard let size = stored.size, let sha = stored.sha256,
                      let mtime = stored.mtimeNS else {
                    throw UploadError.storage("\(name) is declared without its size or hash")
                }
                return DeclaredFile(stem: row.stem, slot: slot,
                                    file: UploadFile(name: name, size: size, sha256: sha,
                                                     mtimeNS: mtime),
                                    state: stored.state)
            }
        }
        return nil
    }

    // MARK: Declaration merge

    /// Applies one declared file to a row. A slot with no declaration takes the
    /// manifest's file; a matching declaration is a no-op (so a retried
    /// request writes nothing and bumps no `rev`); anything else is a conflict,
    /// because a declared file — and a complete one above all — is immutable.
    ///
    /// A hash is recorded for a file a scan already found `complete` (it cannot
    /// know the hash) only once the bytes in `folder` have been read and hashed:
    /// the client evicts its spool copy on a reported hash, so a hash the disk
    /// does not have would lose the only verified copy. The read happened
    /// before this transaction (`onDiskHashes`); `hashes` holds its result, and
    /// it is only used while `folder/name` still resolves to the very file that
    /// was hashed.
    private static func declare(_ slot: UploadSlot, _ file: UploadFile?,
                                in row: inout PhotoRecord, folder: FinalizeDirectory,
                                hashes: [OnDiskHashKey: OnDiskHash]) throws {
        let stored = row[slot]
        guard let file else {
            guard stored.name == nil else {
                throw UploadError.conflict(
                    "the manifest drops the declared \(slot.rawValue) \(stored.name ?? "") of \(row.stem)")
            }
            return
        }
        guard let name = stored.name else {
            row[slot] = SlotValue(name: file.name, size: file.size, sha256: file.sha256,
                                  mtimeNS: file.mtimeNS, state: .missing, received: 0)
            return
        }
        guard name == file.name else {
            throw UploadError.conflict(
                "\(slot.rawValue) of \(row.stem) is declared as \(name), not \(file.name)")
        }
        guard stored.size == file.size, stored.mtimeNS == file.mtimeNS else {
            throw UploadError.conflict(
                "\(file.name) is declared with other bytes (size \(stored.size ?? -1), not \(file.size))")
        }
        if stored.state == .complete {
            if let recorded = stored.sha256 {
                guard recorded == file.sha256 else {
                    throw UploadError.conflict("\(file.name) is on record with another SHA-256")
                }
            } else {
                let key = OnDiskHashKey(stem: row.stem, slot: slot)
                guard let hash = hashes[key], hash.stillNames(file.name, in: folder) else {
                    throw UploadError.conflict("\(file.name) changed on disk; retry the declaration")
                }
                guard hash.sha256 == file.sha256 else {
                    throw UploadError.conflict(
                        "\(file.name) is on disk with other bytes than the declared SHA-256")
                }
            }
            row[slot] = SlotValue(name: name, size: file.size, sha256: file.sha256,
                                  mtimeNS: file.mtimeNS, state: .complete, received: file.size)
            return
        }
        guard stored.sha256 == file.sha256 else {
            throw UploadError.conflict(
                "\(file.name) is declared with another SHA-256 than the one on record")
        }
    }

    /// Hashes `folder/name` through a descriptor — never through the path twice —
    /// and records the descriptor's identity. Nil when the name is not a regular
    /// file of the declared size: a hash is only taken from bytes that were read.
    private static func hashOnDisk(_ file: UploadFile, in folder: FinalizeDirectory) -> OnDiskHash? {
        var before = stat()
        guard fstatat(folder.fd, file.name, &before, AT_SYMLINK_NOFOLLOW) == 0,
              isRegularFile(before), Int64(before.st_size) == file.size else { return nil }
        let fd = openat(folder.fd, file.name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        // The full identity (inode, size, mtime) before and after the read must
        // be the same: a file written to while it was hashed gets no hash.
        var opened = stat()
        guard fstat(fd, &opened) == 0, isRegularFile(opened),
              FinalizeIdentity(before) == FinalizeIdentity(opened) else { return nil }
        guard let sha256 = try? SyncHash.hex(fd: fd) else { return nil }
        var after = stat()
        guard fstat(fd, &after) == 0,
              FinalizeIdentity(opened) == FinalizeIdentity(after) else { return nil }
        // The row is recorded with the declared mtime, so the file must carry
        // it; otherwise the next scan would see a change and drop the hash.
        let identity = FinalizeIdentity(after)
        guard identity.seconds * 1_000_000_000 + identity.nanos == file.mtimeNS else { return nil }
        return OnDiskHash(identity: identity, sha256: sha256)
    }

    // MARK: Manifest validation

    /// Normalizes the manifest (uppercased stems) and rejects anything the flow
    /// could not carry out: an id that is not a folder name, a date that is not
    /// a date bucket, a file name that does not belong to its stem or to its
    /// slot's extension set, a duplicate stem or name, a size or mtime that
    /// cannot be staged or applied.
    private static func validated(_ manifest: UploadManifest, jpgExtensions: Set<String>,
                                  rawExtensions: Set<String>) throws -> UploadManifest {
        guard WireValidation.plainComponent(manifest.id) else {
            throw UploadError.invalidDeclaration("session id \(manifest.id) is not a folder name")
        }
        guard manifest.date == "undated" || LibraryStore.date(forInboxFolder: manifest.date) == manifest.date else {
            throw UploadError.invalidDeclaration("date \(manifest.date) is not YYYY-MM-DD or undated")
        }
        // Uppercased, like `PCConfig.jpgExtSet`/`rawExtSet`, which `FilePairs`
        // and `InboxReconcile` pair a folder with.
        let jpg = Set(jpgExtensions.map { $0.uppercased() })
        let raw = Set(rawExtensions.map { $0.uppercased() })

        var stems = Set<String>()
        var names = Set<String>()
        var photos: [UploadPhoto] = []
        photos.reserveCapacity(manifest.photos.count)
        for photo in manifest.photos {
            let stem = photo.stem.uppercased()
            guard !stem.isEmpty else {
                throw UploadError.invalidDeclaration("a photo has an empty stem")
            }
            guard stems.insert(stem).inserted else {
                throw UploadError.invalidDeclaration("stem \(stem) is declared twice")
            }
            guard photo.jpg != nil || photo.raw != nil else {
                throw UploadError.invalidDeclaration("stem \(stem) declares no file")
            }
            for (slot, file) in [(UploadSlot.jpg, photo.jpg), (.raw, photo.raw)] {
                guard let file else { continue }
                try validate(file, slot: slot, stem: stem,
                             extensions: slot == .jpg ? jpg : raw)
                guard names.insert(file.name).inserted else {
                    throw UploadError.invalidDeclaration("file \(file.name) is declared twice")
                }
            }
            photos.append(UploadPhoto(stem: stem, jpg: photo.jpg, raw: photo.raw))
        }
        return UploadManifest(id: manifest.id, date: manifest.date, photos: photos)
    }

    private static func validate(_ file: UploadFile, slot: UploadSlot, stem: String,
                                 extensions: Set<String>) throws {
        guard WireValidation.plainComponent(file.name) else {
            throw UploadError.invalidDeclaration("file name \(file.name) is not a plain file name")
        }
        let nameStem = (file.name as NSString).deletingPathExtension.uppercased()
        guard nameStem == stem else {
            throw UploadError.invalidDeclaration(
                "file \(file.name) belongs to stem \(nameStem), not \(stem)")
        }
        // The same classification `FilePairs.scan` makes: a name whose extension
        // is in the other set would be recorded complete here and then paired as
        // a different photo (or dropped) on the next scan.
        let nameExtension = (file.name as NSString).pathExtension.uppercased()
        guard extensions.contains(nameExtension) else {
            throw UploadError.invalidDeclaration(
                "\(file.name) is declared as the \(slot.rawValue) of \(stem), but \(nameExtension) is not one of its extensions")
        }
        guard file.size >= 0 else {
            throw UploadError.invalidDeclaration("\(file.name) has a negative size")
        }
        guard SyncHash.isValid(file.sha256) else {
            throw UploadError.invalidDeclaration("\(file.name) has no lowercase hex SHA-256")
        }
        guard file.mtimeNS >= 0 else {
            throw UploadError.invalidDeclaration("\(file.name) has a negative mtime")
        }
    }

}

// MARK: - Slot access

/// One `jpg_*`/`raw_*` column group of a `photos` row.
struct SlotValue: Equatable {
    var name: String?
    var size: Int64?
    var sha256: String?
    var mtimeNS: Int64?
    var state: PhotoFileState
    var received: Int64
}

extension PhotoRecord {
    subscript(slot: UploadSlot) -> SlotValue {
        get {
            switch slot {
            case .jpg:
                return SlotValue(name: jpgName, size: jpgSize, sha256: jpgSHA256,
                                 mtimeNS: jpgMTimeNS, state: jpgState, received: jpgReceived)
            case .raw:
                return SlotValue(name: rawName, size: rawSize, sha256: rawSHA256,
                                 mtimeNS: rawMTimeNS, state: rawState, received: rawReceived)
            }
        }
        set {
            switch slot {
            case .jpg:
                jpgName = newValue.name; jpgSize = newValue.size; jpgSHA256 = newValue.sha256
                jpgMTimeNS = newValue.mtimeNS; jpgState = newValue.state
                jpgReceived = newValue.received
            case .raw:
                rawName = newValue.name; rawSize = newValue.size; rawSHA256 = newValue.sha256
                rawMTimeNS = newValue.mtimeNS; rawState = newValue.state
                rawReceived = newValue.received
            }
        }
    }
}

// MARK: - On-disk hashes

/// The row and slot a hash read from disk belongs to.
struct OnDiskHashKey: Hashable {
    var stem: String
    var slot: UploadSlot
}

/// A SHA-256 read from a file already on disk — outside the store's write lock —
/// together with the identity of the file it was read from.
struct OnDiskHash {
    var identity: FinalizeIdentity
    var sha256: String

    /// True when `name` in `folder` still resolves to that very file, i.e. to
    /// the bytes that were hashed: the same device and inode with the same size
    /// and mtime. A name that was replaced, unlinked or rewritten does not.
    ///
    /// Limit: an in-place rewrite of the same size that also restores the mtime
    /// (or lands within the filesystem's mtime granularity) is indistinguishable
    /// by identity. The server owns `inbox/`; nothing but this code and Finalize
    /// writes there, so this guards against accidents, not a hostile writer.
    func stillNames(_ name: String, in folder: FinalizeDirectory) -> Bool {
        var now = stat()
        return fstatat(folder.fd, name, &now, AT_SYMLINK_NOFOLLOW) == 0
            && FinalizeIdentity(now) == identity
    }
}

// MARK: - Writer

/// One request appending to one declared file. Feed the body to `write`, then
/// `finish`. Not thread-safe; one request owns it. Closing without `finish`
/// (`cancel`, or the request ending) leaves the staged bytes so the next
/// request can resume at their size.
public final class UploadWriter {
    private let store: LibraryStore
    private let sessionID: String
    private let stem: String
    private let slot: UploadSlot
    private let file: UploadFile
    private let partName: String
    private let staging: FinalizeDirectory
    /// The declared file's stable flock in staging; held for the whole request
    /// and released last, after the commit.
    private var lockFD: Int32
    private var fd: Int32
    private var received: Int64

    init(store: LibraryStore, sessionID: String, stem: String, slot: UploadSlot,
         file: UploadFile, partName: String, staging: FinalizeDirectory,
         fd: Int32, lockFD: Int32, received: Int64) {
        self.store = store
        self.sessionID = sessionID
        self.stem = stem
        self.slot = slot
        self.file = file
        self.partName = partName
        self.staging = staging
        self.fd = fd
        self.lockFD = lockFD
        self.received = received
    }

    deinit { closeStaging() }

    /// Bytes the stored staging file holds, i.e. where a resumed request starts.
    public var stagedBytes: Int64 { received }

    /// The declared file this writer appends to.
    public var declaredFile: UploadFile { file }

    /// Stops this request, keeping the staged bytes for a later resume.
    public func cancel() { closeStaging() }

    /// `received + incoming` bytes, or nil when that sum would overflow `Int64`.
    /// A body that cannot be accounted for is refused (`exceedsDeclaredSize`)
    /// instead of trapping the host.
    package static func appendedSize(received: Int64, incoming: Int) -> Int64? {
        guard incoming >= 0 else { return nil }
        let (sum, overflowed) = received.addingReportingOverflow(Int64(incoming))
        return overflowed ? nil : sum
    }

    /// Appends one body chunk. More bytes than the manifest declares are
    /// refused and nothing is written.
    public func write(_ bytes: UnsafeRawBufferPointer) throws {
        guard fd >= 0 else { throw UploadError.storage("the upload of \(file.name) is closed") }
        let attempted = Self.appendedSize(received: received, incoming: bytes.count)
        guard let total = attempted, total <= file.size else {
            throw UploadError.exceedsDeclaredSize(name: file.name, declared: file.size,
                                                 attempted: attempted ?? Int64.max)
        }
        try PosixIO.writeAll(fd: fd, bytes: bytes, action: "staging \(partName)")
        received = total
    }

    public func write(_ data: Data) throws {
        try data.withUnsafeBytes { try write(UnsafeRawBufferPointer($0)) }
    }

    /// Ends this request.
    ///
    /// A short file stays staged and is reported `partial` + `received`. A
    /// complete one is flushed, hashed, stamped with the declared mtime, flushed
    /// again and moved into the session folder without overwriting anything;
    /// the folder is synced and the file only then recorded `complete` in one
    /// transaction (which bumps `rev`). A hash mismatch discards the staged
    /// bytes. A file of that name that already holds the declared bytes (an
    /// earlier request died between its move and this commit) is adopted, and
    /// stamped with the declared mtime, instead of rewritten.
    @discardableResult
    public func finish() throws -> UploadFileStatus {
        guard fd >= 0 else { throw UploadError.storage("the upload of \(file.name) is closed") }
        defer { closeStaging() }
        try PosixIO.fsyncFD(fd, action: "staging \(partName)")
        guard received == file.size else {
            return UploadFileStatus(slot: slot, name: file.name, size: file.size,
                                    state: .partial, received: received)
        }

        // The bytes are all here: check them before anything becomes visible.
        let hash = try SyncHash.hex(fd: fd)
        guard hash == file.sha256 else {
            try? staging.unlink(partName)
            throw UploadError.hashMismatch(name: file.name, expected: file.sha256, actual: hash)
        }
        try applyDeclaredMTime(fd: fd)
        // The mtime is metadata: flush it too, so the landed file cannot come
        // back with a stamp the row does not have.
        try PosixIO.fsyncFD(fd, action: "staging \(partName)")

        // Re-read right before the move: a declaration this request no longer
        // matches (or a file that completed elsewhere) must not land bytes.
        let current = try LibraryUploads.status(sessionID: sessionID, in: store)
        let declaration = current.photos.first { $0.stem == stem }
        let status = slot == .jpg ? declaration?.jpg : declaration?.raw
        guard let status, status.name == file.name, status.size == file.size,
              status.state != .complete else {
            throw UploadError.conflict("\(file.name) is no longer the declared file of \(stem)")
        }
        let session = try store.requireWritable(sessionID: sessionID)

        let inbox = try ensureInboxFolder(session: session)
        var openStat = stat()
        guard fstat(fd, &openStat) == 0, isRegularFile(openStat) else {
            throw UploadError.storage("the staging file for \(file.name) is not a regular file")
        }
        var stagedStat = stat()
        guard fstatat(staging.fd, partName, &stagedStat, AT_SYMLINK_NOFOLLOW) == 0,
              FinalizeIdentity(openStat).sameObject(FinalizeIdentity(stagedStat)) else {
            throw UploadError.conflict("the staged bytes of \(file.name) changed; retry")
        }
        guard exclusiveRename(staging.fd, partName, inbox.fd, file.name) == 0 else {
            let code = errno
            guard code == EEXIST else {
                throw UploadError.storage("cannot move \(file.name) into the session folder")
            }
            // A file of that name is already there. It is never overwritten,
            // but an earlier request may have moved these very bytes and died
            // before the commit below: then the destination is the file, and
            // the staged copy is a duplicate.
            guard let adopted = try adoptExisting(in: inbox) else {
                throw UploadError.conflict(
                    "\(file.name) already exists in the session folder with other bytes and is never overwritten")
            }
            try PosixIO.fsyncFD(inbox.fd, action: "directory \(session.folderName)")
            try? staging.unlink(partName)
            return try commitComplete(inbox: inbox, hashed: adopted)
        }
        try PosixIO.fsyncFD(inbox.fd, action: "directory \(session.folderName)")
        return try commitComplete(inbox: inbox, hashed: OnDiskHash(identity: FinalizeIdentity(openStat),
                                                                 sha256: hash))
    }

    // MARK: Steps

    /// Records the landed file `complete` in one transaction (which bumps
    /// `rev`). `hashed` is the file whose bytes were verified: the transaction
    /// refuses unless the name still resolves to that very file, so the row
    /// never records a hash for other bytes. A store refusal is thrown as it
    /// is and nothing is unlinked: the landed bytes are the client's original,
    /// so they stay in the session folder for a retry (or a scan) to find. The
    /// per-file flock is held across all of this, so no other request can be
    /// mid-commit on the same name.
    private func commitComplete(inbox: FinalizeDirectory, hashed: OnDiskHash) throws -> UploadFileStatus {
        LibraryUploads.beforeCommit?()
        try store.updatePhotos(sessionID: sessionID) { rows in
            guard var row = rows[stem] else {
                throw UploadError.conflict("\(stem) disappeared while uploading \(file.name)")
            }
            let stored = row[slot]
            guard stored.name == file.name, stored.size == file.size,
                  stored.sha256 == file.sha256 else {
                throw UploadError.conflict(
                    "the declaration of \(file.name) changed while it was uploaded")
            }
            guard stored.state != .complete else {
                throw UploadError.conflict("\(file.name) is already complete")
            }
            guard hashed.sha256 == file.sha256, hashed.stillNames(file.name, in: inbox) else {
                throw UploadError.conflict(
                    "\(file.name) changed on disk while it was uploaded; retry")
            }
            row[slot] = SlotValue(name: file.name, size: file.size, sha256: file.sha256,
                                  mtimeNS: file.mtimeNS, state: .complete,
                                  received: file.size)
            return ([row], [])
        }
        return UploadFileStatus(slot: slot, name: file.name, size: file.size,
                                state: .complete, received: file.size)
    }

    /// Hashes the session-folder file of this name when it already holds the
    /// declared bytes (a regular file of the declared size whose SHA-256 is the
    /// declared one), and returns the identity the commit must find at the name;
    /// nil when it holds anything else.
    ///
    /// The declared mtime is stamped through the descriptor, so the adopted file
    /// is `(size, mtime)`-identical to the client's spool copy — the row records
    /// that mtime, and a stamp the file did not have would make the next scan
    /// drop the hash just recorded. The identity is re-read from the descriptor
    /// after the stamp, so a file replaced or unlinked meanwhile cannot be
    /// blessed with these bytes' hash.
    private func adoptExisting(in inbox: FinalizeDirectory) throws -> OnDiskHash? {
        var before = stat()
        guard fstatat(inbox.fd, file.name, &before, AT_SYMLINK_NOFOLLOW) == 0,
              isRegularFile(before), Int64(before.st_size) == file.size else { return nil }
        let destination = openat(inbox.fd, file.name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard destination >= 0 else { return nil }
        defer { close(destination) }
        // Same rule as `hashOnDisk`: the identity (inode, size, mtime) must not
        // move while the bytes are read, or the hash may describe other bytes.
        var opened = stat()
        guard fstat(destination, &opened) == 0, isRegularFile(opened),
              FinalizeIdentity(before) == FinalizeIdentity(opened) else { return nil }
        guard let sha256 = try? SyncHash.hex(fd: destination), sha256 == file.sha256 else { return nil }
        var hashed = stat()
        guard fstat(destination, &hashed) == 0,
              FinalizeIdentity(opened) == FinalizeIdentity(hashed) else {
            throw UploadError.conflict("\(file.name) changed while it was checked; retry")
        }
        try applyDeclaredMTime(fd: destination)
        try PosixIO.fsyncFD(destination, action: "adopted \(file.name)")
        var stamped = stat()
        guard fstat(destination, &stamped) == 0, isRegularFile(stamped),
              FinalizeIdentity(before).sameObject(FinalizeIdentity(stamped)) else {
            throw UploadError.conflict("\(file.name) changed in the session folder; retry")
        }
        return OnDiskHash(identity: FinalizeIdentity(stamped), sha256: sha256)
    }

    /// Applies the manifest's mtime to a file, so the landed (or adopted) file
    /// is `(size, mtime)`-identical to the client's spool copy and a later
    /// reconcile sees nothing changed.
    private func applyDeclaredMTime(fd: Int32) throws {
        let seconds = file.mtimeNS / 1_000_000_000
        let nanos = file.mtimeNS % 1_000_000_000
        let stamp = timespec(tv_sec: time_t(seconds), tv_nsec: Int(nanos))
        var times = [stamp, stamp]
        guard futimens(fd, &times) == 0 else {
            throw UploadError.storage("cannot set the modification time of \(file.name)")
        }
    }

    private func ensureInboxFolder(session: SessionRecord) throws -> FinalizeDirectory {
        try LibraryUploads.pinnedInboxFolder(in: store, folderName: session.folderName)
    }

    private func closeStaging() {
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
}

private func isRegularFile(_ st: stat) -> Bool {
    #if canImport(Darwin)
    return st.st_mode & UInt16(S_IFMT) == UInt16(S_IFREG)
    #else
    return st.st_mode & UInt32(S_IFMT) == UInt32(S_IFREG)
    #endif
}
