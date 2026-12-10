import Foundation
import PhotoCullCore
import PhotoCullHost
import PhotoCullServer

// Covers `LocalLibraryClient` (docs/SLICE-3-PLAN.md, Slice 3a): the Mac's
// library behind `LibraryClient` on the unified store. Sessions are listed and
// opened by their opaque id after the inbox is reconciled and a legacy
// `.photocull.json` imported once; a stamped write bumps `rev` and shows up on
// the change stream; a change made through the embedded server's backend — same
// store, same bus — reaches the client without polling; the image accessor
// points at real inbox files; and the client refuses a root its `LibraryMode`
// would not allow, before it has created anything.
//
// Every root is a throwaway directory under the harness temp root. Nothing here
// names a real library path as something to open, and nothing outside /tmp is
// written.

/// A 32×24 JPEG, embedded so the preview/ETag path needs no ImageIO and no
/// fixture folder.
private let tinyJPEG = Data(base64Encoded: """
    /9j/4AAQSkZJRgABAQAASABIAAD/4QBARXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAAIKADAAQAAAABAAAAGAAAAAD/wAARCAAYACADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9sAQwACAgICAgIDAgIDBQMDAwUGBQUFBQYIBgYGBgYICggICAgICAoKCgoKCgoKDAwMDAwMDg4ODg4PDw8PDw8PDw8P/9sAQwECAgIEBAQHBAQHEAsJCxAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ/90ABAAC/9oADAMBAAIRAxEAPwD0Siiiv7MP4PCiiigD/9D0Siiiv7MP4PCiiigD/9k=
    """.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: " ", with: ""), options: [])!

/// Runs one async test block on its own thread and waits for it (the harness's
/// `check` counters are not thread-safe, so only one block runs at a time).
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
    let root = try makeTempDir("local-client-\(tag)")
    for name in ["inbox", "archive", "dump"] {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(name),
                                                withIntermediateDirectories: true)
    }
    let cfg = PCConfig(paths: PathsConfig(inbox: root.appendingPathComponent("inbox").path,
                                          archive: root.appendingPathComponent("archive").path,
                                          dump: root.appendingPathComponent("dump").path),
                       files: PCConfig.defaultConfig().files)
    return (root, cfg)
}

private func folderURL(_ root: URL, _ folder: String) -> URL {
    root.appendingPathComponent("inbox").appendingPathComponent(folder)
}

@discardableResult
private func writeFile(_ url: URL, _ bytes: Data = Data(repeating: 0x41, count: 8)) throws -> URL {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try bytes.write(to: url)
    return url
}

/// The first change on `stream`, or nil when nothing arrives in time.
private func nextChange(_ stream: AsyncStream<LibraryChange>,
                        timeout: Double = 5) async -> LibraryChange? {
    await withTaskGroup(of: LibraryChange?.self) { group in
        group.addTask {
            for await change in stream { return change }
            return nil
        }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

/// A store handed to its own thread (`LibraryStore` is not Sendable).
private final class StoreBox: @unchecked Sendable {
    let store: LibraryStore
    init(_ store: LibraryStore) { self.store = store }
}

func suiteLocalLibraryClient() throws {
    let t0 = LibraryStore.nowMilliseconds()

    // MARK: - list and detail after reconcile + the one-time sidecar import

    asyncBlock("list-and-detail") {
        let (root, cfg) = try tempLibrary("list")
        defer { try? FileManager.default.removeItem(at: root) }
        // A legacy sidecar: imported once, so the client's first list carries
        // decisions the Mac never wrote through the store.
        try writeFile(folderURL(root, "2026-03-04").appendingPathComponent("DSCF0001.JPG"), tinyJPEG)
        try writeFile(folderURL(root, "2026-03-04").appendingPathComponent("DSCF0001.RAF"))
        try writeFile(folderURL(root, "2026-03-04").appendingPathComponent("DSCF0002.JPG"), tinyJPEG)
        try writeFile(folderURL(root, "2026-03-04").appendingPathComponent("DSCF0002.RAF"))
        try Data("""
            {"version":1,"last_index":4,
             "decisions":{"DSCF0002":"reject"},
             "crops":{"DSCF0001":{"x":0.1,"y":0.2,"w":0.5,"h":0.6}},
             "rotations":{"DSCF0001":1},
             "stamps":{"DSCF0001":{"crop":111,"rotation":112},"DSCF0002":{"decision":113}}}
            """.utf8).write(to: folderURL(root, "2026-03-04").appendingPathComponent(".photocull.json"))
        // A second, sidecar-less folder: the client still makes it a session.
        try writeFile(folderURL(root, "2026-03-05").appendingPathComponent("DSCF0003.JPG"), tinyJPEG)

        let client = try LocalLibraryClient(cfg: cfg, mode: .real)
        let sessions = try await client.sessions()
        checkEqual(sessions.count, 2, "one session per inbox folder")
        checkEqual(sessions.map(\.session.date).sorted(), ["2026-03-04", "2026-03-05"],
                   "each folder's date")
        check(sessions.allSatisfy { $0.session.id != $0.session.date },
              "a session is addressed by an opaque id")
        check(sessions.allSatisfy { $0.session.status == .open }, "fresh sessions are open")
        check(sessions.allSatisfy { $0.session.rev > 0 }, "each session reports its store rev")

        let older = sessions.first { $0.session.date == "2026-03-04" }!
        checkEqual(older.counts.total, 2, "a JPG+RAW stem counts once")
        checkEqual(older.counts.keep, 0, "nothing was decided keep")
        checkEqual(older.counts.reject, 1, "the sidecar's reject was imported")
        checkEqual(older.counts.undecided, 1, "the other stem is undecided")
        checkEqual(older.upload.verified, 3, "of the required files, all three landed")
        checkEqual(older.upload.required, 3,
                   "a rejected photo's RAW is not required (the server's rule)")

        let snapshot = try await client.session(id: older.session.id)
        checkEqual(snapshot.session.id, older.session.id, "the snapshot echoes the id")
        checkEqual(snapshot.session.rev, older.session.rev, "list and snapshot agree on rev")
        checkEqual(snapshot.photos.count, 2, "two photo rows")
        checkEqual(snapshot.counts, older.counts, "the snapshot recomputes the same counts")
        checkEqual(snapshot.upload, older.upload, "and the same upload progress")
        checkEqual(snapshot.decision("DSCF0002")?.decision, .reject,
                   "the imported reject is on the snapshot")
        checkEqual(snapshot.decision("DSCF0001")?.rotation, 1, "the imported quarter turn is there")
        checkEqual(snapshot.decision("DSCF0001")?.crop,
                   CropRect(x: 0.1, y: 0.2, w: 0.5, h: 0.6), "the imported crop is there")
        checkEqual(snapshot.decision("DSCF0001")?.cropAt, 111, "with its own stamp")
        checkEqual(snapshot.photo("DSCF0001")?.jpgName, "DSCF0001.JPG",
                   "the disk scan recorded the JPG")
        checkEqual(snapshot.photo("DSCF0001")?.rawName, "DSCF0001.RAF",
                   "and its RAW")

        // A second list reconciles again but writes nothing: rev stands, and the
        // sidecar was not re-imported (the imported reject survives an edit made
        // through the client).
        _ = try await client.apply(changes: [PhotoCullCore.SessionChange(
            stem: "DSCF0002", field: .decision, value: .decision(.keep), at: t0)],
            sessionID: older.session.id)
        let again = try await client.sessions()
        checkEqual(again.first { $0.session.id == older.session.id }?.counts.keep, 1,
                   "the client's own edit is what the next list shows")
        let reread = try await client.session(id: older.session.id)
        checkEqual(reread.decision("DSCF0002")?.decision, .keep,
                   "a second open does not resurrect the sidecar's reject")
        let sidecar = folderURL(root, "2026-03-04").appendingPathComponent(".photocull.json")
        check(FileManager.default.fileExists(atPath: sidecar.path),
              "the client only ever reads the legacy sidecar")

        // A session a finalize has claimed is readable but not writable, and a
        // finalized one is refused outright — the store's own state machine,
        // reported as the store reports it.
        let box = StoreBox(try LibraryStore(root: root))
        defer { box.store.close() }
        try box.store.beginFinalize(sessionID: older.session.id)
        let claimed = try await client.session(id: older.session.id)
        checkEqual(claimed.session.status, .finalizing, "a claimed session is still readable")
        do {
            _ = try await client.apply(changes: [PhotoCullCore.SessionChange(
                stem: "DSCF0002", field: .decision, value: .decision(.undecided), at: t0)],
                sessionID: older.session.id)
            check(false, "a finalizing session accepted a write")
        } catch let error as LibraryStoreError {
            checkEqual(error, .sessionNotWritable(id: older.session.id, status: .finalizing),
                       "a finalizing session refuses writes with the store's error")
        }
        try box.store.finalize(sessionID: older.session.id)
        do {
            _ = try await client.session(id: older.session.id)
            check(false, "a finalized session answered")
        } catch let error as LibraryStoreError {
            checkEqual(error, .sessionFinalized(older.session.id),
                       "a finalized session is gone")
        }
    }

    // MARK: - the image accessor points at the inbox files

    asyncBlock("images") {
        let (root, cfg) = try tempLibrary("images")
        defer { try? FileManager.default.removeItem(at: root) }
        let jpg = try writeFile(folderURL(root, "2026-03-06").appendingPathComponent("DSCF0010.JPG"),
                                tinyJPEG)
        try writeFile(folderURL(root, "2026-03-06").appendingPathComponent("DSCF0010.RAF"))
        let raw = try writeFile(folderURL(root, "2026-03-06").appendingPathComponent("DSCF0011.RAF"))

        let client = try LocalLibraryClient(cfg: cfg, mode: .real)
        let session = try await client.sessions().first!
        let display = try await client.image(sessionID: session.session.id, stem: "DSCF0010",
                                            variant: .display)
        checkEqual(display.url.path, jpg.path, "display is the inbox JPG")
        // A disk-scanned row has no recorded hash, so the token is the file's
        // live `(size, mtime)` stamp — never nil for a landed file.
        check(display.etag?.hasPrefix("sha256-") == false && display.etag?.isEmpty == false,
              "a landed file is versioned by its live (size, mtime) stamp")
        checkEqual(try Data(contentsOf: display.url), tinyJPEG, "the bytes are the inbox bytes")
        let original = try await client.image(sessionID: session.session.id, stem: "DSCF0010",
                                             variant: .original)
        checkEqual(original.url.path, jpg.path, "original is the same verified JPG")

        // A RAW-only stem has no original, but is displayable (ImageIO reads the
        // JPEG a RAW embeds) — the same source `FilePairs` gives the app.
        let rawDisplay = try await client.image(sessionID: session.session.id, stem: "DSCF0011",
                                               variant: .display)
        checkEqual(rawDisplay.url.path, raw.path, "a RAW-only stem displays from the RAW")
        do {
            _ = try await client.image(sessionID: session.session.id, stem: "DSCF0011",
                                       variant: .original)
            check(false, "a RAW-only stem answered an original")
        } catch let error as LibraryClientError {
            checkEqual(error, .imageUnavailable(sessionID: session.session.id, stem: "DSCF0011",
                                                variant: .original),
                       "a RAW-only stem has no original")
        }
        do {
            _ = try await client.image(sessionID: session.session.id, stem: "NOPE",
                                       variant: .display)
            check(false, "an unknown stem answered")
        } catch let error as LibraryClientError {
            checkEqual(error, .unknownPhoto(sessionID: session.session.id, stem: "NOPE"),
                       "an unknown stem is refused")
        }
    }

    // MARK: - ingest registers its sessions in the store

    asyncBlock("ingest") {
        let (root, cfg) = try tempLibrary("ingest")
        defer { try? FileManager.default.removeItem(at: root) }
        // A card-shaped source folder with one JPG: which date folder it lands
        // in is Ingest's business (another suite), not this one's.
        let card = try makeTempDir("local-client-card")
        defer { try? FileManager.default.removeItem(at: card) }
        try writeFile(card.appendingPathComponent("DCIM/100_FUJI/DSF1000.JPG"), tinyJPEG)

        let client = try LocalLibraryClient(cfg: cfg, mode: .real)
        let stream = client.changes()
        let result = try await client.ingest(source: card) { _ in }
        checkEqual(result.copied, 1, "ingest copied the card's one JPG")
        checkEqual(result.folders.count, 1, "the capture lands in one session folder")

        // The session exists because ingest registered it, without the caller
        // rescanning the inbox.
        let sessions = try await client.sessions()
        checkEqual(sessions.count, 1, "ingest's folder is a session")
        checkEqual(sessions.first?.session.date, result.folders.first,
                   "the session's date is the folder ingest chose")
        checkEqual(sessions.first?.counts.total, 1, "and its one photo")

        // And the change stream announced it, so a UI that never listed it knows
        // to refetch.
        let event = await nextChange(stream)
        checkEqual(event, sessions.first.map {
            .sessionChanged(id: $0.session.id, rev: $0.session.rev)
        }, "ingest publishes the new session's id and rev")
    }

    // MARK: - a write bumps rev and appears on the change stream

    asyncBlock("write-and-stream") {
        let (root, cfg) = try tempLibrary("write")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(folderURL(root, "2026-03-07").appendingPathComponent("DSCF0020.JPG"), tinyJPEG)
        let client = try LocalLibraryClient(cfg: cfg, mode: .real)
        let listed = try await client.sessions().first!
        let stream = client.changes()

        let written = try await client.apply(changes: [
            PhotoCullCore.SessionChange(stem: "DSCF0020", field: .decision,
                                       value: .decision(.keep), at: t0),
            PhotoCullCore.SessionChange(stem: "DSCF0020", field: .tilt,
                                       value: .tilt(1.5), at: t0),
        ], sessionID: listed.session.id)
        checkEqual(written.session.rev, listed.session.rev + 1, "one batch is one rev bump")
        checkEqual(written.decision("DSCF0020")?.decision, .keep, "the decision landed")
        checkEqual(written.decision("DSCF0020")?.decisionAt, t0, "with the stamp it was given")
        checkClose(written.decision("DSCF0020")?.tilt ?? 0, 1.5, 0.001, "the tilt landed too")
        checkEqual(written.counts.keep, 1, "the rollup follows the write")

        let event = await nextChange(stream)
        checkEqual(event, .sessionChanged(id: listed.session.id, rev: written.session.rev),
                   "the write appears on the change stream with the store's rev")

        // A change that changes nothing writes nothing: no rev bump, no event.
        let unchanged = try await client.apply(changes: [
            PhotoCullCore.SessionChange(stem: "DSCF0020", field: .decision,
                                       value: .decision(.keep), at: t0),
        ], sessionID: listed.session.id)
        checkEqual(unchanged.session.rev, written.session.rev,
                   "a replayed change does not bump rev")

        // An unknown stem is a caller bug, refused before anything is written.
        do {
            _ = try await client.apply(changes: [
                PhotoCullCore.SessionChange(stem: "NOPE", field: .decision,
                                           value: .decision(.reject), at: t0),
            ], sessionID: listed.session.id)
            check(false, "an unknown stem was accepted")
        } catch let error as LibraryClientError {
            checkEqual(error, .unknownPhoto(sessionID: listed.session.id, stem: "NOPE"),
                       "an unknown stem is refused")
        }
        let afterRefusal = try await client.session(id: listed.session.id)
        checkEqual(afterRefusal.session.rev, written.session.rev,
                   "the refused batch wrote nothing")
    }

    // MARK: - Finalize goes through the same client (the Mac flow is its own suite)

    asyncBlock("finalize-through-client") {
        let (root, cfg) = try tempLibrary("finalize")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(folderURL(root, "2026-03-08").appendingPathComponent("DSCF0030.JPG"), tinyJPEG)
        // A synthetic trash seam: the checks never touch the owner's macOS Trash.
        let client = try LocalLibraryClient(cfg: cfg, mode: .real, trash: { owned in owned })
        let session = try await client.sessions().first!
        _ = try await client.apply(changes: [
            PhotoCullCore.SessionChange(stem: "DSCF0030", field: .decision,
                                        value: .decision(.keep), at: t0),
        ], sessionID: session.session.id)
        let outcome = try await client.finalize(LibraryFinalizeRequest(
            sessionIDs: [session.session.id], exportJPGs: false, cropMode: .original))
        checkEqual(outcome.finalized.count, 1, "the client finalizes the session on the store")
        checkEqual(outcome.result.archived, 1, "the keeper was archived by Finalize itself")
        checkEqual(try await client.sessions().count, 0, "a finalized session leaves the list")
        // `Tests_MacFinalize` covers Trash, dump, suffixing, refusals and recovery.
    }

    // MARK: - a phone write through the embedded server reaches the client

    asyncBlock("server-backend-stream") {
        let (root, cfg) = try tempLibrary("server")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(folderURL(root, "2026-03-09").appendingPathComponent("DSCF0040.JPG"), tinyJPEG)
        // One bus for both sides: the client publishes and listens on the same
        // bus `CullServerHost` serves `/api/events` from.
        let bus = CullEventBus()
        let client = try LocalLibraryClient(cfg: cfg, events: bus, mode: .real)
        let listed = try await client.sessions().first!
        let stream = client.changes()

        // The server's backend opens its own store connection on the same root —
        // exactly what a request from the phone does.
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host", events: bus)
        let detail = try await backend.applyChanges(id: listed.session.id, changes: [
            PhotoCullServer.SessionChange(stem: "DSCF0040", value: .decision(.reject), at: t0),
        ])
        checkEqual(detail.rev, listed.session.rev + 1, "the server's write bumped the store's rev")

        let event = await nextChange(stream)
        checkEqual(event, .sessionChanged(id: listed.session.id, rev: detail.rev),
                   "the phone's write arrives on the client's stream, no polling")

        // And the Mac sees the phone's decision on its next detail read.
        let seen = try await client.session(id: listed.session.id)
        checkEqual(seen.decision("DSCF0040")?.decision, .reject,
                   "the phone's decision is in the client's snapshot")
        checkEqual(seen.session.rev, detail.rev, "and at the same rev")
    }

    // MARK: - mode gating

    asyncBlock("gating") {
        let (root, cfg) = try tempLibrary("gate")
        defer { try? FileManager.default.removeItem(at: root) }

        // DEV may only open the throwaway dev library. The refusal happens before
        // the store is opened, so nothing was created for this root. The message
        // is about the database root the inbox would get: `<parent of inbox>`.
        do {
            _ = try LocalLibraryClient(cfg: cfg, mode: .dev)
            check(false, "a dev-mode client accepted a root outside the dev library")
        } catch let error as LibraryClientError {
            if case let .refusedRoot(path, reason) = error {
                checkEqual(path, root.path, "the refused path is the database root")
                check(reason.contains(LibraryMode.devRoot), "the reason names the dev root")
            } else {
                check(false, "unexpected refusal: \(error)")
            }
        }
        check(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".photocull").path),
              "a refused root gets no .photocull directory")

        // REAL may open a disposable absolute root, and lists an empty inbox
        // without creating a session for it. FIXTURE may not: only a generated
        // fixture root is openable there (checked below).
        let realClient = try LocalLibraryClient(cfg: cfg, mode: .real)
        checkEqual(try await realClient.sessions().count, 0,
                   "a REAL client lists an empty inbox")
        do {
            _ = try LocalLibraryClient(cfg: cfg, mode: .fixture)
            check(false, "a fixture client accepted a root that is not a generated fixture root")
        } catch let error as LibraryClientError {
            if case .refusedRoot = error { check(true, "a non-generated fixture root is refused") }
            else { check(false, "unexpected refusal: \(error)") }
        }

        // A generated fixture root — the only shape `PCConfig.loadFixture`
        // accepts — is openable in FIXTURE mode, and is the root the gate derives.
        let fixtureRoot = "/private/tmp/" + PCConfig.generatedFixtureRootPrefixes[0]
            + UUID().uuidString.lowercased()
        let fm = FileManager.default
        try fm.createDirectory(atPath: fixtureRoot, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(atPath: fixtureRoot) }
        for name in ["inbox", "archive", "export"] {
            try fm.createDirectory(atPath: fixtureRoot + "/" + name, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
        }
        let fixtureCfg = PCConfig(
            paths: PathsConfig(inbox: fixtureRoot + "/inbox",
                               archive: fixtureRoot + "/archive",
                               dump: fixtureRoot + "/export"),
            files: PCConfig.defaultConfig().files)
        let fixtureClient = try LocalLibraryClient(cfg: fixtureCfg, mode: .fixture)
        checkEqual(try await fixtureClient.sessions().count, 0,
                   "a fixture client opens the generated fixture root")

        // FIXTURE refuses the real library, and REAL refuses the dev library. The
        // gate is pure (it canonicalises ancestors and never creates), so naming
        // these two live locations only ever refuses them.
        func gated(_ inbox: String, _ mode: LibraryMode, _ label: String) {
            let cfg = PCConfig(paths: PathsConfig(inbox: inbox,
                                                  archive: "/tmp/photocull-gate-archive",
                                                  dump: "/tmp/photocull-gate-dump"),
                               files: PCConfig.defaultConfig().files)
            do {
                _ = try LocalLibraryClient(cfg: cfg, mode: mode)
                check(false, "\(label) accepted")
            } catch let error as LibraryClientError {
                if case .refusedRoot = error { check(true, "\(label) is refused") }
                else { check(false, "\(label) failed with \(error)") }
            } catch {
                check(false, "\(label) failed with \(error)")
            }
        }
        gated(NSHomeDirectory() + "/Pictures/PhotoCull/inbox", .fixture,
              "the real library in fixture mode")
        gated(LibraryMode.devRoot + "/inbox", .real, "the dev library in REAL mode")
    }

    // MARK: - the gate judges the inbox too, resolved

    asyncBlock("inbox-symlink-gate") {
        // The finding this covers: the database root looked right (a folder
        // inside the dev library) while the inbox itself was a symlink out of it.
        // Creating the scratch folders under the dev library is what a dev run
        // does anyway, and it is never the real library. Nothing is left behind.
        let realLike = try makeTempDir("local-client-real-like")
        defer { try? FileManager.default.removeItem(at: realLike) }
        let scratch = LibraryMode.devRoot + "/t3-gate-" + UUID().uuidString.lowercased()
        let fm = FileManager.default
        try fm.createDirectory(atPath: scratch, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(atPath: scratch) }
        let link = scratch + "/inbox"
        try fm.createSymbolicLink(atPath: link, withDestinationPath: realLike.path)
        let escaped = PCConfig(paths: PathsConfig(inbox: link,
                                                  archive: scratch + "/archive",
                                                  dump: scratch + "/dump"),
                               files: PCConfig.defaultConfig().files)
        do {
            _ = try LocalLibraryClient(cfg: escaped, mode: .dev)
            check(false, "a dev-mode client followed an inbox symlink out of the dev library")
        } catch let error as LibraryClientError {
            if case let .refusedRoot(path, reason) = error {
                checkEqual(path, link, "the refused folder is the inbox that escapes")
                check(reason.contains("resolves outside"), "the reason says the inbox escapes")
            } else {
                check(false, "unexpected refusal: \(error)")
            }
        }
        check(!fm.fileExists(atPath: scratch + "/.photocull"),
              "a refused inbox leaves no store behind")

        // An inbox that *is* the dev library root is one decision, reported by the
        // client and by `PCConfig.validate` alike: its database root would be
        // `~/Library/Caches`, outside the dev library.
        let atRoot = PCConfig(paths: PathsConfig(inbox: LibraryMode.devRoot,
                                                 archive: LibraryMode.devRoot + "/archive",
                                                 dump: LibraryMode.devRoot + "/export"),
                              files: PCConfig.defaultConfig().files)
        var refusal: String?
        do {
            _ = try LocalLibraryClient(cfg: atRoot, mode: .dev)
            check(false, "a dev-mode client accepted the dev library root as its inbox")
        } catch let error as LibraryClientError {
            if case let .refusedRoot(_, reason) = error { refusal = reason }
        } catch {
            check(false, "unexpected refusal: \(error)")
        }
        let reported = atRoot.validate()
        check(refusal != nil && reported.contains { $0.contains(refusal!) },
              "Settings reports the same refusal the client gives: \(reported)")
        check(!FileManager.default.fileExists(atPath: LibraryMode.devRoot + "/.photocull"),
              "neither the client nor validate created a store there")

        // An inbox that was missing when the client opened and became a symlink
        // out of the dev library afterwards is refused at the next use.
        let later = scratch + "/later-inbox"
        let lateCfg = PCConfig(paths: PathsConfig(inbox: later, archive: scratch + "/archive",
                                                  dump: scratch + "/dump"),
                               files: PCConfig.defaultConfig().files)
        let client = try LocalLibraryClient(cfg: lateCfg, mode: .dev)
        try fm.createSymbolicLink(atPath: later, withDestinationPath: realLike.path)
        do {
            _ = try await client.sessions()
            check(false, "a client used an inbox that became a symlink out of the dev library")
        } catch let error as LibraryClientError {
            if case .refusedRoot = error { check(true, "the swapped inbox is refused at use") }
            else { check(false, "unexpected error: \(error)") }
        }
        do {
            _ = try await client.ingest(source: realLike, progress: { _ in })
            check(false, "ingest wrote through a swapped inbox")
        } catch let error as LibraryClientError {
            if case .refusedRoot = error { check(true, "ingest re-checks the gate before copying") }
            else { check(false, "unexpected error: \(error)") }
        }
        check(!fm.fileExists(atPath: scratch + "/.photocull"), "nothing was opened behind the swap")
    }

    // MARK: - an overflowed change stream says so instead of dropping

    asyncBlock("stream-overflow") {
        let (root, cfg) = try tempLibrary("overflow")
        defer { try? FileManager.default.removeItem(at: root) }
        let bus = CullEventBus()
        let client = try LocalLibraryClient(cfg: cfg, events: bus, mode: .real)
        let stream = client.changes()

        // Nobody reads the stream while more changes than it buffers are
        // published. The relay pumps the bus, so the bus buffers nothing: the
        // overflow happens where the consumer's backlog is held. The short wait
        // lets that pump catch up with the burst — nothing is consuming yet.
        let excess = LocalLibraryClient.changeBufferLimit + 40
        for index in 0..<excess {
            bus.publish(.sessionUpdated(id: "s\(index)", rev: Int64(index)))
        }
        // No wait: the relay is fed synchronously by publish, so the collapse has
        // already happened — there is no buffer upstream of it to drain.
        check(bus.subscriberCount == 0, "the client holds no buffered bus stream")
        let first = await nextChange(stream)
        checkEqual(first, .resync,
                   "past \(LocalLibraryClient.changeBufferLimit) unread changes the backlog is one .resync")

        // And the stream recovers: everything published after the collapse still
        // arrives, in order, so a listener that refetches on `.resync` keeps up.
        bus.publish(.sessionFinalized(id: "after-resync"))
        var recovered = false
        for _ in 0..<(excess + 8) {
            guard let change = await nextChange(stream) else { break }
            if change == .sessionFinalized(id: "after-resync") { recovered = true; break }
        }
        check(recovered, "the stream keeps delivering changes after a resync")
    }

    // MARK: - a copied folder that cannot be registered is a failure

    asyncBlock("ingest-registration-failure") {
        let (root, cfg) = try tempLibrary("ingest-fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let card = try makeTempDir("local-client-card-fail")
        defer { try? FileManager.default.removeItem(at: card) }
        let source = try writeFile(card.appendingPathComponent("DCIM/100_FUJI/DSF1001.JPG"), tinyJPEG)
        // The date folder ingest will write into already exists, with a sidecar
        // the one-time import cannot read (a directory, so the read is an I/O
        // error rather than "absent"): the folder cannot become a session.
        let date = ExifReader.captureDate(url: source)
        try FileManager.default.createDirectory(
            at: folderURL(root, date).appendingPathComponent(".photocull.json"),
            withIntermediateDirectories: true)

        let client = try LocalLibraryClient(cfg: cfg, mode: .real)
        do {
            _ = try await client.ingest(source: card) { _ in }
            check(false, "ingest reported a clean success for a folder it could not register")
        } catch let error as LibraryClientError {
            if case let .ingestRegistrationFailed(folders, reason) = error {
                checkEqual(folders, [date], "the copied folder that did not register is named")
                check(!reason.isEmpty, "with the store's reason")
            } else {
                check(false, "unexpected ingest error: \(error)")
            }
        }
        // The copy itself happened: the failure is about registration, not the card.
        check(FileManager.default.fileExists(
                  atPath: folderURL(root, date).appendingPathComponent("DSF1001.JPG").path),
              "the card's photo was copied before registration failed")
    }
}
