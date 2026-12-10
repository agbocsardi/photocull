import Foundation
import PhotoCullCore
import PhotoCullHost
import PhotoCullServer

// Mac Finalize on the store (docs/SLICE-3-PLAN.md, Slice 3b): the Mac's
// `LocalLibraryClient.finalize` keeps every Mac behaviour — keeper JPGs archived,
// rejects to the macOS Trash (a synthetic seam here), `dump/` exports, an
// undecided photo kept, a colliding archive name suffixed — while the queue and
// the session state come from the store: claim first, the shared still-arriving
// check, the state handed to Finalize from the store, Immich rows staged from the archive
// names the run planned and committed `pending` in the transaction that marks
// the session `finalized`, a refusal reopened and a failure held `recovering`.
//
// Every root is a throwaway directory under the harness temp root.

private let captureDate = Date(timeIntervalSince1970: 1_700_000_000)

/// Runs one async block on its own thread and waits for it (the harness's check
/// counters are not thread-safe, so only one block runs at a time).
private func macFinalizeBlock(_ label: String, _ body: @escaping @Sendable () async throws -> Void) {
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

private func library(_ tag: String) throws -> (root: URL, cfg: PCConfig) {
    let root = try makeTempDir("mac-finalize-\(tag)")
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

private func inbox(_ root: URL, _ folder: String, _ name: String) -> URL {
    root.appendingPathComponent("inbox").appendingPathComponent(folder)
        .appendingPathComponent(name)
}

private func archived(_ root: URL, _ folder: String, _ name: String) -> URL {
    root.appendingPathComponent("archive").appendingPathComponent(folder)
        .appendingPathComponent(name)
}

private func dumped(_ root: URL, _ folder: String, _ name: String) -> URL {
    root.appendingPathComponent("dump").appendingPathComponent(folder)
        .appendingPathComponent(name)
}

private func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

/// Writes a file with a stable capture time, so an Immich row's `capture_mtime`
/// is predictable.
private func write(_ url: URL, _ bytes: Int = 64) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try Data(repeating: 0x42, count: bytes).write(to: url)
    try FileManager.default.setAttributes([.modificationDate: captureDate],
                                          ofItemAtPath: url.path)
}

/// The `trash` seam of every Mac finalize below: the rejected file lands in
/// `<root>/test-trash/`, never in the owner's macOS Trash. `failing` makes the
/// move throw, which is a finalize that stopped after claiming a file.
private func testTrash(_ root: URL, failing: Bool = false)
    -> @Sendable (URL) throws -> URL? {
    let sink = root.appendingPathComponent("test-trash", isDirectory: true)
    return { owned in
        if failing {
            throw NSError(domain: "PhotoCullTest", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "synthetic trash failure",
            ])
        }
        try FileManager.default.createDirectory(at: sink, withIntermediateDirectories: true)
        let destination = sink.appendingPathComponent(owned.lastPathComponent)
        try FileManager.default.moveItem(at: owned, to: destination)
        return destination
    }
}

private func status(_ root: URL, _ id: String) throws -> LibrarySessionStatus? {
    let store = try LibraryStore(root: root)
    defer { store.close() }
    return try store.session(id: id)?.status
}

private func queueRows(_ root: URL, _ id: String) throws -> [ImmichQueueRecord] {
    let store = try LibraryStore(root: root)
    defer { store.close() }
    return try store.immichQueue(sessionID: id)
}

/// Opens the session the client lists and applies `changes`, like the Mac UI
/// does: one stamped batch through `apply`.
private func openAndDecide(_ client: LocalLibraryClient, folder: String,
                           _ changes: [PhotoCullCore.SessionChange]) async throws -> String {
    let listed = try await client.sessions()
    guard let summary = listed.first(where: { $0.session.folderName == folder }) else {
        throw NSError(domain: "PhotoCullTest", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "no session \(folder)",
        ])
    }
    _ = try await client.apply(changes: changes, sessionID: summary.session.id)
    return summary.session.id
}

func suiteMacFinalize() throws {
    // Every change is stamped later than the last: the store's LWW needs a
    // strictly newer stamp to replace a field, exactly as the Mac's UI stamps an
    // action with the moment it happened.
    let clock = LockedBox<Int64>(LibraryStore.nowMilliseconds())
    func decide(_ stem: String, _ decision: Decision) -> PhotoCullCore.SessionChange {
        let at = clock.update { $0 += 1; return $0 }
        return .init(stem: stem, field: .decision, value: .decision(decision), at: at)
    }

    // MARK: - keepers archived, rejects to the seam, the store owns the outcome

    macFinalizeBlock("archives-and-trashes") {
        let (root, cfg) = try library("basic")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(inbox(root, "2026-04-01", "DSCF0001.JPG"))
        try write(inbox(root, "2026-04-01", "DSCF0001.RAF"))
        try write(inbox(root, "2026-04-01", "DSCF0002.JPG"))
        try write(inbox(root, "2026-04-01", "DSCF0002.RAF"))
        try write(inbox(root, "2026-04-01", "DSCF0003.JPG"))
        let bus = CullEventBus()
        let client = try LocalLibraryClient(cfg: cfg, events: bus, mode: .real,
                                            trash: testTrash(root))
        let stream = client.changes()
        let id = try await openAndDecide(client, folder: "2026-04-01", [
            decide("DSCF0001", .keep), decide("DSCF0002", .reject), decide("DSCF0003", .keep),
        ])
        let outcome = try await client.finalize(LibraryFinalizeRequest(
            sessionIDs: [id], exportJPGs: false, cropMode: .original))
        checkEqual(outcome.finalized.map(\.id), [id], "the run reports the finalized session")
        checkEqual(outcome.failure, nil, "a clean run reports no failure")
        checkEqual(outcome.result.archived, 3, "the three keepers were archived")
        checkEqual(outcome.result.trashed, 2, "the rejected JPG and its RAW")
        check(exists(archived(root, "2026-04-01", "DSCF0001.JPG")),
              "the keeper JPG is in the archive")
        check(exists(archived(root, "2026-04-01", "DSCF0001.RAF")),
              "the keeper RAW is in the archive")
        check(!exists(archived(root, "2026-04-01", "DSCF0002.JPG")),
              "the rejected JPG is not archived")
        check(exists(root.appendingPathComponent("test-trash/DSCF0002.JPG")),
              "the rejected JPG went to the trash seam")
        check(exists(root.appendingPathComponent("test-trash/DSCF0002.RAF")),
              "the rejected RAW went to the trash seam")
        check(!exists(root.appendingPathComponent("inbox/2026-04-01")),
              "the emptied inbox folder is gone")
        checkEqual(try status(root, id), .finalized, "the store records the session finalized")
        do {
            _ = try await client.session(id: id)
            check(false, "a finalized session is still readable")
        } catch {
            check(true, "a finalized session is refused, like every other read")
        }
        var finalizedEvent: LibraryChange?
        for _ in 0..<20 {
            if finalizedEvent != nil { break }
            finalizedEvent = await withTaskGroup(of: LibraryChange?.self) { group in
                group.addTask {
                    for await change in stream where change == .sessionFinalized(id: id) { return change }
                    return nil
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
        }
        checkEqual(finalizedEvent, .sessionFinalized(id: id),
                   "the finalize is published on the change stream")
    }

    // MARK: - dump exports and an undecided photo kept

    macFinalizeBlock("dump-and-undecided") {
        let (root, cfg) = try library("dump")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(inbox(root, "2026-04-02", "DSCF0010.JPG"))
        try write(inbox(root, "2026-04-02", "DSCF0011.JPG"))
        let reports = LockedBox<[String]>([])
        let client = try LocalLibraryClient(cfg: cfg, mode: .real, immichConfigured: { true },
                                            log: { line in
            reports.update { $0.append(line) }
        }, trash: testTrash(root))
        let id = try await openAndDecide(client, folder: "2026-04-02", [decide("DSCF0010", .keep)])
        let outcome = try await client.finalize(LibraryFinalizeRequest(
            sessionIDs: [id], exportJPGs: true, cropMode: .applyCrop))
        checkEqual(outcome.result.dumped, 2, "both keepers were exported")
        check(exists(dumped(root, "2026-04-02", "DSCF0010.JPG")),
              "the decided keeper is exported under the run's dump folder")
        check(exists(archived(root, "2026-04-02", "DSCF0011.JPG")),
              "an undecided photo is archived as keep, never refused")
        checkEqual(outcome.result.archived, 2, "both photos are archived")
        check(reports.snapshot().contains { $0.contains("1 undecided photo(s) archived as keep") },
              "the undecided count is reported, not refused")
        checkEqual(try queueRows(root, id).map(\.archivePath), ["DSCF0010.JPG", "DSCF0011.JPG"],
                   "the undecided keeper is queued for Immich like the decided one")
    }

    // MARK: - Immich rows: staged from the planned names, then pending

    macFinalizeBlock("immich-rows") {
        let (root, cfg) = try library("immich")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(inbox(root, "2026-04-03", "DSCF0020.JPG"))
        try write(inbox(root, "2026-04-03", "DSCF0020.RAF"))
        // A taken archive name: this run must suffix it, and the queue row must
        // name the file that will really be there.
        try write(archived(root, "2026-04-03", "DSCF0020.JPG"))
        let client = try LocalLibraryClient(cfg: cfg, mode: .real,
                                            immichConfigured: { true }, trash: testTrash(root))
        let id = try await openAndDecide(client, folder: "2026-04-03",
                                        [decide("DSCF0020", .keep)])
        checkEqual(try queueRows(root, id).count, 0, "nothing is queued before the finalize")
        let outcome = try await client.finalize(LibraryFinalizeRequest(
            sessionIDs: [id], exportJPGs: false, cropMode: .original))
        checkEqual(outcome.result.archived, 2, "the keeper JPG and RAW are archived")
        check(exists(archived(root, "2026-04-03", "DSCF0020_2.JPG")),
              "the colliding archive name was suffixed")
        let rows = try queueRows(root, id)
        checkEqual(rows.map(\.status), [.pending, .pending],
                   "the committed rows are pending, so the uploader has work")
        checkEqual(rows.map(\.archivePath), ["DSCF0020_2.JPG", "DSCF0020_2.RAF"],
                   "the rows name the archived files, not the inbox ones")
        let store = try LibraryStore(root: root)
        defer { store.close() }
        checkEqual(try store.immichQueueCounts().pending, 2,
                   "the store's queue depth reports the run's keepers")
        checkEqual(try store.nextDueImmichRow()?.archivePath, "DSCF0020_2.JPG",
                   "the uploader reads the first planned row")

        // Without an Immich target, nothing is queued: a Mac without Immich must
        // not stage work nobody will drain.
        try write(inbox(root, "2026-04-04", "DSCF0030.JPG"))
        let plain = try LocalLibraryClient(cfg: cfg, mode: .real, trash: testTrash(root))
        let second = try await openAndDecide(plain, folder: "2026-04-04",
                                            [decide("DSCF0030", .keep)])
        _ = try await plain.finalize(LibraryFinalizeRequest(
            sessionIDs: [second], exportJPGs: false, cropMode: .original))
        checkEqual(try queueRows(root, second).count, 0,
                   "a Mac with no Immich target stages nothing")
    }

    // MARK: - refusals: still arriving, stale consent; the session reopens

    macFinalizeBlock("still-arriving") {
        let (root, cfg) = try library("arriving")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(inbox(root, "2026-04-05", "DSCF0040.JPG"))
        let client = try LocalLibraryClient(cfg: cfg, mode: .real, trash: testTrash(root))
        let id = try await openAndDecide(client, folder: "2026-04-05",
                                        [decide("DSCF0040", .keep)])
        // Declare a second file that never arrived, as a half-done upload does.
        let store = try LibraryStore(root: root)
        try store.upsertPhoto(PhotoRecord(sessionID: id, stem: "DSCF0041",
                                          jpgName: "DSCF0041.JPG", jpgState: .partial))
        store.close()
        do {
            _ = try await client.finalize(LibraryFinalizeRequest(
                sessionIDs: [id], exportJPGs: false, cropMode: .original))
            check(false, "a session with a file still arriving was finalized")
        } catch let error as LibraryClientError {
            guard case let .finalizeRefused(_, reason) = error else {
                check(false, "unexpected refusal: \(error)")
                return
            }
            check(reason.contains("still arriving"), "the refusal names the arriving files")
        }
        checkEqual(try status(root, id), .open, "a refusal that moved nothing reopens the session")
        check(!exists(archived(root, "2026-04-05", "DSCF0040.JPG")),
              "nothing was archived by the refused run")
    }

    macFinalizeBlock("stale-consent") {
        let (root, cfg) = try library("consent")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(inbox(root, "2026-04-08", "DSCF0070.JPG"))
        let client = try LocalLibraryClient(cfg: cfg, mode: .real, trash: testTrash(root))
        let id = try await openAndDecide(client, folder: "2026-04-08",
                                        [decide("DSCF0070", .keep)])
        let stale = try await client.finalizeSummary(sessionIDs: [id])
        checkEqual(stale.count, 1, "the sheet's baseline is served per session")
        checkEqual(stale[0].stats.keep, 1, "the sheet reads the store's decisions")
        // A phone edit after the sheet opened: the baseline no longer matches.
        _ = try await client.apply(changes: [decide("DSCF0070", .reject)], sessionID: id)
        do {
            _ = try await client.finalize(LibraryFinalizeRequest(
                sessionIDs: [id], exportJPGs: false, cropMode: .original,
                expectations: [stale[0].session.folderName: stale[0].consent]))
            check(false, "a decision changed after the sheet opened was finalized")
        } catch let error as LibraryClientError {
            guard case let .finalizeRefused(_, reason) = error else {
                check(false, "unexpected refusal: \(error)")
                return
            }
            check(reason.contains("changed since Finalize was opened"),
                  "the stale consent is refused with what to do next")
        }
        checkEqual(try status(root, id), .open, "the stale-consent refusal reopens the session")
        check(!exists(archived(root, "2026-04-08", "DSCF0070.JPG")),
              "the stale-consent refusal moved nothing")

        // And the store is the baseline: a fresh summary sees the phone's reject.
        let fresh = try await client.finalizeSummary(sessionIDs: [id])
        checkEqual(fresh[0].stats.reject, 1, "the sheet reads the store, not a sidecar")
        let outcome = try await client.finalize(LibraryFinalizeRequest(
            sessionIDs: [id], exportJPGs: false, cropMode: .original,
            expectations: [fresh[0].session.folderName: fresh[0].consent]))
        checkEqual(outcome.result.trashed, 1, "the fresh baseline finalizes what it showed")
        check(exists(root.appendingPathComponent("test-trash/DSCF0070.JPG")),
              "the phone's reject reached the trash seam")
    }

    // MARK: - a failure that may have moved files holds the session recovering

    macFinalizeBlock("failure-recovers") {
        let (root, cfg) = try library("failure")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(inbox(root, "2026-04-06", "DSCF0050.JPG"))
        let client = try LocalLibraryClient(cfg: cfg, mode: .real,
                                            immichConfigured: { true },
                                            trash: testTrash(root, failing: true))
        let id = try await openAndDecide(client, folder: "2026-04-06",
                                        [decide("DSCF0050", .reject)])
        do {
            _ = try await client.finalize(LibraryFinalizeRequest(
                sessionIDs: [id], exportJPGs: false, cropMode: .original))
            check(false, "a failing trash move was reported as a clean finalize")
        } catch let error as LibraryClientError {
            guard case let .finalizeFailed(_, reason) = error else {
                check(false, "unexpected failure: \(error)")
                return
            }
            check(reason.contains("repair"), "the failure says what to repair")
        }
        checkEqual(try status(root, id), .recovering,
                   "a failure after the claim holds the session for repair")
        checkEqual(try queueRows(root, id).count, 0,
                   "the staged rows of an unfinished run are not published")
        let leftovers = (try? FileManager.default.contentsOfDirectory(
            atPath: root.appendingPathComponent("inbox/2026-04-06").path)) ?? []
        check(leftovers.contains { $0.hasPrefix(".photocull-claims-") },
              "the run left its claims folder, which is what the repair inspects")
        // A recovering session is not offered for culling any more.
        let listed = try await client.sessions()
        checkEqual(listed.first { $0.session.id == id }?.session.status, .recovering,
                   "a recovering session is listed so the owner can see it")
        // Finalizing it again refuses until the repair is done.
        do {
            _ = try await client.finalize(LibraryFinalizeRequest(
                sessionIDs: [id], exportJPGs: false, cropMode: .original))
            check(false, "an unrepaired recovering session finalized again")
        } catch {
            check(true, "an unrepaired recovering session is refused")
        }
    }

    // MARK: - a crash mid-finalize is settled when the local client starts

    macFinalizeBlock("startup-recovery") {
        let (root, cfg) = try library("startup")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(inbox(root, "2026-04-08", "DSCF0070.JPG"))
        let first = try LocalLibraryClient(cfg: cfg, mode: .real)
        let id = try await openAndDecide(first, folder: "2026-04-08", [decide("DSCF0070", .keep)])
        // The process died after the claim, before anything moved.
        let store = try LibraryStore(root: root)
        try store.beginFinalize(sessionID: id)
        store.close()
        _ = try LocalLibraryClient(cfg: cfg, mode: .real)
        checkEqual(try status(root, id), .open, "a standalone Mac start reopens a crashed finalize")
    }

    // MARK: - discarding an empty session's row

    macFinalizeBlock("discard") {
        let (root, cfg) = try library("discard")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("inbox/2026-04-07")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let client = try LocalLibraryClient(cfg: cfg, mode: .real)
        let listed = try await client.sessions()
        checkEqual(listed.count, 1, "an empty inbox folder is still a session")
        let id = listed[0].session.id

        // A session the store believes holds photos is never discarded: the row
        // is the only record of what a folder that vanished held.
        let store = try LibraryStore(root: root)
        try store.upsertPhoto(PhotoRecord(sessionID: id, stem: "DSCF0060",
                                          jpgName: "DSCF0060.JPG", jpgState: .complete))
        try await client.discardSessions(ids: [id])
        checkEqual(try await client.sessions().count, 1, "a session with photos is kept")
        _ = try store.updatePhotos(sessionID: id) { _ in
            (upserts: [], deletes: ["DSCF0060"])
        }
        store.close()
        try FileManager.default.removeItem(at: folder)
        try await client.discardSessions(ids: [id])
        checkEqual(try await client.sessions().count, 0,
                   "an empty session's row is discarded once the folder is gone")
    }
}
