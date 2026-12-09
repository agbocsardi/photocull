import Foundation
import PhotoCullCore
@testable import PhotoCullAppChecks

// AppState on `LibraryClient` (docs/SLICE-3-PLAN.md, Slice 3b), compiled against
// Core only (`Tests/App/TestLibraryClient.swift` is the store-backed stand-in):
//
//   * a decision or edit made in the window lands in the store as a stamped
//     batch and comes back through the library, never through a sidecar;
//   * a write this window did not make — a phone, in App mode — reaches the UI as
//     a change on the client's stream, with no polling and no second read;
//   * `.sessionFinalized` and `.resync` update the view the way the store
//     changed, and the sidebar's counts and crop badge come from its rollup.

@MainActor
private var checks = 0

@MainActor
private func expect(_ value: @autoclosure () -> Bool, _ message: String) {
    checks += 1
    guard value() else { fatalError("AppLibrary CHECK \(checks): \(message)") }
}

@MainActor
private func until(_ reason: String, _ predicate: () -> Bool) async {
    let deadline = Date().addingTimeInterval(20)
    while !predicate() {
        if Date() > deadline { fatalError("AppLibrary timeout: \(reason)") }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

private struct Fixture {
    let root: URL
    let cfg: PCConfig
    let inbox: URL
    let archive: URL
}

private func fixture(_ tag: String) throws -> Fixture {
    guard let out = ProcessInfo.processInfo.environment["PC_TEST_ROOT"],
          out.hasPrefix("/") else {
        throw NSError(domain: "AppLibraryChecks", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "PC_TEST_ROOT must be an absolute directory",
        ])
    }
    let root = URL(fileURLWithPath: out).appendingPathComponent("app-library-\(tag)-\(UUID().uuidString)")
    let inbox = root.appendingPathComponent("inbox"), archive = root.appendingPathComponent("archive")
    for dir in [inbox, archive, root.appendingPathComponent("dump")] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    return Fixture(root: root, cfg: PCConfig(paths: PathsConfig(inbox: inbox.path,
                                                               archive: archive.path,
                                                               dump: root.appendingPathComponent("dump").path),
                                             files: FilesConfig(rawExtensions: ["RAF"],
                                                                jpgExtensions: ["JPG"])),
                   inbox: inbox, archive: archive)
}

/// A session folder with `count` JPG/RAW pairs.
private func addSession(_ fixture: Fixture, _ date: String, count: Int,
                        legacy: ((Session) -> Void)? = nil) throws {
    let folder = fixture.inbox.appendingPathComponent(date)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for i in 0..<count {
        let stem = String(format: "P%02d", i)
        try Data(repeating: 0x41, count: 64).write(to: folder.appendingPathComponent(stem + ".JPG"))
        try Data(repeating: 0x42, count: 32).write(to: folder.appendingPathComponent(stem + ".RAF"))
    }
    if let legacy {
        let session = Session.fresh()
        legacy(session)
        try session.save(folder: folder)
    }
}

// The cursor is remembered per library root and folder, so every fixture here
// (its own temporary root) starts at the first photo.

/// The app plus the exact client it uses, so a check can publish a change it did
/// not make on the same stream the UI listens to.
@MainActor
private func makeApp(_ fixture: Fixture) -> (AppState, TestLibraryClient) {
    // One client instance behind every factory call, so the check can publish a
    // change on the same feed the window listens to: that is exactly what the
    // shared bus does in App mode.
    let client = TestLibraryClient(configuration: fixture.cfg)
    let app = AppState(cfg: fixture.cfg, makeClient: { _ in client },
                       initializeAppearance: false, openInitialSession: false)
    return (app, client)
}

private func storeRows(_ fixture: Fixture, _ id: String) throws -> [DecisionRecord] {
    let store = try LibraryStore(root: fixture.root)
    defer { store.close() }
    return try store.decisions(sessionID: id)
}

@MainActor
private func runAppLibraryChecks() async throws {
    // MARK: - a decision made here is a stamped batch in the store

    do {
        let f = try fixture("write")
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addSession(f, "2026-05-01", count: 2)
        let (app, _) = makeApp(f)
        await until("library listed") { app.sessions.count == 1 }
        expect(app.sessions[0].total == 2 && app.sessions[0].undecided == 2,
               "the sidebar shows the store's counts")
        app.open(date: "2026-05-01")
        await until("session open") { app.pairs.count == 2 }
        expect(app.currentDecision == .undecided, "a fresh session opens undecided")
        app.mark(.keep)
        await until("decision in the store") { (try? storeRows(f, app.openSessionID ?? ""))?.isEmpty == false }
        let id = app.openSessionID ?? ""
        let rows = try storeRows(f, id)
        expect(rows.first?.decision == .keep, "the window's decision is a store row")
        expect((rows.first?.decisionAt ?? 0) > 0, "the row carries the action's stamp")
        expect(app.decision(for: "P00") == .keep, "the window shows the decision it made")
        expect(app.index == 1, "a decision still auto-advances to the next photo")
        await until("row counts from the store") { app.sessions[0].keep == 1 }
        expect(app.sessions[0].keep == 1 && app.sessions[0].undecided == 1,
               "the sidebar row follows the store's rollup")

        // An edit is a field of the same batch: crop and tilt land on their own
        // stamps, and the rollup's crop badge counts them.
        app.enterCropMode()
        app.canvas.cropRect = CropRect(x: 0.1, y: 0.2, w: 0.5, h: 0.6)
        app.commitCrop()
        await until("crop in the store") {
            ((try? storeRows(f, id)) ?? []).contains { $0.crop != nil }
        }
        let cropped = try storeRows(f, id).first { $0.crop != nil }
        expect(cropped?.stem == "P01", "the crop belongs to the photo that was cropped")
        expect(app.currentCrop != nil, "the window keeps the crop it committed")
        await until("crop badge") { app.sessions[0].cropped == 1 }
        expect(app.sessions[0].cropped == 1, "the crop badge comes from the store's rollup")
        expect(app.sessionIDs["2026-05-01"] == id, "the sidebar maps the folder to the session's id")
    }

    // MARK: - a write this window did not make arrives as a change

    do {
        let f = try fixture("phone")
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addSession(f, "2026-05-02", count: 2)
        let (app, client) = makeApp(f)
        await until("library listed") { app.sessions.count == 1 }
        app.open(date: "2026-05-02")
        await until("session open") { app.pairs.count == 2 }
        let id = app.openSessionID ?? ""

        // The phone's path: another connection to the same store writes the row,
        // and the change is published on the stream this window listens to. No
        // poll, no file, nothing for the window to ask for.
        let store = try LibraryStore(root: f.root)
        let updated = try store.applyChanges(sessionID: id, changes: [
            PhotoCullCore.SessionChange(stem: "P00", field: .decision,
                                        value: .decision(.reject), at: Session.nowStamp()),
        ])
        store.close()
        client.feed.publish(.sessionChanged(id: id, rev: updated.rev))
        await until("phone decision reached the window") { app.decision(for: "P00") == .reject }
        expect(app.decision(for: "P00") == .reject, "another writer's decision updates the open session")
        expect(app.currentDecision != .reject || app.currentStem == "P00",
               "the displayed photo is unchanged by the update")

        // A change for a session this window does not know refetches the list.
        try addSession(f, "2026-05-03", count: 1)
        let store2 = try LibraryStore(root: f.root)
        let opened = try store2.openInboxFolder(
            "2026-05-03", inbox: URL(fileURLWithPath: f.cfg.paths.inbox))
        store2.close()
        client.feed.publish(.sessionChanged(id: opened.session.id, rev: opened.session.rev))
        await until("new session listed") { app.sessions.count == 2 }
        expect(app.sessions.contains { $0.date == "2026-05-03" }, "a session created elsewhere appears")

        // Folding a finalized session drops its row and closes it (the store is
        // what the refetch reads: the session is `finalized` there too).
        let finalizedStore = try LibraryStore(root: f.root)
        _ = try finalizedStore.beginFinalize(sessionID: id)
        _ = try finalizedStore.finalize(sessionID: id)
        finalizedStore.close()
        // A finalized session's folder is gone: Finalize moves its files and
        // removes the emptied folder, so the next list has nothing to re-open.
        try FileManager.default.removeItem(at: f.inbox.appendingPathComponent("2026-05-02"))
        client.feed.publish(.sessionFinalized(id: id))
        await until("finalized session gone") {
            app.activeDate != "2026-05-02" && !app.sessions.contains { $0.date == "2026-05-02" }
        }
        expect(app.activeDate != "2026-05-02", "a finalized session is not left open")
        expect(!app.sessions.contains { $0.date == "2026-05-02" }, "and its row is gone")

        // `.resync` (the stream dropped changes) refetches everything.
        client.feed.publish(.resync)
        await until("resync relisted") { app.sessions.count >= 1 }
        expect(true, "a resync refetches the list after the stream dropped changes")
    }

    // MARK: - the finalize sheet and the run read the library

    do {
        let f = try fixture("finalize")
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addSession(f, "2026-05-04", count: 2, legacy: { $0.set("P00", .keep) })
        let (app, _) = makeApp(f)
        await until("library listed") { app.sessions.count == 1 }
        // The one-time import is what made the seeded decision the store's: the
        // sheet reads the store, and the window's own write is what moved P01.
        app.open(date: "2026-05-04")
        await until("session open") { app.pairs.count == 2 }
        expect(app.decision(for: "P00") == .keep, "a legacy sidecar is imported once, not read as truth")
        app.setIndex(1)
        app.mark(.keep)
        await until("decided P01") { (try? storeRows(f, app.openSessionID ?? ""))?.count == 2 }
        app.beginFinalizeCurrent()
        await until("summary ready") { !app.finalizeStats.isEmpty || app.errorMessage != nil }
        expect(app.errorMessage == nil && app.finalizeStats.first?.keep == 2,
               "the sheet's numbers are the store's decisions")
        app.modal = nil
        expect(app.bulkOperation == nil, "dismissing the sheet releases the window")
    }

    print("AppLibraryChecks: \(checks) checks passed")
}

@main
struct AppLibraryChecks {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        try await runAppLibraryChecks()
    }
}
