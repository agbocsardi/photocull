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
//     died between its move and its commit) is adopted, not rewritten.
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

    // MARK: Declare / resume

    /// Creates (or resumes) an upload session and declares its files.
    ///
    /// The session row, the `inbox/<id>` folder and the declared `photos` rows
    /// are created only as far as they are missing, so a client retrying after
    /// a lost response gets the same session back with the same `rev`. Any
    /// declaration that would change a file already declared — or describe a
    /// complete one differently — throws `UploadError.conflict` and writes
    /// nothing.
    @discardableResult
    public static func declare(_ manifest: UploadManifest, in store: LibraryStore,
                               now: Int64 = LibraryStore.nowMilliseconds()) throws -> UploadSessionStatus {
        let manifest = try validated(manifest)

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
        let folder = inboxFolder(in: store, folderName: session.folderName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        try store.updatePhotos(sessionID: session.id) { rows in
            var upserts: [PhotoRecord] = []
            for photo in manifest.photos {
                var row = rows[photo.stem] ?? PhotoRecord(sessionID: session.id, stem: photo.stem)
                try declare(.jpg, photo.jpg, in: &row)
                try declare(.raw, photo.raw, in: &row)
                upserts.append(row)
            }
            return (upserts, [])
        }
        return try status(sessionID: session.id, in: store)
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
        guard declared.state != .complete else {
            throw UploadError.conflict("\(name) is already complete and is write-once")
        }

        let stagingURL = stagingDirectory(in: store)
        try FileManager.default.createDirectory(at: stagingURL, withIntermediateDirectories: true)
        let staging = try FinalizeDirectory(stagingURL)
        let partName = Self.partName(sessionID: sessionID, name: name)
        let fd = openat(staging.fd, partName,
                        O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else {
            throw UploadError.storage("cannot open the staging file for \(name)")
        }
        do {
            // One writer per staged file: a second request in flight would
            // interleave bytes at the same offset and destroy the hash.
            guard directoryFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let code = errno
                guard code == EWOULDBLOCK || code == EAGAIN else {
                    throw UploadError.storage("cannot lock the staging file for \(name)")
                }
                throw UploadError.conflict("\(name) is already being written")
            }
            var openStat = stat(), pathStat = stat()
            guard fstat(fd, &openStat) == 0, isRegularFile(openStat) else {
                throw UploadError.storage("the staging file for \(name) is not a regular file")
            }
            // The name must still be the file we opened: a swapped staging file
            // would otherwise be appended to, hashed and renamed.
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
            return UploadWriter(store: store, sessionID: sessionID, stem: declared.stem,
                                slot: declared.slot, file: declared.file, partName: partName,
                                staging: staging, fd: fd, received: held)
        } catch {
            close(fd)
            throw error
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
    private static func declare(_ slot: UploadSlot, _ file: UploadFile?,
                                in row: inout PhotoRecord) throws {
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
            // Already on disk from an earlier upload or a reconcile. The
            // declaration only supplies the hash the scan cannot know, unless
            // the row already holds a different one for these bytes.
            guard stored.sha256 == nil || stored.sha256 == file.sha256 else {
                throw UploadError.conflict(
                    "\(file.name) is on record with another SHA-256")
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

    // MARK: Manifest validation

    /// Normalizes the manifest (uppercased stems) and rejects anything the flow
    /// could not carry out: an id that is not a folder name, a date that is not
    /// a date bucket, a file name that does not belong to its stem, a duplicate
    /// stem or name, a size or mtime that cannot be staged or applied.
    private static func validated(_ manifest: UploadManifest) throws -> UploadManifest {
        guard isPlainComponent(manifest.id) else {
            throw UploadError.invalidDeclaration("session id \(manifest.id) is not a folder name")
        }
        guard manifest.date == "undated" || LibraryStore.date(forInboxFolder: manifest.date) == manifest.date else {
            throw UploadError.invalidDeclaration("date \(manifest.date) is not YYYY-MM-DD or undated")
        }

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
            for file in [photo.jpg, photo.raw].compactMap({ $0 }) {
                try validate(file, stem: stem)
                guard names.insert(file.name).inserted else {
                    throw UploadError.invalidDeclaration("file \(file.name) is declared twice")
                }
            }
            photos.append(UploadPhoto(stem: stem, jpg: photo.jpg, raw: photo.raw))
        }
        return UploadManifest(id: manifest.id, date: manifest.date, photos: photos)
    }

    private static func validate(_ file: UploadFile, stem: String) throws {
        guard isPlainComponent(file.name) else {
            throw UploadError.invalidDeclaration("file name \(file.name) is not a plain file name")
        }
        let nameStem = (file.name as NSString).deletingPathExtension.uppercased()
        guard nameStem == stem else {
            throw UploadError.invalidDeclaration(
                "file \(file.name) belongs to stem \(nameStem), not \(stem)")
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

    /// A single path component that a plain name can hold: no separators, no
    /// NUL or control bytes, no leading dot (dot entries are never photo files),
    /// at most 255 UTF-8 bytes.
    static func isPlainComponent(_ value: String) -> Bool {
        let bytes = value.utf8
        return !bytes.isEmpty
            && bytes.first != UInt8(ascii: ".")
            && !bytes.contains(UInt8(ascii: "/"))
            && !bytes.contains(UInt8(ascii: "\\"))
            && !bytes.contains(0)
            && bytes.count <= 255
            && !bytes.contains(where: { $0 < 0x20 || $0 == 0x7f })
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
    private var fd: Int32
    private var received: Int64

    init(store: LibraryStore, sessionID: String, stem: String, slot: UploadSlot,
         file: UploadFile, partName: String, staging: FinalizeDirectory,
         fd: Int32, received: Int64) {
        self.store = store
        self.sessionID = sessionID
        self.stem = stem
        self.slot = slot
        self.file = file
        self.partName = partName
        self.staging = staging
        self.fd = fd
        self.received = received
    }

    deinit { closeStaging() }

    /// Bytes the stored staging file holds, i.e. where a resumed request starts.
    public var stagedBytes: Int64 { received }

    /// The declared file this writer appends to.
    public var declaredFile: UploadFile { file }

    /// Stops this request, keeping the staged bytes for a later resume.
    public func cancel() { closeStaging() }

    /// Appends one body chunk. More bytes than the manifest declares are
    /// refused and nothing is written.
    public func write(_ bytes: UnsafeRawBufferPointer) throws {
        guard fd >= 0 else { throw UploadError.storage("the upload of \(file.name) is closed") }
        guard received + Int64(bytes.count) <= file.size else {
            throw UploadError.exceedsDeclaredSize(name: file.name, declared: file.size,
                                                 attempted: received + Int64(bytes.count))
        }
        try PosixIO.writeAll(fd: fd, bytes: bytes, action: "staging \(partName)")
        received += Int64(bytes.count)
    }

    public func write(_ data: Data) throws {
        try data.withUnsafeBytes { try write(UnsafeRawBufferPointer($0)) }
    }

    /// Ends this request.
    ///
    /// A short file stays staged and is reported `partial` + `received`. A
    /// complete one is flushed, hashed, stamped with the declared mtime, moved
    /// into the session folder without overwriting anything, and only then
    /// recorded `complete` in one transaction (which bumps `rev`). A hash
    /// mismatch discards the staged bytes. A file of that name that already
    /// holds the declared bytes (an earlier request died between its move and
    /// this commit) is adopted instead of rewritten.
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
        try applyDeclaredMTime()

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
            guard try existingMatches(inbox) else {
                throw UploadError.conflict(
                    "\(file.name) already exists in the session folder with other bytes and is never overwritten")
            }
            try? staging.unlink(partName)
            return try commitComplete(inbox: inbox, movedHere: false, staged: openStat)
        }
        try PosixIO.fsyncFD(inbox.fd, action: "directory \(session.folderName)")
        return try commitComplete(inbox: inbox, movedHere: true, staged: openStat)
    }

    // MARK: Steps

    /// Records the landed file `complete` in one transaction (which bumps
    /// `rev`). When this request moved the bytes itself (`movedHere`), a refusal from
    /// the store takes them back out, so a failed request never leaves a file
    /// the database does not know about.
    private func commitComplete(inbox: FinalizeDirectory, movedHere: Bool,
                               staged: stat) throws -> UploadFileStatus {
        do {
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
                row[slot] = SlotValue(name: file.name, size: file.size, sha256: file.sha256,
                                      mtimeNS: file.mtimeNS, state: .complete,
                                      received: file.size)
                return ([row], [])
            }
        } catch {
            // The store refused the file it now holds (the session started
            // finalizing, say). Take our bytes back out while the name still
            // holds the very file we moved.
            if movedHere {
                var landed = stat()
                if fstatat(inbox.fd, file.name, &landed, AT_SYMLINK_NOFOLLOW) == 0,
                   FinalizeIdentity(landed).sameObject(FinalizeIdentity(staged)) {
                    try? inbox.unlink(file.name)
                }
            }
            throw error
        }
        return UploadFileStatus(slot: slot, name: file.name, size: file.size,
                                state: .complete, received: file.size)
    }

    /// True when the session folder already holds this exact file: a regular
    /// file of the declared size whose SHA-256 is the declared one.
    private func existingMatches(_ inbox: FinalizeDirectory) throws -> Bool {
        var before = stat()
        guard fstatat(inbox.fd, file.name, &before, AT_SYMLINK_NOFOLLOW) == 0,
              isRegularFile(before), Int64(before.st_size) == file.size else { return false }
        let destination = openat(inbox.fd, file.name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard destination >= 0 else { return false }
        defer { close(destination) }
        var opened = stat()
        guard fstat(destination, &opened) == 0, isRegularFile(opened),
              FinalizeIdentity(before).sameObject(FinalizeIdentity(opened)) else { return false }
        return try SyncHash.hex(fd: destination) == file.sha256
    }

    /// Applies the manifest's mtime to the staged file, so the landed file is
    /// `(size, mtime)`-identical to the client's spool copy and a later
    /// reconcile sees nothing changed.
    private func applyDeclaredMTime() throws {
        let seconds = file.mtimeNS / 1_000_000_000
        let nanos = file.mtimeNS % 1_000_000_000
        let stamp = timespec(tv_sec: time_t(seconds), tv_nsec: Int(nanos))
        var times = [stamp, stamp]
        guard futimens(fd, &times) == 0 else {
            throw UploadError.storage("cannot set the modification time of \(file.name)")
        }
    }

    private func ensureInboxFolder(session: SessionRecord) throws -> FinalizeDirectory {
        let url = LibraryUploads.inboxFolder(in: store, folderName: session.folderName)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return try FinalizeDirectory(url)
    }

    private func closeStaging() {
        guard fd >= 0 else { return }
        _ = directoryFlock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }
}

private func isRegularFile(_ st: stat) -> Bool {
    #if canImport(Darwin)
    return st.st_mode & UInt16(S_IFMT) == UInt16(S_IFREG)
    #else
    return st.st_mode & UInt32(S_IFMT) == UInt32(S_IFREG)
    #endif
}
