import Foundation
import PhotoCullCore

// Covers the v2 upload core (UploadSessions.swift, docs/ARCHITECTURE.md §3.2
// upload routes + §2 invariants): declaring a session and its manifest,
// resumable writes into `.photocull/staging/`, SHA-256/mtime on the final byte,
// the exclusive move into the session folder, the `complete` + `rev` commit,
// write-once, and the state-machine refusals — plus the interaction with
// `InboxReconcile`, whose "declared but incomplete" rule these rows rely on.
//
// Every root is a throwaway directory under the harness temp root. Nothing here
// names a real library path, and nothing outside /tmp is written.

// MARK: - Fixtures

private func uploadRoot(_ tag: String) throws -> URL {
    let root = try makeTempDir("uploads-\(tag)")
    try FileManager.default.createDirectory(
        at: root.appendingPathComponent("inbox"), withIntermediateDirectories: true)
    return root
}

private func sessionFolder(_ root: URL, _ id: String) -> URL {
    root.appendingPathComponent("inbox").appendingPathComponent(id)
}

private func sha(_ data: Data) -> String { SyncHash.hex(data) }

/// Deterministic pseudo-photo bytes; `seed` makes two contents differ.
private func bytes(_ count: Int, seed: UInt8 = 0x42) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
}

private func file(_ name: String, _ data: Data, mtimeNS: Int64) -> UploadFile {
    UploadFile(name: name, size: Int64(data.count), sha256: sha(data), mtimeNS: mtimeNS)
}

private func manifest(_ id: String, _ date: String, _ photos: [UploadPhoto]) -> UploadManifest {
    UploadManifest(id: id, date: date, photos: photos)
}

private func manifest(_ id: String, _ photos: [UploadPhoto]) -> UploadManifest {
    manifest(id, "2026-05-04", photos)
}

private func row(_ store: LibraryStore, _ sessionID: String, _ stem: String) throws -> PhotoRecord? {
    try store.photos(sessionID: sessionID).first { $0.stem == stem }
}

/// The extension sets every declaration here validates its slot names against
/// (the JPG/RAW classification `FilePairs.scan` and `InboxReconcile` use).
private let uploadJPG: Set<String> = ["JPG", "JPEG"]
private let uploadRAW: Set<String> = ["RAF", "RW2"]

/// `LibraryUploads.declare` with those sets, so the cases below stay about the
/// upload flow instead of repeating them on every call.
@discardableResult
private func declareUpload(_ manifest: UploadManifest, in store: LibraryStore,
                           jpgExtensions: Set<String> = uploadJPG,
                           rawExtensions: Set<String> = uploadRAW,
                           now: Int64 = LibraryStore.nowMilliseconds()) throws -> UploadSessionStatus {
    try LibraryUploads.declare(manifest, in: store, jpgExtensions: jpgExtensions,
                               rawExtensions: rawExtensions, now: now)
}

/// The staging directory of the library's uploads.
private func stagingDirectory(_ store: LibraryStore) -> URL {
    LibraryUploads.stagingDirectory(in: store)
}

/// Names of the staged payload files. Per-file lock files are never unlinked
/// (concurrent retries must contend on the same inode), so they are excluded.
private func stagingEntries(_ store: LibraryStore) -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: stagingDirectory(store).path)) ?? []
    return names.filter { !$0.hasSuffix(".lock") }
}

/// Every entry in staging, lock files included.
private func stagingAllEntries(_ store: LibraryStore) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: stagingDirectory(store).path)) ?? []
}

private func expectUploadError<T>(_ label: String, _ body: () throws -> T,
                                  matches: (UploadError) -> Bool) {
    do {
        _ = try body()
        check(false, "\(label) (no error was thrown)")
    } catch let error as UploadError {
        check(matches(error), "\(label) (got \(error))")
    } catch {
        check(false, "\(label) (got a non-upload error: \(error))")
    }
}

private func expectStoreError<T>(_ label: String, _ body: () throws -> T,
                                 matches: (LibraryStoreError) -> Bool) {
    do {
        _ = try body()
        check(false, "\(label) (no error was thrown)")
    } catch let error as LibraryStoreError {
        check(matches(error), "\(label) (got \(error))")
    } catch {
        check(false, "\(label) (got a non-store error: \(error))")
    }
}

private func isConflict(_ error: UploadError) -> Bool {
    if case .conflict = error { return true }
    return false
}

/// The process's open file descriptors, for the leak checks below. -1 when the
/// platform exposes neither `/dev/fd` nor `/proc/self/fd`.
private func openDescriptors() -> Int {
    for path in ["/dev/fd", "/proc/self/fd"] {
        if let names = try? FileManager.default.contentsOfDirectory(atPath: path) {
            return names.count
        }
    }
    return -1
}

// MARK: - Suite

func suiteUploadSessions() throws {
    let jpegBytes = bytes(4_000, seed: 7)
    let rawBytes = bytes(9_000, seed: 11)
    let jpegMTime: Int64 = 1_776_000_000_123_456_789
    let rawMTime: Int64 = 1_776_000_000_987_654_321
    let stem = "DSCF9001"
    let jpgExtensions: Set<String> = ["JPG"]
    let rawExtensions: Set<String> = ["RAF"]

    func pair(stem: String = stem, jpeg: Data = jpegBytes, raw: Data = rawBytes,
              jpegMTime: Int64 = jpegMTime, rawMTime: Int64 = rawMTime) -> UploadPhoto {
        UploadPhoto(stem: stem,
                    jpg: file("\(stem).JPG", jpeg, mtimeNS: jpegMTime),
                    raw: file("\(stem).RAF", raw, mtimeNS: rawMTime))
    }

    // MARK: declare creates the session, its folder and the declared rows

    do {
        let root = try uploadRoot("declare")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let declared = try declareUpload(
            manifest("s-1", "2026-05-04", [pair()]), in: store, now: 7_000)
        let id = declared.session.id
        checkEqual(id, "s-1", "the client-generated id is the session id")
        checkEqual(declared.session.date, "2026-05-04", "the manifest date becomes the session date")
        checkEqual(declared.session.folderName, "s-1", "the session folder is named after the id")
        checkEqual(declared.session.status, .open, "a declared session is open")
        checkEqual(declared.session.rev, 2, "the declared rows bump the creation rev once")
        checkEqual(declared.session.createdAt, 7_000, "the session records the given creation time")
        check(FileManager.default.fileExists(atPath: sessionFolder(root, "s-1").path),
              "the session's inbox folder is created")

        let jpg = declared.photos.first?.jpg
        checkEqual(jpg?.name, "DSCF9001.JPG", "the declared JPG name is stored")
        checkEqual(jpg?.size, Int64(jpegBytes.count), "the declared JPG size is stored")
        checkEqual(jpg?.state, .missing, "a declared JPG starts missing")
        checkEqual(jpg?.received, 0, "a declared JPG has received nothing")
        let stored = try row(store, id, stem)
        checkEqual(stored?.jpgSHA256, sha(jpegBytes), "the declared SHA-256 is stored")
        checkEqual(stored?.jpgMTimeNS, jpegMTime, "the declared mtime is stored")
        checkEqual(stored?.rawState, .missing, "the declared RAW starts missing")
        checkEqual(try store.sessions().count, 1, "one session exists")
        checkEqual(try store.decisions(sessionID: id).count, 0, "no decision rows are written")
    }

    // MARK: re-declaring is a no-op, and the session is resumable

    do {
        let root = try uploadRoot("idempotent")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let first = try declareUpload(manifest("s-2", "2026-05-04", [pair()]),
                                      in: store, now: 1_000)
        let second = try declareUpload(manifest("s-2", "2026-05-04", [pair()]),
                                       in: store, now: 2_000)
        checkEqual(second.session.rev, first.session.rev, "a re-declare does not bump rev")
        checkEqual(second.session.createdAt, 1_000, "a re-declare keeps the original creation time")
        checkEqual(second.photos, first.photos, "a re-declare keeps the same upload state")
        checkEqual(try store.sessions().count, 1, "a re-declare does not create a second session")

        // A declaration may add a file it had not mentioned before.
        let extended = try declareUpload(
            manifest("s-2", "2026-05-04", [
                UploadPhoto(stem: "DSCF9002", jpg: file("DSCF9002.JPG", jpegBytes,
                                                        mtimeNS: jpegMTime)),
            ]),
            in: store)
        checkEqual(extended.photos.count, 2, "a later declaration adds its stems")
        checkEqual(extended.session.rev, first.session.rev + 1, "the added stem bumps rev once")
        checkEqual(try row(store, "s-2", "DSCF9001")?.jpgState, .missing,
                   "the earlier declaration is untouched")
    }

    // MARK: a declaration cannot be rewritten

    do {
        let root = try uploadRoot("conflicts")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        try declareUpload(manifest("s-3", "2026-05-04", [pair()]), in: store)

        expectUploadError("another SHA-256 for a declared file is a conflict") {
            try declareUpload(manifest("s-3", "2026-05-04", [pair(jpeg: bytes(4_000, seed: 8))]),
                              in: store)
        } matches: { isConflict($0) }

        expectUploadError("another size for a declared file is a conflict") {
            try declareUpload(manifest("s-3", "2026-05-04", [pair(jpeg: bytes(4_001, seed: 7))]),
                              in: store)
        } matches: { isConflict($0) }

        expectUploadError("another mtime for a declared file is a conflict") {
            try declareUpload(manifest("s-3", "2026-05-04", [
                UploadPhoto(stem: stem,
                            jpg: file("DSCF9001.JPG", jpegBytes, mtimeNS: jpegMTime + 1),
                            raw: file("DSCF9001.RAF", rawBytes, mtimeNS: rawMTime)),
            ]), in: store)
        } matches: { isConflict($0) }

        expectUploadError("dropping a declared file is a conflict") {
            try declareUpload(manifest("s-3", "2026-05-04", [
                UploadPhoto(stem: stem, jpg: file("DSCF9001.JPG", jpegBytes, mtimeNS: jpegMTime)),
            ]), in: store)
        } matches: { isConflict($0) }

        expectUploadError("another date for an existing session is a conflict") {
            try declareUpload(manifest("s-3", "2026-05-05", [pair()]), in: store)
        } matches: { isConflict($0) }

        checkEqual(try store.photos(sessionID: "s-3").count, 1,
                   "a refused declaration writes nothing")
        checkEqual(try store.session(id: "s-3")?.rev, 2, "a refused declaration bumps no rev")
    }

    // MARK: manifest validation

    do {
        let root = try uploadRoot("validation")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        func refuses(_ label: String, _ manifest: UploadManifest) {
            expectUploadError(label) { try declareUpload(manifest, in: store) } matches: {
                if case .invalidDeclaration = $0 { return true }
                return false
            }
        }
        refuses("a session id with a path separator is refused",
                manifest("a/b", [pair()]))
        refuses("a session id with a leading dot is refused",
                manifest(".hidden", [pair()]))
        refuses("an empty session id is refused",
                manifest("", [pair()]))
        refuses("a date that is not YYYY-MM-DD or undated is refused",
                manifest("s-v1", "2026-5-4", [pair()]))
        refuses("a file name that is not a plain component is refused",
                manifest("s-v2", [UploadPhoto(stem: "X", jpg: UploadFile(
                    name: "../X.JPG", size: 1, sha256: sha(Data([1])), mtimeNS: 0))]))
        refuses("a file name of another stem is refused",
                manifest("s-v3", [UploadPhoto(stem: "DSCF1", jpg: UploadFile(
                    name: "DSCF2.JPG", size: 1, sha256: sha(Data([1])), mtimeNS: 0))]))
        refuses("a SHA-256 that is not 64 lowercase hex digits is refused",
                manifest("s-v4", [UploadPhoto(stem: "X", jpg: UploadFile(
                    name: "X.JPG", size: 1, sha256: "ABC", mtimeNS: 0))]))
        refuses("a negative size is refused",
                manifest("s-v5", [UploadPhoto(stem: "X", jpg: UploadFile(
                    name: "X.JPG", size: -1, sha256: sha(Data()), mtimeNS: 0))]))
        refuses("a photo that declares no file is refused",
                manifest("s-v6", [UploadPhoto(stem: "X")]))
        refuses("the same stem twice is refused",
                manifest("s-v7", [pair(stem: "DSCF1"), pair(stem: "dscf1")]))
        refuses("a RAW name declared as the JPG of its stem is refused",
                manifest("s-v8", [UploadPhoto(stem: "X", jpg: UploadFile(
                    name: "X.RAF", size: 1, sha256: sha(Data([1])), mtimeNS: 0))]))
        refuses("a name outside the RAW extensions declared as the RAW is refused",
                manifest("s-v10", [UploadPhoto(stem: "X", raw: UploadFile(
                    name: "X.TXT", size: 1, sha256: sha(Data([1])), mtimeNS: 0))]))
        refuses("a JPG name declared as the RAW of its stem is refused",
                manifest("s-v11", [UploadPhoto(stem: "X", raw: UploadFile(
                    name: "X.JPG", size: 1, sha256: sha(Data([1])), mtimeNS: 0))]))
        refuses("a name outside the JPG extensions declared as the JPG is refused",
                manifest("s-v12", [UploadPhoto(stem: "X", jpg: UploadFile(
                    name: "X.RW2", size: 1, sha256: sha(Data([1])), mtimeNS: 0))]))
        checkEqual(try store.sessions().count, 0, "no refused manifest creates a session")

        // `undated` is a valid bucket, and a one-file photo is enough.
        let undated = try declareUpload(
            manifest("s-v9", "undated", [
                UploadPhoto(stem: "DSCF1", jpg: file("DSCF1.JPEG", jpegBytes, mtimeNS: 0)),
            ]), in: store)
        checkEqual(undated.session.date, "undated", "undated is accepted as a date bucket")
        checkEqual(undated.photos.first?.raw, nil, "a JPG-only photo declares no RAW")
        checkEqual(undated.photos.first?.jpg?.name, "DSCF1.JPEG",
                   "any extension of the configured JPG set is accepted")
        checkEqual(undated.photos.first?.jpg?.state, .missing, "a declared JPG starts missing")
    }

    // MARK: status reports missing / partial(+received) / complete

    do {
        let root = try uploadRoot("status")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let declared = try declareUpload(manifest("s-4", [pair()]), in: store)
        checkEqual(declared.photos.first?.jpg?.state, .missing, "nothing staged is missing")

        let writer = try LibraryUploads.beginWrite(sessionID: "s-4", name: "DSCF9001.JPG",
                                                   offset: 0, in: store)
        try writer.write(jpegBytes.prefix(1_000))
        checkEqual(try writer.finish().state, .partial, "a short body stays partial")

        let partial = try LibraryUploads.status(sessionID: "s-4", in: store)
        checkEqual(partial.photos.first?.jpg?.state, .partial, "status reports partial")
        checkEqual(partial.photos.first?.jpg?.received, 1_000, "status reports the staged bytes")
        checkEqual(partial.photos.first?.raw?.state, .missing, "the untouched slot stays missing")

        expectStoreError("status of an unknown session is not found") {
            try LibraryUploads.status(sessionID: "nope", in: store)
        } matches: {
            if case .sessionNotFound = $0 { return true }
            return false
        }
    }

    // MARK: the final byte verifies, stamps, moves and commits

    do {
        let root = try uploadRoot("complete")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let declared = try declareUpload(manifest("s-5", [pair()]), in: store)
        let before = declared.session.rev

        let writer = try LibraryUploads.beginWrite(sessionID: "s-5", name: "DSCF9001.JPG",
                                                   offset: 0, in: store)
        try writer.write(jpegBytes)
        let done = try writer.finish()
        checkEqual(done.state, .complete, "the final byte completes the file")
        checkEqual(done.received, Int64(jpegBytes.count), "a complete file received its size")

        let landed = sessionFolder(root, "s-5").appendingPathComponent("DSCF9001.JPG")
        checkEqual(try Data(contentsOf: landed), jpegBytes, "the bytes land in the session folder")
        checkEqual(try SyncHash.stamp(fileAt: landed.path).mtimeNs, jpegMTime,
                   "the declared mtime is applied")
        checkEqual(stagingEntries(store), [], "the staging file is consumed by the move")

        let stored = try row(store, "s-5", stem)
        checkEqual(stored?.jpgState, .complete, "the slot is recorded complete")
        checkEqual(stored?.jpgReceived, Int64(jpegBytes.count), "the slot records what it received")
        checkEqual(stored?.jpgSHA256, sha(jpegBytes), "the declaration keeps its hash")
        checkEqual(stored?.rawState, .missing, "the paired RAW is still missing")
        checkEqual(try store.session(id: "s-5")?.rev, before + 1,
                   "completing a file bumps rev exactly once")

        let status = try LibraryUploads.status(sessionID: "s-5", in: store)
        checkEqual(status.photos.first?.jpg?.state, .complete, "status reports complete")

        // Write-once: no further bytes, and a re-declare changes nothing.
        expectUploadError("a complete file cannot be written again") {
            try LibraryUploads.beginWrite(sessionID: "s-5", name: "DSCF9001.JPG", offset: 0, in: store)
        } matches: { isConflict($0) }
        let redeclared = try declareUpload(manifest("s-5", [pair()]), in: store)
        checkEqual(redeclared.session.rev, before + 1, "re-declaring a complete file bumps no rev")
        checkEqual(try Data(contentsOf: landed), jpegBytes, "the landed file is untouched")
        expectUploadError("a complete file cannot be re-declared with another hash") {
            try declareUpload(manifest("s-5", [
                UploadPhoto(stem: stem,
                            jpg: UploadFile(name: "DSCF9001.JPG", size: Int64(jpegBytes.count),
                                            sha256: sha(bytes(10, seed: 4)), mtimeNS: jpegMTime),
                            raw: file("DSCF9001.RAF", rawBytes, mtimeNS: rawMTime)),
            ]), in: store)
        } matches: { isConflict($0) }

        // The RAW takes the same path and leaves the JPG alone.
        let rawWriter = try LibraryUploads.beginWrite(sessionID: "s-5", name: "DSCF9001.RAF",
                                                     offset: 0, in: store)
        try rawWriter.write(rawBytes)
        checkEqual(try rawWriter.finish().state, .complete, "the RAW completes as well")
        checkEqual(try SyncHash.stamp(fileAt: sessionFolder(root, "s-5")
            .appendingPathComponent("DSCF9001.RAF").path).mtimeNs, rawMTime,
                   "each file gets its own mtime")
        checkEqual(try row(store, "s-5", stem)?.jpgState, .complete, "the JPG slot survives")
    }

    // MARK: resume at the staged offset, never past the declared size

    do {
        let root = try uploadRoot("resume")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        try declareUpload(manifest("s-6", [
            UploadPhoto(stem: "A", jpg: file("A.JPG", jpegBytes, mtimeNS: 0)),
        ]), in: store)
        let size = Int64(jpegBytes.count)

        let first = try LibraryUploads.beginWrite(sessionID: "s-6", name: "A.JPG",
                                                 offset: 0, in: store)
        try first.write(jpegBytes.prefix(1_500))
        expectUploadError("writing past the declared size is refused") {
            try first.write(bytes(Int(size)))
        } matches: {
            if case .exceedsDeclaredSize(_, let declared, _) = $0 { return declared == size }
            return false
        }
        checkEqual(try first.finish().received, 1_500, "a refused chunk wrote nothing")

        expectUploadError("an offset that disagrees with the staged bytes is refused") {
            try LibraryUploads.beginWrite(sessionID: "s-6", name: "A.JPG", offset: 900, in: store)
        } matches: {
            if case .offsetMismatch(_, let expected, let held) = $0 {
                return expected == 900 && held == 1_500
            }
            return false
        }
        expectUploadError("an offset past the declared size is refused") {
            try LibraryUploads.beginWrite(sessionID: "s-6", name: "A.JPG", offset: size + 1, in: store)
        } matches: {
            if case .exceedsDeclaredSize = $0 { return true }
            return false
        }
        expectUploadError("an undeclared file name is unknown") {
            try LibraryUploads.beginWrite(sessionID: "s-6", name: "B.JPG", offset: 0, in: store)
        } matches: {
            if case .unknownFile(let name) = $0 { return name == "B.JPG" }
            return false
        }

        let resumed = try LibraryUploads.beginWrite(sessionID: "s-6", name: "A.JPG",
                                                   offset: 1_500, in: store)
        checkEqual(resumed.stagedBytes, 1_500, "a resumed writer starts at the staged bytes")
        try resumed.write(jpegBytes.dropFirst(1_500))
        checkEqual(try resumed.finish().state, .complete, "the resumed upload completes")

        let landed = try Data(contentsOf: sessionFolder(root, "s-6").appendingPathComponent("A.JPG"))
        checkEqual(landed, jpegBytes, "the two halves are the declared file")
    }

    // MARK: a hash mismatch discards the staged bytes

    do {
        let root = try uploadRoot("hash")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let lie = UploadPhoto(stem: "H", jpg: UploadFile(
            name: "H.JPG", size: Int64(jpegBytes.count), sha256: sha(bytes(10, seed: 2)),
            mtimeNS: 0))
        try declareUpload(manifest("s-7", [lie]), in: store)

        let writer = try LibraryUploads.beginWrite(sessionID: "s-7", name: "H.JPG",
                                                   offset: 0, in: store)
        try writer.write(jpegBytes)
        expectUploadError("a wrong SHA-256 refuses the file") {
            try writer.finish()
        } matches: {
            if case .hashMismatch(let name, let expected, let actual) = $0 {
                return name == "H.JPG" && expected != actual
            }
            return false
        }
        checkEqual(stagingEntries(store), [], "the mismatching staged bytes are discarded")
        check(!FileManager.default.fileExists(
            atPath: sessionFolder(root, "s-7").appendingPathComponent("H.JPG").path),
              "nothing lands in the session folder")
        checkEqual(try row(store, "s-7", "H")?.jpgState, .missing, "the slot stays missing")

        // With the real hash the retry starts from scratch and completes.
        let correct = UploadPhoto(stem: "H2", jpg: file("H2.JPG", jpegBytes, mtimeNS: 0))
        try declareUpload(manifest("s-7", [correct]), in: store)
        let retry = try LibraryUploads.beginWrite(sessionID: "s-7", name: "H2.JPG",
                                                  offset: 0, in: store)
        try retry.write(jpegBytes)
        checkEqual(try retry.finish().state, .complete, "a fresh declaration uploads cleanly")
    }

    // MARK: an existing file in the session folder is never overwritten

    do {
        let root = try uploadRoot("no-overwrite")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        try declareUpload(manifest("s-8", [
            UploadPhoto(stem: "W", jpg: file("W.JPG", jpegBytes, mtimeNS: 0)),
        ]), in: store)
        let existing = sessionFolder(root, "s-8").appendingPathComponent("W.JPG")
        let stranger = bytes(123, seed: 5)
        try stranger.write(to: existing)

        let writer = try LibraryUploads.beginWrite(sessionID: "s-8", name: "W.JPG",
                                                   offset: 0, in: store)
        try writer.write(jpegBytes)
        expectUploadError("an existing destination is a conflict") {
            try writer.finish()
        } matches: { isConflict($0) }
        checkEqual(try Data(contentsOf: existing), stranger, "the existing file is untouched")
        checkEqual(try row(store, "s-8", "W")?.jpgState, .missing,
                   "the slot is not completed from a file it did not write")
        checkEqual(stagingEntries(store).count, 1,
                   "the staged bytes are kept for a later attempt")

        // Remove the blocker: the same staged bytes complete at offset == size.
        try FileManager.default.removeItem(at: existing)
        let retry = try LibraryUploads.beginWrite(sessionID: "s-8", name: "W.JPG",
                                                  offset: Int64(jpegBytes.count), in: store)
        checkEqual(try retry.finish().state, .complete, "the kept bytes complete once free")
        checkEqual(try Data(contentsOf: existing), jpegBytes, "the upload lands in its place")
    }

    // MARK: identical bytes already in the folder are adopted, never rewritten

    do {
        let root = try uploadRoot("adopt")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        try declareUpload(manifest("s-15", [
            UploadPhoto(stem: "A", jpg: file("A.JPG", jpegBytes, mtimeNS: jpegMTime)),
        ]), in: store)
        let writer = try LibraryUploads.beginWrite(sessionID: "s-15", name: "A.JPG",
                                                   offset: 0, in: store)
        try writer.write(jpegBytes)
        // What a request that died between its move and its commit leaves: the
        // declared bytes under the final name, with a different (older) mtime.
        let landed = sessionFolder(root, "s-15").appendingPathComponent("A.JPG")
        try jpegBytes.write(to: landed)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)],
                                              ofItemAtPath: landed.path)

        let done = try writer.finish()
        checkEqual(done.state, .complete, "a destination holding the declared bytes completes")
        checkEqual(try row(store, "s-15", "A")?.jpgState, .complete,
                   "the adopted file is recorded complete")
        checkEqual(try Data(contentsOf: landed), jpegBytes, "the adopted file is left alone")
        checkEqual(stagingEntries(store), [], "the duplicate staged copy is discarded")
        checkEqual(try SyncHash.stamp(fileAt: landed.path).mtimeNs, jpegMTime,
                   "the adopted file carries the declared mtime, not its own")

        // The row and the file now agree, so the next scan has nothing to do —
        // above all it must not clear the hash that was just recorded.
        let completedRev = try store.session(id: "s-15")?.rev ?? -1
        let after = try InboxReconcile.reconcile(
            store: store, sessionID: "s-15", folder: sessionFolder(root, "s-15"),
            jpgExtensions: jpgExtensions, rawExtensions: rawExtensions)
        checkEqual(after.changed, [], "the adopted file agrees with its row")
        checkEqual(after.session.rev, completedRev, "adoption needs no reconciliation write")
        checkEqual(try row(store, "s-15", "A")?.jpgSHA256, sha(jpegBytes),
                   "the recorded hash survives the scan")
    }

    // MARK: one writer per declared file, through a lock that is not the part file

    do {
        let root = try uploadRoot("lock")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        try declareUpload(manifest("s-9", [
            UploadPhoto(stem: "L", jpg: file("L.JPG", jpegBytes, mtimeNS: 0)),
        ]), in: store)
        let first = try LibraryUploads.beginWrite(sessionID: "s-9", name: "L.JPG",
                                                  offset: 0, in: store)
        expectUploadError("a second writer of the same file is a conflict") {
            try LibraryUploads.beginWrite(sessionID: "s-9", name: "L.JPG", offset: 0, in: store)
        } matches: { isConflict($0) }

        // A completed move frees the `.part` name while the request is still
        // committing. The lock must not live on that inode: a concurrent retry
        // that locks a fresh `.part` would re-upload, adopt the first request's
        // destination and complete the slot, after which the first commit would
        // unlink the file the database calls complete.
        for name in stagingAllEntries(store) where name.hasSuffix(".part") {
            try FileManager.default.removeItem(
                at: stagingDirectory(store).appendingPathComponent(name))
        }
        checkEqual(stagingEntries(store), [], "the staged bytes are gone, the name is free")
        expectUploadError("a second writer is still refused after the part file is freed") {
            try LibraryUploads.beginWrite(sessionID: "s-9", name: "L.JPG", offset: 0, in: store)
        } matches: { isConflict($0) }

        first.cancel()
        let second = try LibraryUploads.beginWrite(sessionID: "s-9", name: "L.JPG",
                                                   offset: 0, in: store)
        try second.write(jpegBytes)
        checkEqual(try second.finish().state, .complete, "the released file can be written")
        expectUploadError("a completed file refuses a new writer") {
            try LibraryUploads.beginWrite(sessionID: "s-9", name: "L.JPG", offset: 0, in: store)
        } matches: { isConflict($0) }
    }

    // MARK: a file the store records complete is never unlinked

    do {
        // Two connections, like two requests. The second one is what a request
        // that adopted these very bytes and committed would leave behind.
        let root = try uploadRoot("complete-not-unlinked")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }
        let other = try LibraryStore(root: root)
        defer { other.close() }

        try declareUpload(manifest("s-17", [
            UploadPhoto(stem: "Q", jpg: file("Q.JPG", jpegBytes, mtimeNS: 0)),
        ]), in: store)
        let writer = try LibraryUploads.beginWrite(sessionID: "s-17", name: "Q.JPG",
                                                  offset: 0, in: store)
        try writer.write(jpegBytes)

        // The state the racing writer used to leave: the declared bytes at the
        // destination and the slot complete with the same hash.
        let landed = sessionFolder(root, "s-17").appendingPathComponent("Q.JPG")
        try jpegBytes.write(to: landed)
        try other.updatePhotos(sessionID: "s-17") { rows in
            guard var row = rows["Q"] else { return ([], []) }
            row.jpgName = "Q.JPG"
            row.jpgSize = Int64(jpegBytes.count)
            row.jpgSHA256 = sha(jpegBytes)
            row.jpgMTimeNS = 0
            row.jpgState = .complete
            row.jpgReceived = Int64(jpegBytes.count)
            return ([row], [])
        }

        expectUploadError("a late writer cannot rewrite a completed slot") {
            try writer.finish()
        } matches: { isConflict($0) }
        check(FileManager.default.fileExists(atPath: landed.path),
              "a completed original is never unlinked")
        checkEqual(try Data(contentsOf: landed), jpegBytes, "the completed original still holds its bytes")
        checkEqual(try row(other, "s-17", "Q")?.jpgState, .complete,
                   "the store still reports the file complete")
    }

    // MARK: a body that cannot be accounted for is refused, not trapped

    do {
        checkEqual(UploadWriter.appendedSize(received: 10, incoming: 5), 15,
                   "an ordinary append is accounted for")
        checkEqual(UploadWriter.appendedSize(received: 0, incoming: 0), 0,
                   "an empty append leaves the count alone")
        checkEqual(UploadWriter.appendedSize(received: Int64.max - 1, incoming: 1), Int64.max,
                   "the largest representable append is still accepted")
        checkEqual(UploadWriter.appendedSize(received: Int64.max, incoming: 1), nil,
                   "an overflowing append is refused instead of trapping")
        checkEqual(UploadWriter.appendedSize(received: 0, incoming: -1), nil,
                   "a negative chunk is not accounted for")
    }

    // MARK: every operation is refused unless the session is open

    do {
        let root = try uploadRoot("state-machine")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        try declareUpload(manifest("s-10", [pair()]), in: store)
        try store.beginFinalize(sessionID: "s-10")

        expectStoreError("a finalizing session refuses a declaration") {
            try declareUpload(manifest("s-10", [pair()]), in: store)
        } matches: { $0 == .sessionNotWritable(id: "s-10", status: .finalizing) }
        expectStoreError("a finalizing session refuses a write") {
            try LibraryUploads.beginWrite(sessionID: "s-10", name: "DSCF9001.JPG", offset: 0, in: store)
        } matches: { $0 == .sessionNotWritable(id: "s-10", status: .finalizing) }
        checkEqual(try LibraryUploads.status(sessionID: "s-10", in: store).session.status,
                   .finalizing, "status still answers while finalizing")

        try store.finalize(sessionID: "s-10", immich: [], now: 9_000)
        expectStoreError("a finalized session refuses a declaration") {
            try declareUpload(manifest("s-10", [pair()]), in: store)
        } matches: { $0 == .sessionFinalized("s-10") }
        expectStoreError("a finalized session refuses a write") {
            try LibraryUploads.beginWrite(sessionID: "s-10", name: "DSCF9001.JPG", offset: 0, in: store)
        } matches: { $0 == .sessionFinalized("s-10") }
    }

    do {
        let root = try uploadRoot("recovering")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        try declareUpload(manifest("s-11", [pair()]), in: store)
        try store.markRecovering(sessionID: "s-11")
        expectStoreError("a recovering session refuses a declaration") {
            try declareUpload(manifest("s-11", [pair()]), in: store)
        } matches: { $0 == .sessionNotWritable(id: "s-11", status: .recovering) }
        expectStoreError("a recovering session refuses a write") {
            try LibraryUploads.beginWrite(sessionID: "s-11", name: "DSCF9001.JPG", offset: 0, in: store)
        } matches: { $0 == .sessionNotWritable(id: "s-11", status: .recovering) }
    }

    // MARK: InboxReconcile treats declared and partial slots as in-flight

    do {
        let root = try uploadRoot("reconcile-declared")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let declared = try declareUpload(manifest("s-12", [pair()]), in: store)
        let rev = declared.session.rev
        let summary = try InboxReconcile.reconcile(
            store: store, sessionID: "s-12",
            folder: sessionFolder(root, "s-12"),
            jpgExtensions: jpgExtensions, rawExtensions: rawExtensions)
        checkEqual(summary.removed, [], "a scan never deletes a declared upload")
        checkEqual(summary.inserted, [], "a scan inserts nothing for a declared upload")
        checkEqual(summary.changed, [], "a scan changes nothing for a declared upload")
        checkEqual(summary.unchanged, [stem], "the declared stem is reported unchanged")
        checkEqual(summary.session.rev, rev, "the scan bumps no rev")
        checkEqual(try row(store, "s-12", stem)?.jpgState, .missing, "the JPG slot stays missing")
        checkEqual(try row(store, "s-12", stem)?.rawState, .missing, "the RAW slot stays missing")
        checkEqual(try row(store, "s-12", stem)?.jpgSHA256, sha(jpegBytes),
                   "the declared hash survives the scan")
    }

    do {
        let root = try uploadRoot("reconcile-partial")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let declared = try declareUpload(manifest("s-13", [pair()]), in: store)
        let writer = try LibraryUploads.beginWrite(sessionID: "s-13", name: "DSCF9001.JPG",
                                                   offset: 0, in: store)
        try writer.write(jpegBytes.prefix(2_000))
        try writer.finish()

        let summary = try InboxReconcile.reconcile(
            store: store, sessionID: "s-13",
            folder: sessionFolder(root, "s-13"),
            jpgExtensions: jpgExtensions, rawExtensions: rawExtensions)
        checkEqual(summary.changed, [], "a partial upload is left alone by a scan")
        checkEqual(summary.session.rev, declared.session.rev, "a partial upload keeps its rev")
        let stillPartial = try LibraryUploads.status(sessionID: "s-13", in: store)
        checkEqual(stillPartial.photos.first?.jpg?.state, .partial, "the slot stays partial")
        checkEqual(stillPartial.photos.first?.jpg?.received, 2_000,
                   "the staged byte count survives the scan")
        checkEqual(try row(store, "s-13", stem)?.jpgReceived, 0,
                   "the row stores progress only when the file completes")

        // Finish the upload, then scan again: the landed file matches its row.
        let resumed = try LibraryUploads.beginWrite(sessionID: "s-13", name: "DSCF9001.JPG",
                                                    offset: 2_000, in: store)
        try resumed.write(jpegBytes.dropFirst(2_000))
        try resumed.finish()
        let completed = try store.session(id: "s-13")?.rev ?? -1

        let after = try InboxReconcile.reconcile(
            store: store, sessionID: "s-13",
            folder: sessionFolder(root, "s-13"),
            jpgExtensions: jpgExtensions, rawExtensions: rawExtensions)
        checkEqual(after.session.rev, completed, "a completed upload needs no reconciliation write")
        checkEqual(after.changed, [], "the landed file agrees with its row")
        checkEqual(after.removed, [], "the landed file is not removed")
        checkEqual(try row(store, "s-13", stem)?.jpgSHA256, sha(jpegBytes),
                   "the verified hash is not cleared by the scan")
        checkEqual(try row(store, "s-13", stem)?.jpgReceived, Int64(jpegBytes.count),
                   "the received count is kept by the scan")
        checkEqual(try row(store, "s-13", stem)?.rawState, .missing,
                   "the still-missing RAW is not invented by the scan")
    }

    // MARK: a stale same-named file does not complete a declared slot

    do {
        let root = try uploadRoot("reconcile-stale")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let declared = try declareUpload(manifest("s-14", [
            UploadPhoto(stem: "S", jpg: file("S.JPG", jpegBytes, mtimeNS: 0)),
        ]), in: store)
        // An older copy with the same name but other bytes.
        try bytes(50, seed: 9).write(to: sessionFolder(root, "s-14").appendingPathComponent("S.JPG"))

        let summary = try InboxReconcile.reconcile(
            store: store, sessionID: "s-14",
            folder: sessionFolder(root, "s-14"),
            jpgExtensions: jpgExtensions, rawExtensions: rawExtensions)
        checkEqual(summary.changed, [], "a stale older copy does not rewrite the declaration")
        checkEqual(summary.session.rev, declared.session.rev, "a stale copy bumps no rev")
        checkEqual(try row(store, "s-14", "S")?.jpgState, .missing,
                   "the declared slot is not completed by an older copy")
        checkEqual(try row(store, "s-14", "S")?.jpgSize, Int64(jpegBytes.count),
                   "the declared size still describes the upload")
    }

    // MARK: a disk-discovered file can be declared as already uploaded

    do {
        let root = try uploadRoot("declare-discovered")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = sessionFolder(root, "2026-05-04")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try jpegBytes.write(to: folder.appendingPathComponent("DSCF9001.JPG"))
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let opened = try store.openInboxFolder("2026-05-04", now: 1_000)
        _ = try InboxReconcile.reconcile(
            store: store, sessionID: opened.session.id,
            folder: folder, jpgExtensions: jpgExtensions, rawExtensions: rawExtensions)
        let id = opened.session.id
        let onDisk = try row(store, id, stem)
        checkEqual(onDisk?.jpgState, .complete, "the scan discovers the file")
        checkEqual(onDisk?.jpgSHA256, nil, "a scan records no hash: it does not read the bytes")

        let declared = try declareUpload(
            manifest(id, "2026-05-04", [
                UploadPhoto(stem: stem, jpg: file("DSCF9001.JPG", jpegBytes,
                                                  mtimeNS: onDisk?.jpgMTimeNS ?? 0)),
            ]), in: store)
        checkEqual(declared.photos.first?.jpg?.state, .complete,
                   "a file already on disk is declared complete")
        checkEqual(try row(store, id, stem)?.jpgSHA256, sha(jpegBytes),
                   "the declaration supplies the hash a scan cannot know")
        checkEqual(declared.session.rev, 3,
                   "declaring a matching on-disk file bumps rev once for the hash")

        // The same declaration again is now a no-op.
        let again = try declareUpload(
            manifest(id, "2026-05-04", [
                UploadPhoto(stem: stem, jpg: file("DSCF9001.JPG", jpegBytes,
                                                  mtimeNS: onDisk?.jpgMTimeNS ?? 0)),
            ]), in: store)
        checkEqual(again.session.rev, declared.session.rev, "the repeat declaration bumps no rev")

        // Different bytes for a complete file are a conflict (write-once).
        expectUploadError("a complete file cannot be re-declared with other bytes") {
            try declareUpload(
                manifest(id, "2026-05-04", [
                    UploadPhoto(stem: stem, jpg: file("DSCF9001.JPG", bytes(10, seed: 3),
                                                      mtimeNS: onDisk?.jpgMTimeNS ?? 0)),
                ]), in: store)
        } matches: { isConflict($0) }
    }

    // MARK: a declared hash must come from the bytes on disk

    do {
        // A scan finds a file and knows its `(size, mtime)` but never its hash.
        // Accepting the manifest's hash for it without reading the file would
        // let a client evict the only verified copy of those bytes.
        let root = try uploadRoot("declare-discovered-hash")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = sessionFolder(root, "2026-05-04")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try jpegBytes.write(to: folder.appendingPathComponent("DSCF9001.JPG"))
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let opened = try store.openInboxFolder("2026-05-04", now: 1_000)
        _ = try InboxReconcile.reconcile(
            store: store, sessionID: opened.session.id,
            folder: folder, jpgExtensions: jpgExtensions, rawExtensions: rawExtensions)
        let id = opened.session.id
        let onDisk = try row(store, id, stem)
        checkEqual(onDisk?.jpgState, .complete, "the scan discovers the file")
        checkEqual(onDisk?.jpgSHA256, nil, "the scan knows no hash")
        let mtime = onDisk?.jpgMTimeNS

        func declaration(_ sha256: String) -> UploadManifest {
            manifest(id, "2026-05-04", [
                UploadPhoto(stem: stem, jpg: UploadFile(
                    name: "DSCF9001.JPG", size: Int64(jpegBytes.count),
                    sha256: sha256, mtimeNS: mtime ?? 0)),
            ])
        }

        // Same size and mtime, other bytes on disk: the hash is not taken from
        // the manifest.
        let beforeRev = try store.session(id: id)?.rev
        expectUploadError("a hash the on-disk bytes do not have is a conflict") {
            try declareUpload(declaration(sha(bytes(4_000, seed: 8))), in: store)
        } matches: { isConflict($0) }
        checkEqual(try row(store, id, stem)?.jpgSHA256, nil,
                   "a mismatching declaration records no hash")
        checkEqual(try row(store, id, stem)?.jpgState, .complete,
                   "a mismatching declaration leaves the slot as it was")
        checkEqual(try store.session(id: id)?.rev, beforeRev, "a refused declaration bumps no rev")

        // The real hash of those bytes is accepted.
        let declared = try declareUpload(declaration(sha(jpegBytes)), in: store)
        checkEqual(declared.photos.first?.jpg?.state, .complete,
                   "the hash read from disk is accepted")
        checkEqual(try row(store, id, stem)?.jpgSHA256, sha(jpegBytes),
                   "the recorded hash is the one the bytes on disk have")
    }

    // MARK: bytes that change between the hash and the commit are never recorded

    do {
        // The hash is read before the committing transaction (`beforeCommit` is
        // the seam that stands in for a scan or another host writing the name in
        // the meantime). The transaction must not bless the name with the hash
        // of bytes it no longer holds: the client evicts its spool copy on a
        // reported hash.
        let root = try uploadRoot("declare-replaced")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { LibraryUploads.beforeCommit = nil }
        let folder = sessionFolder(root, "2026-05-04")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("\(stem).JPG")
        try jpegBytes.write(to: path)
        let untouched = "DSCF9002"
        try jpegBytes.write(to: folder.appendingPathComponent("\(untouched).JPG"))
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let opened = try store.openInboxFolder("2026-05-04", now: 1_000)
        _ = try InboxReconcile.reconcile(
            store: store, sessionID: opened.session.id, folder: folder,
            jpgExtensions: jpgExtensions, rawExtensions: rawExtensions)
        let id = opened.session.id
        let onDisk = try row(store, id, stem)
        checkEqual(onDisk?.jpgState, .complete, "the scan discovers the file")
        checkEqual(onDisk?.jpgSHA256, nil, "the scan knows no hash")
        var rev = try store.session(id: id)?.rev
        var mtime = onDisk?.jpgMTimeNS ?? 0

        func declaration(_ sha256: String) -> UploadManifest {
            manifest(id, "2026-05-04", [
                UploadPhoto(stem: stem, jpg: UploadFile(
                    name: "\(stem).JPG", size: Int64(jpegBytes.count),
                    sha256: sha256, mtimeNS: mtime)),
            ])
        }

        func refuses(_ label: String, replacing replace: @escaping () -> Void) throws {
            LibraryUploads.beforeCommit = replace
            expectUploadError(label) {
                try declareUpload(declaration(sha(jpegBytes)), in: store)
            } matches: { isConflict($0) }
            LibraryUploads.beforeCommit = nil
            checkEqual(try row(store, id, stem)?.jpgSHA256, nil,
                       "\(label): no hash is recorded")
            checkEqual(try store.session(id: id)?.rev, rev, "\(label): no rev is bumped")
        }

        // The same inode rewritten in place: other bytes, another mtime.
        try refuses("bytes rewritten in place before the commit are not recorded") {
            try? bytes(jpegBytes.count, seed: 8).write(to: path)
        }
        try jpegBytes.write(to: path)

        // A new inode holding the very same bytes: the name no longer means the
        // file that was hashed, so its identity decides.
        try refuses("a file replaced before the commit is not recorded") {
            try? jpegBytes.write(to: path, options: .atomic)
        }

        // The replacement gave the file a new mtime: the client declares what
        // a fresh scan reports (a file whose mtime differs from the row is
        // never hashed, since its row would be changed by the next scan).
        _ = try InboxReconcile.reconcile(
            store: store, sessionID: id, folder: folder,
            jpgExtensions: jpgExtensions, rawExtensions: rawExtensions)
        mtime = try row(store, id, stem)?.jpgMTimeNS ?? 0
        rev = try store.session(id: id)?.rev

        // Nothing replaced: the same declaration now records the hash.
        let declared = try declareUpload(declaration(sha(jpegBytes)), in: store)
        checkEqual(declared.photos.first?.jpg?.state, .complete,
                   "an unchanged file is declared complete")
        checkEqual(try row(store, id, stem)?.jpgSHA256, sha(jpegBytes),
                   "its hash is recorded")
        checkEqual(declared.session.rev, (rev ?? -1) + 1, "recording the hash bumps rev once")

        // The refusal is about the replacement, not the file: a second file the
        // scan found in the same folder still gets its hash.
        let kept = try declareUpload(
            manifest(id, "2026-05-04", [
                UploadPhoto(stem: untouched, jpg: UploadFile(
                    name: "\(untouched).JPG", size: Int64(jpegBytes.count),
                    sha256: sha(jpegBytes), mtimeNS: try row(store, id, untouched)?.jpgMTimeNS ?? 0)),
            ]), in: store)
        checkEqual(kept.photos.first?.jpg?.state, .complete,
                   "an untouched discovered file is declared complete")
        checkEqual(try row(store, id, untouched)?.jpgSHA256, sha(jpegBytes),
                   "an untouched discovered file keeps its hash")
    }

    // MARK: every disk-discovered hash of a manifest is read before the lock

    do {
        // A manifest can describe many files a scan already found complete.
        // Their hashes are read before the transaction, which then re-checks
        // every name and writes all the rows at once.
        let root = try uploadRoot("declare-discovered-many")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = sessionFolder(root, "2026-05-04")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stems = ["DSCF9101", "DSCF9102", "DSCF9103"]
        var onDiskBytes: [String: (jpg: Data, raw: Data)] = [:]
        for (index, name) in stems.enumerated() {
            let jpgData = bytes(2_000 + index, seed: UInt8(20 + index))
            let rawData = bytes(4_000 + index, seed: UInt8(30 + index))
            try jpgData.write(to: folder.appendingPathComponent("\(name).JPG"))
            try rawData.write(to: folder.appendingPathComponent("\(name).RAF"))
            onDiskBytes[name] = (jpgData, rawData)
        }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let opened = try store.openInboxFolder("2026-05-04", now: 1_000)
        _ = try InboxReconcile.reconcile(
            store: store, sessionID: opened.session.id, folder: folder,
            jpgExtensions: jpgExtensions, rawExtensions: rawExtensions)
        let id = opened.session.id
        let rev = try store.session(id: id)?.rev ?? -1

        var photos: [UploadPhoto] = []
        for name in stems {
            let row = try row(store, id, name)
            checkEqual(row?.jpgState, .complete, "the scan discovers \(name).JPG")
            checkEqual(row?.rawState, .complete, "the scan discovers \(name).RAF")
            checkEqual(row?.jpgSHA256, nil, "the scan knows no JPG hash")
            checkEqual(row?.rawSHA256, nil, "the scan knows no RAW hash")
            let data = onDiskBytes[name]!
            photos.append(UploadPhoto(
                stem: name,
                jpg: UploadFile(name: "\(name).JPG", size: Int64(data.jpg.count),
                                sha256: sha(data.jpg), mtimeNS: row?.jpgMTimeNS ?? 0),
                raw: UploadFile(name: "\(name).RAF", size: Int64(data.raw.count),
                                sha256: sha(data.raw), mtimeNS: row?.rawMTimeNS ?? 0)))
        }

        let declared = try declareUpload(manifest(id, "2026-05-04", photos), in: store)
        checkEqual(declared.session.rev, rev + 1, "one transaction records every hash")
        for name in stems {
            let data = onDiskBytes[name]!
            checkEqual(try row(store, id, name)?.jpgSHA256, sha(data.jpg),
                       "\(name).JPG gets the hash its bytes have")
            checkEqual(try row(store, id, name)?.rawSHA256, sha(data.raw),
                       "\(name).RAF gets the hash its bytes have")
            checkEqual(declared.photos.first { $0.stem == name }?.jpg?.state, .complete,
                       "\(name) is reported complete")
        }
    }

    // MARK: a store refusal after the move leaves the landed original in the inbox

    do {
        // Nothing in the inbox is ever unlinked here. A session that stops
        // accepting writes between the move and the commit makes the commit
        // fail with the store's own error, and the bytes — a client's original —
        // stay where they landed, where a retried upload adopts them.
        let root = try uploadRoot("refused-after-move")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { LibraryUploads.beforeCommit = nil }
        let store = try LibraryStore(root: root)
        defer { store.close() }
        let other = try LibraryStore(root: root)
        defer { other.close() }

        try declareUpload(manifest("s-18", [
            UploadPhoto(stem: "R", jpg: file("R.JPG", jpegBytes, mtimeNS: jpegMTime)),
        ]), in: store)
        let writer = try LibraryUploads.beginWrite(sessionID: "s-18", name: "R.JPG",
                                                   offset: 0, in: store)
        try writer.write(jpegBytes)

        LibraryUploads.beforeCommit = { _ = try? other.beginFinalize(sessionID: "s-18") }
        expectStoreError("a session that stopped accepting writes refuses the commit") {
            try writer.finish()
        } matches: { $0 == .sessionNotWritable(id: "s-18", status: .finalizing) }

        let landed = sessionFolder(root, "s-18").appendingPathComponent("R.JPG")
        checkEqual(try Data(contentsOf: landed), jpegBytes,
                   "the moved original stays in the session folder")
        checkEqual(try SyncHash.stamp(fileAt: landed.path).mtimeNs, jpegMTime,
                   "the landed original keeps its declared mtime")
        checkEqual(try row(store, "s-18", "R")?.jpgState, .missing,
                   "the refused slot is left as it was")
        checkEqual(stagingEntries(store), [], "the staged copy was consumed by the move")
    }

    // MARK: a refused hash leaks no descriptor

    do {
        // Every refusal below opens a file, hashes it and gives up. The fd count
        // must come back to where it was: a descriptor leaked on these paths
        // would accumulate once per retried request.
        let root = try uploadRoot("fd-leak")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { LibraryUploads.beforeCommit = nil }
        let folder = sessionFolder(root, "2026-05-04")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try jpegBytes.write(to: folder.appendingPathComponent("DSCF9001.JPG"))
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let opened = try store.openInboxFolder("2026-05-04", now: 1_000)
        _ = try InboxReconcile.reconcile(
            store: store, sessionID: opened.session.id, folder: folder,
            jpgExtensions: jpgExtensions, rawExtensions: rawExtensions)
        let id = opened.session.id
        let mtime = try row(store, id, stem)?.jpgMTimeNS ?? 0

        // A destination that blocks the move and holds other bytes of the same
        // size, so the adoption path opens and hashes it before giving up.
        try declareUpload(manifest("s-19", [
            UploadPhoto(stem: "F", jpg: file("F.JPG", jpegBytes, mtimeNS: 0)),
        ]), in: store)
        try bytes(jpegBytes.count, seed: 4).write(
            to: sessionFolder(root, "s-19").appendingPathComponent("F.JPG"))

        let before = openDescriptors()
        expectUploadError("a hash the disk does not have is refused") {
            try declareUpload(manifest(id, "2026-05-04", [
                UploadPhoto(stem: stem, jpg: UploadFile(
                    name: "\(stem).JPG", size: Int64(jpegBytes.count),
                    sha256: sha(bytes(jpegBytes.count, seed: 9)), mtimeNS: mtime)),
            ]), in: store)
        } matches: { isConflict($0) }
        checkEqual(openDescriptors(), before, "a refused declaration leaks no descriptor")

        let staged = try LibraryUploads.beginWrite(sessionID: "s-19", name: "F.JPG",
                                                   offset: 0, in: store)
        try staged.write(jpegBytes)
        expectUploadError("a destination with other bytes is refused") {
            try staged.finish()
        } matches: { isConflict($0) }
        checkEqual(stagingEntries(store).count, 1, "the staged bytes are kept for a retry")

        // A writer holds the staging directory while it lives, so the descriptor
        // count is compared between two identical refusals — each resuming at
        // the staged size — instead of against a count from outside: a
        // descriptor leaked per attempt would show up between them.
        func refusesToAdopt() throws {
            let writer = try LibraryUploads.beginWrite(sessionID: "s-19", name: "F.JPG",
                                                       offset: Int64(jpegBytes.count), in: store)
            expectUploadError("a retried adoption is refused as well") {
                try writer.finish()
            } matches: { isConflict($0) }
        }

        try refusesToAdopt()
        let afterFirst = openDescriptors()
        try refusesToAdopt()
        checkEqual(openDescriptors(), afterFirst, "a refused adoption leaks no descriptor")
    }

    // MARK: sessions on one calendar day never collide

    do {
        let root = try uploadRoot("same-day")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let morning = try declareUpload(manifest("trip-morning", "2026-05-04", [
            UploadPhoto(stem: "A", jpg: file("A.JPG", jpegBytes, mtimeNS: 0)),
        ]), in: store)
        let evening = try declareUpload(manifest("trip-evening", "2026-05-04", [
            UploadPhoto(stem: "A", jpg: file("A.JPG", rawBytes, mtimeNS: 0)),
        ]), in: store)
        check(morning.session.id != evening.session.id, "two uploads on one day are two sessions")
        checkEqual(evening.session.date, "2026-05-04", "both keep the same archive date")
        check(FileManager.default.fileExists(atPath: sessionFolder(root, "trip-morning").path),
              "the first session folder exists")
        check(FileManager.default.fileExists(atPath: sessionFolder(root, "trip-evening").path),
              "the second session folder exists")
        checkEqual(try row(store, "trip-morning", "A")?.jpgSize, Int64(jpegBytes.count),
                   "each session declares its own file")
        checkEqual(try row(store, "trip-evening", "A")?.jpgSize, Int64(rawBytes.count),
                   "the same stem in two sessions is independent")
    }
}
