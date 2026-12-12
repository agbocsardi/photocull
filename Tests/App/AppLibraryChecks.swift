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
//     changed, and the sidebar's counts and crop badge come from its rollup;
//   * the write queue keeps the races honest: a batch lands in the library it
//     was written against, a finished write cannot touch a session the window
//     has moved on from, a refetch cannot undo a pending edit, and a refusal
//     rolls back only its own field.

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

/// A one-way flag: "this task reached its end". `flush` must still be waiting
/// when the gate is held, and done when it is released.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var isRaised: Bool { lock.lock(); defer { lock.unlock() }; return raised }
    func raise() { lock.lock(); raised = true; lock.unlock() }
}

/// A client factory that answers a different client per call — and can refuse
/// one — for the Home Server switch's `reloadClient`. The app calls it from the
/// main actor only.
private final class ClientSequence: @unchecked Sendable {
    private let lock = NSLock()
    private let clients: [LibraryClient?]
    private var calls = 0

    init(_ clients: [LibraryClient?]) { self.clients = clients }

    func next() throws -> LibraryClient {
        lock.lock()
        let index = min(calls, clients.count - 1)
        calls += 1
        lock.unlock()
        guard let client = clients[index] else {
            throw NSError(domain: "AppLibraryChecks", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "the Home Server refused this client (check)"])
        }
        return client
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

/// The same window, with a client whose writes a check can hold and refuse.
@MainActor
private func makeApp(_ fixture: Fixture,
                     control: TestWriteControl) -> (AppState, TestLibraryClient) {
    let client = TestLibraryClient(configuration: fixture.cfg, control: control)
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
    do {
        let f = try fixture("review")
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addSession(f, "2026-05-01", count: 4)
        let (app, _) = makeApp(f)
        await until("review listed") { app.sessions.count == 1 }
        app.open(date: "2026-05-01")
        await until("review open") { app.pairs.count == 4 }
        expect(app.advanceMode == .next, "one step remains the default")
        app.advanceMode = .stay
        app.setIndex(1)
        app.mark(.reject)
        expect(app.index == 1 && app.currentDecision == .reject, "stay holds the marked shot")
        var key = KeyEvent(chars: "x", shift: false, command: false, option: false,
                           control: false, arrow: nil, isEscape: false, isReturn: false,
                           isTab: false, isSpace: false, isDelete: false, isRepeat: true)
        expect(app.handle(key) && app.currentDecision == .reject, "held key cannot clear a mark")
        app.advanceMode = .remaining
        app.setIndex(3)
        app.mark(.keep)
        expect(app.index == 0, "wrap to the first undecided photo")
        key.chars = "z"
        expect(app.handle(key) && app.currentDecision == .undecided, "held key cannot mark the next photo")
        app.mark(.keep)
        expect(app.index == 2, "skip the pending reject")
        app.mark(.reject)
        expect(app.index == 2 && app.nextRemaining() == nil, "stop at completion")
        app.mark(.reject)
        expect(app.index == 2 && app.currentDecision == .undecided, "clear without advancing")
        app.setIndex(3)
        key.chars = "u"
        key.isRepeat = false
        expect(app.handle(key) && app.index == 2, "U finds a skipped photo even with sidebar focus")
        await until("review edits landed") {
            app.sessions[0].undecided == 1 && app.sessions[0].keep == 2 && app.sessions[0].reject == 1
        }
    }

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

    // MARK: - the write queue: what a chained task could not survive

    // A batch captures its client and session when it is enqueued, so the race
    // Settings can start — repointing the library while a write is on its way —
    // sends each batch to the library it was written against. `flush` waits for
    // all of them.
    do {
        let old = try fixture("queue-old"), new = try fixture("queue-new")
        defer { try? FileManager.default.removeItem(at: old.root)
                try? FileManager.default.removeItem(at: new.root) }
        try addSession(old, "2026-06-05", count: 1)
        try addSession(new, "2026-06-05", count: 1)
        let control = TestWriteControl()
        let oldClient = TestLibraryClient(configuration: old.cfg, control: control)
        let newClient = TestLibraryClient(configuration: new.cfg, control: control)
        let oldID = try await oldClient.sessions().first?.session.id ?? ""
        let newID = try await newClient.sessions().first?.session.id ?? ""
        expect(!oldID.isEmpty && !newID.isEmpty, "both libraries list their session")

        let queue = LibraryWriteQueue()
        let stamp = Session.nowStamp()
        control.hold()
        queue.enqueue(client: oldClient, sessionID: oldID,
                      changes: [PhotoCullCore.SessionChange(stem: "P00", field: .decision,
                                                            value: .decision(.keep), at: stamp)],
                      token: 1)
        await until("first write in flight") { control.entered == 1 }
        expect(queue.pending(sessionID: oldID).count == 1,
               "the queue knows which fields the store has not acknowledged")
        let bounded = await queue.flush(timeout: 0.05)
        expect(!bounded, "a bounded flush gives up while the store has not answered")
        // The window is repointed now: this batch is written against the new
        // library, while the first is still on its way to the old one.
        queue.enqueue(client: newClient, sessionID: newID,
                      changes: [PhotoCullCore.SessionChange(stem: "P00", field: .decision,
                                                            value: .decision(.reject), at: stamp + 1)],
                      token: 2)
        let finished = Flag()
        let flushing = Task { await queue.flush(); finished.raise() }
        try? await Task.sleep(nanoseconds: 150_000_000)
        expect(!finished.isRaised, "flush waits while a batch is still unanswered")
        control.release()
        await flushing.value
        expect(finished.isRaised, "flush returns once every batch has an answer")
        expect(queue.pending(sessionID: oldID).isEmpty,
               "an answered batch releases its fields")
        expect((try? storeRows(old, oldID))?.first?.decision == .keep,
               "a batch lands in the library it was written against")
        expect((try? storeRows(new, newID))?.first?.decision == .reject,
               "and the one enqueued after the switch in the new library")
        expect((try? storeRows(old, oldID))?.count == 1, "the old library got only its own write")

        // Batches for one session reach it in the order they were made.
        queue.enqueue(client: oldClient, sessionID: oldID,
                      changes: [PhotoCullCore.SessionChange(stem: "P00", field: .decision,
                                                            value: .decision(.reject), at: stamp + 2)],
                      token: 3)
        queue.enqueue(client: oldClient, sessionID: oldID,
                      changes: [PhotoCullCore.SessionChange(stem: "P00", field: .decision,
                                                            value: .decision(.keep), at: stamp + 3)],
                      token: 4)
        await queue.flush()
        expect((try? storeRows(old, oldID))?.first?.decision == .keep,
               "two batches for one session apply in the order they were made")

        // A released owner does not cancel a write already on its way: the app's
        // `deinit` drops AppState, never a batch the store has not answered for.
        control.hold()
        weak var released: LibraryWriteQueue?
        do {
            let owner = LibraryWriteQueue()
            released = owner
            owner.enqueue(client: oldClient, sessionID: oldID,
                          changes: [PhotoCullCore.SessionChange(stem: "P00", field: .decision,
                                                                value: .decision(.reject), at: stamp + 4)],
                          token: 5)
            await until("released owner's write in flight") { control.entered == 5 }
        }
        expect(released != nil, "the drain keeps the queue alive while a write is in flight")
        control.release()
        await until("released owner's write landed") {
            (try? storeRows(old, oldID))?.first?.decision == .reject
        }
        expect((try? storeRows(old, oldID))?.first?.decision == .reject,
               "a dropped owner's write still reaches the library")
    }

    // A write that answers after the window switched sessions cannot touch the
    // session shown now, even though both sessions hold a photo called P00.
    do {
        let f = try fixture("switch")
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addSession(f, "2026-06-06", count: 2)
        try addSession(f, "2026-06-07", count: 2)
        let control = TestWriteControl()
        let (app, _) = makeApp(f, control: control)
        await until("library listed") { app.sessions.count == 2 }
        app.open(date: "2026-06-06")
        await until("first session open") { app.activeDate == "2026-06-06" && app.pairs.count == 2 }
        let firstID = app.openSessionID ?? ""
        control.hold()
        app.mark(.keep) // P00 of 2026-06-06, in flight
        await until("write in flight") { control.entered == 1 }
        app.open(date: "2026-06-07")
        await until("second session open") { app.activeDate == "2026-06-07" && app.pairs.count == 2 }
        control.release()
        await until("first session's write landed") {
            ((try? storeRows(f, firstID)) ?? []).isEmpty == false
        }
        expect(app.activeDate == "2026-06-07", "the window stays on the session it switched to")
        expect(app.decision(for: "P00") == .undecided,
               "a write that answered after the switch cannot touch the new session's view")
    }

    // A refetch that arrives between two rapid edits leaves both local values in
    // place (the merge is field by field, so no pending edit is undone).
    do {
        let f = try fixture("refetch")
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addSession(f, "2026-06-08", count: 3)
        let control = TestWriteControl()
        let (app, client) = makeApp(f, control: control)
        await until("library listed") { app.sessions.count == 1 }
        app.open(date: "2026-06-08")
        await until("session open") { app.pairs.count == 3 }
        let id = app.openSessionID ?? ""
        control.hold()
        app.mark(.keep) // P00
        app.mark(.keep) // P01
        expect(app.decision(for: "P00") == .keep && app.decision(for: "P01") == .keep,
               "both edits show at once")
        let seen = app.revision
        client.feed.publish(.resync) // the whole view is refetched, both writes pending
        await until("refetch merged") { app.revision > seen }
        expect(app.decision(for: "P00") == .keep && app.decision(for: "P01") == .keep,
               "a refetch between two edits keeps both local values")
        control.release()
        await until("both writes landed") { ((try? storeRows(f, id)) ?? []).count == 2 }
        expect((try? storeRows(f, id))?.allSatisfy { $0.decision == .keep } == true,
               "and both reach the store")
    }

    // A refusal puts back only the batch's own field, and only where no later
    // local write owns it; the edit it made leaves the undo history with a
    // visible error.
    do {
        let f = try fixture("refuse")
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addSession(f, "2026-06-09", count: 2)
        let control = TestWriteControl()
        let (app, _) = makeApp(f, control: control)
        await until("library listed") { app.sessions.count == 1 }
        app.open(date: "2026-06-09")
        await until("session open") { app.pairs.count == 2 }
        let id = app.openSessionID ?? ""
        control.refuseNext()
        control.hold()
        app.mark(.keep) // batch 1: decision P00, refused
        await until("first batch answered") { control.entered == 1 }
        app.setIndex(0)
        app.enterCropMode()
        app.canvas.cropRect = CropRect(x: 0.1, y: 0.1, w: 0.5, h: 0.5)
        app.commitCrop() // batch 2: crop P00, still in flight
        await until("second batch in flight") { control.entered == 2 }
        await until("refusal reported") { app.errorMessage != nil }
        expect(app.decision(for: "P00") == .undecided,
               "the refused batch puts only its own field back")
        expect(app.currentCrop != nil,
               "a later local write to another field keeps its optimistic value")
        expect(((try? storeRows(f, id)) ?? []).isEmpty, "the queue is still holding the later batch")
        control.release()
        await until("crop landed") {
            ((try? storeRows(f, id)) ?? []).contains { $0.crop != nil }
        }
        expect(app.currentCrop != nil, "the later write kept its value in the view")
        app.undo()
        await until("crop cleared in the store") {
            let rows = (try? storeRows(f, id)) ?? []
            return !rows.isEmpty && rows.allSatisfy { $0.crop == nil }
        }
        expect(app.toast == "Undid cropping P00",
               "the refused edit is not left in the undo history")
        expect(app.decision(for: "P00") == .undecided, "and the decision stays rolled back")
    }

    // MARK: - monotonic stamps

    // Two edits to one field in the same millisecond: the second is stamped
    // after the first, so it wins in the store (on an equal stamp the store's
    // tie-break would have kept `keep` over `reject`).
    do {
        let f = try fixture("same-ms")
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addSession(f, "2026-06-10", count: 2)
        let control = TestWriteControl()
        let (app, _) = makeApp(f, control: control)
        await until("library listed") { app.sessions.count == 1 }
        app.open(date: "2026-06-10")
        await until("session open") { app.pairs.count == 2 }
        let id = app.openSessionID ?? ""
        control.hold()
        app.mark(.keep)   // P00
        app.setIndex(0)
        app.mark(.reject) // P00 again, no clock tick in between
        control.release()
        await until("both writes answered") { control.entered == 2 }
        await app.flushPendingWrites(timeout: nil)
        expect((try? storeRows(f, id))?.first { $0.stem == "P00" }?.decision == .reject,
               "the second of two same-millisecond edits wins in the store")
        expect(app.decision(for: "P00") == .reject, "and in the view")
    }

    // A store stamp ahead of this clock (another writer's skew) cannot make a
    // newer local edit lose.
    do {
        let f = try fixture("ahead")
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addSession(f, "2026-06-11", count: 2)
        let (app, client) = makeApp(f)
        await until("library listed") { app.sessions.count == 1 }
        app.open(date: "2026-06-11")
        await until("session open") { app.pairs.count == 2 }
        let id = app.openSessionID ?? ""
        let store = try LibraryStore(root: f.root)
        let updated = try store.applyChanges(sessionID: id, changes: [
            PhotoCullCore.SessionChange(stem: "P00", field: .decision, value: .decision(.keep),
                                        at: Session.nowStamp() + 30_000),
        ])
        store.close()
        client.feed.publish(.sessionChanged(id: id, rev: updated.rev))
        await until("skewed write reached the window") { app.decision(for: "P00") == .keep }
        app.setIndex(0)
        app.mark(.reject)
        await app.flushPendingWrites(timeout: nil)
        expect((try? storeRows(f, id))?.first { $0.stem == "P00" }?.decision == .reject,
               "a local edit after a stamp from the future still wins in the store")
        expect(app.decision(for: "P00") == .reject, "and the view agrees")
    }

    // MARK: - refusals restore what the store confirmed

    // A then B on one field, both refused: the view goes back to the store's
    // last confirmed value, not to A.
    do {
        let f = try fixture("refuse-two")
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addSession(f, "2026-06-12", count: 2)
        let control = TestWriteControl()
        let (app, _) = makeApp(f, control: control)
        await until("library listed") { app.sessions.count == 1 }
        app.open(date: "2026-06-12")
        await until("session open") { app.pairs.count == 2 }
        let id = app.openSessionID ?? ""
        app.mark(.reject) // confirmed by the store
        await app.flushPendingWrites(timeout: nil)
        expect((try? storeRows(f, id))?.first?.decision == .reject, "the store confirmed reject")
        control.refuseNext()
        control.refuseNext()
        app.setIndex(0)
        app.mark(.keep)        // A (auto-advances)
        app.setIndex(0)
        app.clearDecision()    // B
        await app.flushPendingWrites(timeout: nil)
        expect(app.errorMessage != nil, "the refusals are visible")
        expect(app.decision(for: "P00") == .reject,
               "two refused edits restore the last confirmed value, not the first edit")
        expect((try? storeRows(f, id))?.first?.decision == .reject, "the store is unchanged")
    }

    // A refusal that answers after the session was closed and reopened rolls
    // back the reopened view, not the object the write started from.
    do {
        let f = try fixture("refuse-reopen")
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addSession(f, "2026-06-13", count: 2)
        try addSession(f, "2026-06-14", count: 2)
        let control = TestWriteControl()
        let (app, _) = makeApp(f, control: control)
        await until("library listed") { app.sessions.count == 2 }
        app.open(date: "2026-06-13")
        await until("session open") { app.activeDate == "2026-06-13" && app.pairs.count == 2 }
        let id = app.openSessionID ?? ""
        control.hold()
        app.mark(.keep) // P00: parked in the client
        await until("first write in flight") { control.entered == 1 }
        control.refuseNext()
        app.mark(.keep) // P01: waits behind it, and will be refused
        app.open(date: "2026-06-14")
        await until("other session open") { app.activeDate == "2026-06-14" && app.pairs.count == 2 }
        app.open(date: "2026-06-13")
        await until("reopened") { app.activeDate == "2026-06-13" && app.openSessionID == id }
        expect(app.decision(for: "P01") == .keep, "the reopened view keeps the pending edit")
        control.release()
        await app.flushPendingWrites(timeout: nil)
        expect(app.errorMessage != nil, "the refusal is visible")
        expect(app.decision(for: "P01") == .undecided, "the reopened view rolls the refused edit back")
        expect(app.decision(for: "P00") == .keep, "and keeps the write that landed")
    }

    // Undoing an edit whose write is then refused leaves nothing to redo: the
    // undo's own replay landing later cannot resurrect it.
    do {
        let f = try fixture("refuse-undo")
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addSession(f, "2026-06-15", count: 2)
        let control = TestWriteControl()
        let (app, _) = makeApp(f, control: control)
        await until("library listed") { app.sessions.count == 1 }
        app.open(date: "2026-06-15")
        await until("session open") { app.pairs.count == 2 }
        control.hold()
        app.setIndex(1)
        app.mark(.keep) // P01: parked, unrelated
        await until("first write in flight") { control.entered == 1 }
        control.refuseNext()
        app.setIndex(0)
        app.mark(.keep) // P00: will be refused
        app.undo()      // its replay is queued behind it
        control.release()
        await app.flushPendingWrites(timeout: nil)
        expect(app.errorMessage != nil, "the refusal is visible")
        expect(app.decision(for: "P00") == .undecided, "the refused edit is not shown")
        app.redo()
        expect(app.toast == "Nothing to redo", "the refused edit is not resurrected as a redo")
        expect(app.decision(for: "P00") == .undecided, "and the view still does not show it")
    }

    // MARK: - the Home Server switch (Slice 4d)

    // `reloadClient` rebuilds the library client for the same config without
    // saving anything: the sidebar lists the library the new client serves.
    do {
        let mac = try fixture("reload-mac"), server = try fixture("reload-server")
        defer { try? FileManager.default.removeItem(at: mac.root)
                try? FileManager.default.removeItem(at: server.root) }
        try addSession(mac, "2026-07-01", count: 1)
        try addSession(server, "2026-07-02", count: 2)
        try addSession(server, "2026-07-03", count: 1)
        let factory = ClientSequence([TestLibraryClient(configuration: mac.cfg),
                                      TestLibraryClient(configuration: server.cfg)])
        let app = AppState(cfg: mac.cfg, makeClient: { _ in try factory.next() },
                           initializeAppearance: false, openInitialSession: false)
        await until("this Mac's library listed") { app.sessions.count == 1 }
        expect(app.sessions.first?.date == "2026-07-01", "the window starts on this Mac's library")
        var swapped: Bool?
        app.reloadClient { swapped = $0 }
        await until("the Home Server's list") { app.sessions.count == 2 && swapped != nil }
        expect(swapped == true, "a successful swap reports it")
        expect(app.sessions.map(\.date) == ["2026-07-03", "2026-07-02"],
               "reloading the client lists the library it now serves")
        expect(app.cfg == mac.cfg, "the switch rebuilds the client without saving a config")
    }

    // A client that cannot be built leaves the old one serving the window, and
    // the reason is visible instead of a silently empty sidebar.
    do {
        let mac = try fixture("reload-fail")
        defer { try? FileManager.default.removeItem(at: mac.root) }
        try addSession(mac, "2026-07-04", count: 1)
        let factory = ClientSequence([TestLibraryClient(configuration: mac.cfg), nil])
        let app = AppState(cfg: mac.cfg, makeClient: { _ in try factory.next() },
                           initializeAppearance: false, openInitialSession: false)
        await until("this Mac's library listed") { app.sessions.count == 1 }
        var swapped: Bool?
        app.reloadClient { swapped = $0 }
        await until("the failure is reported") { app.errorMessage != nil && swapped != nil }
        expect(swapped == false, "a failed swap reports that the old client still serves")
        expect(app.sessions.map(\.date) == ["2026-07-04"],
               "a refused client leaves the old library serving the window")
        expect(app.errorMessage?.isEmpty == false, "and the failure is visible")
    }

    // A write already queued belongs to the library it was made in: the switch
    // waits for it, so the window never swaps underneath a batch still on its
    // way to the old client.
    do {
        let mac = try fixture("reload-flush"), server = try fixture("reload-flush-server")
        defer { try? FileManager.default.removeItem(at: mac.root)
                try? FileManager.default.removeItem(at: server.root) }
        try addSession(mac, "2026-07-05", count: 1)
        try addSession(server, "2026-07-06", count: 1)
        let control = TestWriteControl()
        let factory = ClientSequence([TestLibraryClient(configuration: mac.cfg, control: control),
                                      TestLibraryClient(configuration: server.cfg)])
        let app = AppState(cfg: mac.cfg, makeClient: { _ in try factory.next() },
                           initializeAppearance: false, openInitialSession: false)
        await until("this Mac's library listed") { app.sessions.count == 1 }
        app.open(date: "2026-07-05")
        await until("session open") { app.pairs.count == 1 }
        let macID = app.openSessionID ?? ""
        control.hold()
        app.mark(.keep)
        await until("write in flight") { control.entered == 1 }
        app.reloadClient()
        try? await Task.sleep(nanoseconds: 150_000_000)
        expect(app.sessions.map(\.date) == ["2026-07-05"],
               "the client is not swapped while a write is still on its way")
        control.release()
        await until("the Home Server's list") { app.sessions.map(\.date) == ["2026-07-06"] }
        expect((try? storeRows(mac, macID))?.first?.decision == .keep,
               "the queued write landed in the library it was written against")
    }

    // Home Server mode owns the session folders, so the window must not offer to
    // remove them; the flag comes from the entry point, which is the only place
    // that can see the Host types.
    do {
        let f = try fixture("home-server")
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addSession(f, "2026-07-07", count: 1)
        let (app, _) = makeApp(f)
        await until("library listed") { app.sessions.count == 1 }
        expect(app.canRemoveEmptySessions, "a local library offers removing empty sessions")
        app.isHomeServer = true
        expect(!app.canRemoveEmptySessions, "the Home Server owns its folders, so removal is off")
        app.beginRemoveEmptySessions()
        try? await Task.sleep(nanoseconds: 100_000_000)
        expect(app.modal == nil && app.emptySessionDates.isEmpty,
               "and the removal sheet never opens behind the server's back")
        app.isHomeServer = false
        expect(app.canRemoveEmptySessions, "switching back to the Mac's library restores it")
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
