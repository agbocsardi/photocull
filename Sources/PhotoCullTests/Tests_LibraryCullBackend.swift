import Foundation
import PhotoCullCore
import PhotoCullHost
import PhotoCullServer

// Covers the culling API's host side on the unified store (docs/ARCHITECTURE.md
// §3.1, Slice 2a): sessions are listed and read by their opaque id instead of a
// date key, the list and the detail reconcile the inbox against `photos` first,
// changes merge through `LibraryStore.applyChanges`, the full-res original is
// served only for a complete JPG, and the store's state machine maps onto the
// wire (409 while finalizing/recovering, 410 once finalized).
//
// Every root is a throwaway directory under the harness temp root: nothing here
// names a real library path, and nothing outside /tmp is written.

/// A 32×24 JPEG, rendered once and embedded, so the preview path runs on macOS
/// and on Linux without ImageIO or a fixture folder.
private let tinyJPEG = Data(base64Encoded: """
    /9j/4AAQSkZJRgABAQAASABIAAD/4QBARXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAAIKADAAQAAAABAAAAGAAAAAD/wAARCAAYACADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9sAQwACAgICAgIDAgIDBQMDAwUGBQUFBQYIBgYGBgYICggICAgICAoKCgoKCgoKDAwMDAwMDg4ODg4PDw8PDw8PDw8P/9sAQwECAgIEBAQHBAQHEAsJCxAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ/90ABAAC/9oADAMBAAIRAxEAPwD0Siiiv7MP4PCiiigD/9D0Siiiv7MP4PCiiigD/9k=
    """.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: " ", with: ""), options: [])!

/// Runs one async test block on its own thread and waits for it. `check` calls
/// inside the block run while this thread is parked, so the counters stay
/// consistent; a thrown error becomes one failed check.
private func asyncBlock(_ label: String, _ body: @escaping @Sendable () async throws -> Void) {
    let outcome = LockedBox<Result<Void, any Error>?>(nil)
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        let result: Result<Void, any Error>
        do {
            try await body()
            result = .success(())
        } catch {
            result = .failure(error)
        }
        outcome.update { $0 = result }
        done.signal()
    }
    done.wait()
    if case .failure(let error)? = outcome.snapshot() {
        check(false, "\(label) threw: \(error)")
    }
}

/// A temp library root with the folders a `PCConfig` points at.
private func tempLibrary(_ tag: String) throws -> (root: URL, cfg: PCConfig) {
    let root = try makeTempDir("cull-api-\(tag)")
    try FileManager.default.createDirectory(at: root.appendingPathComponent("inbox"),
                                            withIntermediateDirectories: true)
    let cfg = PCConfig(paths: PathsConfig(inbox: root.appendingPathComponent("inbox").path,
                                          archive: root.appendingPathComponent("archive").path,
                                          dump: root.appendingPathComponent("dump").path),
                       files: PCConfig.defaultConfig().files)
    return (root, cfg)
}

private func inbox(_ root: URL, _ folder: String, _ name: String) -> URL {
    root.appendingPathComponent("inbox").appendingPathComponent(folder)
        .appendingPathComponent(name)
}

private func writeFile(_ url: URL, _ bytes: Data) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try bytes.write(to: url)
}

func suiteLibraryCullBackend() throws {
    // MARK: - listing and detail come from the store, keyed by id

    asyncBlock("list") {
        let (root, cfg) = try tempLibrary("list")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(inbox(root, "2026-03-04", "DSCF0001.JPG"), Data(repeating: 0x41, count: 8))
        try writeFile(inbox(root, "2026-03-04", "DSCF0001.RAF"), Data(repeating: 0x42, count: 8))
        try writeFile(inbox(root, "2026-03-05", "DSCF0002.JPG"), Data(repeating: 0x43, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")

        let sessions = try await backend.listSessions()
        checkEqual(sessions.count, 2, "one session per inbox folder")
        checkEqual(sessions.map(\.date).sorted(), ["2026-03-04", "2026-03-05"], "each folder's date")
        check(sessions.allSatisfy { $0.id != $0.date }, "a session is addressed by an opaque id")
        checkEqual(sessions.map(\.total), [1, 1], "a JPG+RAW stem counts once")
        checkEqual(sessions.map(\.status), ["open", "open"], "a fresh session is open")
        checkEqual(sessions.map(\.undecided), [1, 1], "nothing is decided yet")
        check(sessions.allSatisfy { $0.rev > 0 }, "each session answers with its store rev")

        let older = sessions.first { $0.date == "2026-03-04" }!
        let detail = try await backend.sessionDetail(id: older.id)
        checkEqual(detail.id, older.id, "the detail echoes the id it was asked for")
        checkEqual(detail.date, "2026-03-04", "the detail keeps the date for display")
        checkEqual(detail.status, "open", "the detail reports the store status")
        checkEqual(detail.rev, older.rev, "list and detail agree on rev")
        checkEqual(detail.lastIndex, 0, "no legacy cursor is carried over")
        checkEqual(detail.photos.count, 1, "one photo row")
        let photo = detail.photos[0]
        checkEqual(photo.stem, "DSCF0001", "the stem is the uppercased one")
        check(photo.hasRaw, "the RAW is reported")
        checkEqual(photo.decision, .undecided, "no decision row means undecided")
        check(photo.preview.hasPrefix("/api/sessions/\(older.id)/photos/DSCF0001/preview?v="),
              "the preview URL is addressed by id")
        check(photo.original?.hasPrefix("/api/sessions/\(older.id)/photos/DSCF0001/original?v=") == true,
              "a complete JPG gets an original URL")
        check(photo.stamps == nil, "an undecided photo has no stamps to report")
        checkEqual(photo.jpgState ?? "", "complete", "the complete JPG slot is reported")
        checkEqual(photo.rawState ?? "", "complete", "the complete RAW slot is reported")
        check(photo.exif == nil, "no preview has been served yet, so no EXIF summary")

        // §3.1: every declared file counts as verified and required.
        checkEqual(sessions.first { $0.date == "2026-03-04" }?.verified, 2,
                   "the JPG+RAW session verifies both files")
        checkEqual(sessions.first { $0.date == "2026-03-04" }?.required, 2,
                   "both files of that session are required")
        checkEqual(sessions.first { $0.date == "2026-03-05" }?.verified, 1,
                   "the JPG-only session verifies its one file")

        // A second pass reconciles again but writes nothing: the rev stands.
        let again = try await backend.sessionDetail(id: older.id)
        checkEqual(again.rev, detail.rev, "a no-op reconcile does not bump rev")
        let listed = try await backend.listSessions()
        checkEqual(listed.first { $0.id == older.id }?.rev, detail.rev,
                   "listing does not bump rev either")

        // A rejected photo's RAW is never sent, so it stops being required (the
        // same rule the finalize refusal applies).
        _ = try await backend.applyChanges(id: older.id, changes: [
            SessionChange(stem: "DSCF0001", value: .decision(.reject),
                          at: LibraryStore.nowMilliseconds()),
        ])
        let afterReject = try await backend.listSessions()
            .first { $0.id == older.id }
        checkEqual(afterReject?.verified, 1, "a rejected photo's landed RAW no longer counts either")
        checkEqual(afterReject?.required, 1, "a rejected photo's RAW is no longer required")

        do {
            _ = try await backend.sessionDetail(id: "no-such-session")
            check(false, "an unknown id is refused")
        } catch let error as CullBackendError {
            if case .notFound = error { check(true, "an unknown id is 404") }
            else { check(false, "an unknown id is 404 (got \(error))") }
        }
    }

    // MARK: - a folder that only holds a RAW is a RAW-only stem

    asyncBlock("raw-only") {
        let (root, cfg) = try tempLibrary("raw-only")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(inbox(root, "undated", "DSCF0010.RAF"), Data(repeating: 0x44, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")

        let sessions = try await backend.listSessions()
        checkEqual(sessions.count, 1, "a RAW-only folder is still a session")
        checkEqual(sessions[0].date, "undated", "a folder that is not date-shaped is undated")
        let detail = try await backend.sessionDetail(id: sessions[0].id)
        checkEqual(detail.photos.count, 1, "the orphan RAW keeps its stem")
        checkEqual(detail.photos[0].stem, "DSCF0010", "the RAW-only stem is listed")
        check(detail.photos[0].hasRaw, "it has a RAW")
        check(detail.photos[0].original == nil, "without a JPG there is no original")

        do {
            _ = try await backend.original(id: sessions[0].id, stem: "DSCF0010")
            check(false, "the original needs a complete JPG")
        } catch let error as CullBackendError {
            if case .notFound = error { check(true, "the original needs a complete JPG") }
            else { check(false, "the original needs a complete JPG (got \(error))") }
        }
    }

    // MARK: - the one-time sidecar import feeds the detail

    asyncBlock("sidecar") {
        let (root, cfg) = try tempLibrary("sidecar")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(inbox(root, "2026-04-05", "DSCF0020.JPG"), Data(repeating: 0x45, count: 8))
        try writeFile(inbox(root, "2026-04-05", "DSCF0021.JPG"), Data(repeating: 0x46, count: 8))
        try writeFile(inbox(root, "2026-04-05", ".photocull.json"), Data("""
            {"version":1,"last_index":1,
             "decisions":{"DSCF0020":"keep","DSCF0021":"reject"},
             "crops":{"DSCF0020":{"x":0.1,"y":0.2,"w":0.5,"h":0.6}},
             "tilts":{"DSCF0020":-3.5},
             "rotations":{"DSCF0021":3}}
            """.utf8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")

        let sessions = try await backend.listSessions()
        checkEqual(sessions.count, 1, "the legacy folder is one session")
        checkEqual(sessions[0].keep, 1, "the imported keep is counted")
        checkEqual(sessions[0].reject, 1, "the imported reject is counted")
        checkEqual(sessions[0].undecided, 0, "the imported folder is fully decided")
        let detail = try await backend.sessionDetail(id: sessions[0].id)
        let keep = detail.photos.first { $0.stem == "DSCF0020" }!
        let reject = detail.photos.first { $0.stem == "DSCF0021" }!
        checkEqual(keep.decision, .keep, "the sidecar decision is served")
        checkEqual(keep.rotation, 0, "rotation comes from the sidecar per stem")
        checkClose(keep.tilt, -3.5, 0.001, "the sidecar tilt is served")
        checkEqual(keep.crop, PhotoCullServer.CropRect(x: 0.1, y: 0.2, w: 0.5, h: 0.6),
                   "the sidecar crop is served")
        checkEqual(reject.decision, .reject, "the second stem keeps its own decision")
        checkEqual(reject.rotation, 3, "the second stem keeps its own rotation")
        check(FileManager.default.fileExists(
            atPath: inbox(root, "2026-04-05", ".photocull.json").path),
              "the sidecar is only read")
    }

    // MARK: - changes merge per field and bump rev once

    asyncBlock("changes") {
        let (root, cfg) = try tempLibrary("changes")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(inbox(root, "2026-05-06", "DSCF0030.JPG"), Data(repeating: 0x47, count: 8))
        try writeFile(inbox(root, "2026-05-06", "DSCF0030.RAF"), Data(repeating: 0x48, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        let before = try await backend.sessionDetail(id: id)
        let at = LibraryStore.nowMilliseconds()

        let after = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0030", value: .decision(.keep), at: at),
            SessionChange(stem: "dscf0030", value: .rotation(2), at: at),
            SessionChange(stem: "DSCF0030",
                          value: .crop(PhotoCullServer.CropRect(x: 0.1, y: 0.1, w: 0.5, h: 0.5)),
                          at: at),
            SessionChange(stem: "DSCF0030", value: .tilt(-3.25), at: at),
        ])
        checkEqual(after.photos[0].decision, .keep, "a decision lands")
        checkEqual(after.photos[0].rotation, 2, "a lowercase stem still matches")
        checkEqual(after.photos[0].crop, PhotoCullServer.CropRect(x: 0.1, y: 0.1, w: 0.5, h: 0.5),
                   "a crop lands")
        checkClose(after.photos[0].tilt, -3.25, 0.001, "a tilt lands")
        checkEqual(after.rev, before.rev + 1, "one batch is one rev bump")
        checkEqual(after.photos[0].stamps?.decision, at, "the winning stamp is reported")
        checkEqual(after.photos[0].stamps?.rotation, at, "each field reports its own stamp")

        let stale = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0030", value: .decision(.reject), at: at - 1_000),
        ])
        checkEqual(stale.photos[0].decision, .keep, "an older stamp loses")
        checkEqual(stale.rev, after.rev, "a change that loses writes nothing")

        let counts = try await backend.listSessions()
        checkEqual(counts[0].keep, 1, "the rollup sees the decision")
        checkEqual(counts[0].undecided, 0, "the rollup sees it decided")

        do {
            _ = try await backend.applyChanges(id: id, changes: [
                SessionChange(stem: "DSCF9999", value: .decision(.keep),
                              at: LibraryStore.nowMilliseconds()),
            ])
            check(false, "an unknown stem is refused")
        } catch let error as CullBackendError {
            if case .notFound = error { check(true, "an unknown stem is 404") }
            else { check(false, "an unknown stem is 404 (got \(error))") }
        }
        checkEqual(try await backend.sessionDetail(id: id).rev, after.rev,
                   "a refused batch writes nothing")
    }

    // MARK: - the state machine maps onto 409 / 410

    asyncBlock("state") {
        let (root, cfg) = try tempLibrary("state")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(inbox(root, "2026-06-07", "DSCF0040.JPG"), Data(repeating: 0x49, count: 8))
        try writeFile(inbox(root, "2026-06-08", "DSCF0041.JPG"), Data(repeating: 0x4A, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let sessions = try await backend.listSessions()
        let finalizingID = sessions.first { $0.date == "2026-06-07" }!.id
        let recoveringID = sessions.first { $0.date == "2026-06-08" }!.id

        let store = try LibraryStore(root: root)
        defer { store.close() }
        try store.beginFinalize(sessionID: finalizingID)
        try store.markRecovering(sessionID: recoveringID)

        let listed = try await backend.listSessions()
        check(!listed.contains { $0.id == finalizingID }, "a finalizing session is not listed")
        checkEqual(listed.first { $0.id == recoveringID }?.status, "recovering",
                   "a recovering session is listed as recovering")

        let recovering = try await backend.sessionDetail(id: recoveringID)
        checkEqual(recovering.status, "recovering", "the detail reports recovering")
        checkEqual(recovering.photos.count, 1, "its last known rows are still served")

        let change = [PhotoCullServer.SessionChange(stem: "DSCF0040", value: .decision(.keep),
                                                    at: LibraryStore.nowMilliseconds())]
        do {
            _ = try await backend.applyChanges(id: finalizingID, changes: change)
            check(false, "a finalizing session refuses changes")
        } catch let error as CullBackendError {
            if case .locked = error { check(true, "finalizing is 409") }
            else { check(false, "finalizing is 409 (got \(error))") }
        }
        do {
            _ = try await backend.applyChanges(
                id: recoveringID,
                changes: [PhotoCullServer.SessionChange(stem: "DSCF0041", value: .decision(.keep),
                                                        at: LibraryStore.nowMilliseconds())])
            check(false, "a recovering session refuses changes")
        } catch let error as CullBackendError {
            if case .locked = error { check(true, "recovering is 409") }
            else { check(false, "recovering is 409 (got \(error))") }
        }

        try store.finalize(sessionID: finalizingID)
        do {
            _ = try await backend.applyChanges(id: finalizingID, changes: change)
            check(false, "a finalized session refuses changes")
        } catch let error as CullBackendError {
            if case .gone = error { check(true, "finalized is 410") }
            else { check(false, "finalized is 410 (got \(error))") }
        }
        check(!(try await backend.listSessions()).contains { $0.id == finalizingID },
              "a finalized session is not listed")
    }

    // MARK: - preview and original bytes

    asyncBlock("images") {
        let (root, cfg) = try tempLibrary("images")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(inbox(root, "2026-07-08", "DSCF0050.JPG"), tinyJPEG)
        try writeFile(inbox(root, "2026-07-08", "DSCF0051.RAF"), Data(repeating: 0x4B, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        let revBefore = try await backend.sessionDetail(id: id).rev

        let preview = try await backend.preview(id: id, stem: "DSCF0050")
        check(preview.data != nil && !(preview.data ?? Data()).isEmpty, "a JPG yields preview bytes")
        check(preview.etag?.contains("pending") == false, "a servable preview is not pending")
        let again = try await backend.preview(id: id, stem: "DSCF0050")
        checkEqual(again.etag, preview.etag, "the same source yields the same etag")

        // §3.1: serving the preview filled the photo's EXIF summary once, from
        // the same source bytes, and the detail now carries it.
        let withExif = try await backend.sessionDetail(id: id)
        let exifPhoto = withExif.photos.first { $0.stem == "DSCF0050" }!
        checkEqual(exifPhoto.jpgState ?? "", "complete", "the JPG slot state is reported")
        checkEqual(exifPhoto.rawState, nil, "a JPG-only stem has no rawState")
        check(exifPhoto.exif != nil, "the preview fills the cached EXIF summary")
        checkEqual(withExif.rev, revBefore + 1, "the EXIF fill bumps rev once, so pollers see it")
        checkEqual(exifPhoto.exif?.pixelWidth, 32,
                   "the summary is the core's, with the oriented width")
        let rawPhoto = withExif.photos.first { $0.stem == "DSCF0051" }!
        checkEqual(rawPhoto.jpgState, nil, "a RAW-only stem has no jpgState")
        checkEqual(rawPhoto.rawState ?? "", "complete", "its RAW slot state is reported")
        check(rawPhoto.exif == nil, "a stem with no preview yet has no EXIF summary")

        let original = try await backend.original(id: id, stem: "DSCF0050")
        checkEqual(original.fileURL?.lastPathComponent, "DSCF0050.JPG",
                   "the original points at the inbox file")
        check(original.data == nil, "the original is read from its file, not memory")
        checkEqual(original.etag, nil,
                   "no recorded hash: the server stamps the descriptor it reads")

        // With the hash the store recorded, the ETag is that hash and the bytes
        // are immutable: a client may cache it forever.
        let store = try LibraryStore(root: root)
        let record = try store.photos(sessionID: id).first { $0.stem == "DSCF0050" }!
        var hashed = record
        hashed.jpgSHA256 = String(repeating: "ab", count: 32)
        try store.upsertPhoto(hashed)
        store.close()
        let immutable = try await backend.original(id: id, stem: "DSCF0050")
        checkEqual(immutable.etag, "sha256-\(String(repeating: "ab", count: 32))",
                   "a recorded jpg_sha256 is the ETag")
        checkEqual(immutable.fileURL?.lastPathComponent, "DSCF0050.JPG",
                   "the hashed original is still the inbox file")
        let detailAfterHash = try await backend.sessionDetail(id: id)
        check(detailAfterHash.photos[0].original?.contains("v=sha256-") == true,
              "the original URL is versioned by the recorded hash")

        do {
            _ = try await backend.preview(id: id, stem: "DSCF9999")
            check(false, "an unknown stem has no preview")
        } catch let error as CullBackendError {
            if case .notFound = error { check(true, "an unknown stem has no preview") }
            else { check(false, "an unknown stem has no preview (got \(error))") }
        }
    }

    // MARK: - a library whose configured inbox has another basename

    asyncBlock("configured-inbox") {
        let root = try makeTempDir("cull-api-configured-inbox")
        defer { try? FileManager.default.removeItem(at: root) }
        // `paths.inbox` is the owner's choice: it need not be named `inbox`.
        let inboxRoot = root.appendingPathComponent("shoots")
        try writeFile(inboxRoot.appendingPathComponent("2026-09-01/DSCF0070.JPG"), tinyJPEG)
        // A decoy at the path the host used to assume must never be served.
        try writeFile(root.appendingPathComponent("inbox/2099-01-01/DSCF9999.JPG"),
                      Data(repeating: 0x4E, count: 8))
        let cfg = PCConfig(paths: PathsConfig(inbox: inboxRoot.path,
                                              archive: root.appendingPathComponent("archive").path,
                                              dump: root.appendingPathComponent("dump").path),
                           files: PCConfig.defaultConfig().files)
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")

        let sessions = try await backend.listSessions()
        checkEqual(sessions.map(\.date), ["2026-09-01"],
                   "the configured inbox is scanned, not <root>/inbox")
        let detail = try await backend.sessionDetail(id: sessions[0].id)
        checkEqual(detail.photos.count, 1, "the configured inbox reconciles into the store")
        let preview = try await backend.preview(id: sessions[0].id, stem: "DSCF0070")
        check(!(preview.data ?? Data()).isEmpty, "a preview renders from the configured inbox")
        let original = try await backend.original(id: sessions[0].id, stem: "DSCF0070")
        checkEqual(original.fileURL?.path,
                   inboxRoot.appendingPathComponent("2026-09-01/DSCF0070.JPG").path,
                   "the original is served from the configured inbox")
    }

    // MARK: - a removed folder keeps its rows instead of destroying the session

    asyncBlock("folder-gone") {
        let (root, cfg) = try tempLibrary("folder-gone")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(inbox(root, "2026-08-09", "DSCF0060.JPG"), Data(repeating: 0x4C, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id

        try FileManager.default.removeItem(at: root.appendingPathComponent("inbox")
            .appendingPathComponent("2026-08-09"))
        let detail = try await backend.sessionDetail(id: id)
        checkEqual(detail.photos.count, 1, "a folder removed in Finder keeps its rows")
        let listed = try await backend.listSessions()
        checkEqual(listed.first { $0.id == id }?.total, 1, "the session survives the missing folder")
    }
}
