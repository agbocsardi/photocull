import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import PhotoCullCore
@testable import PhotoCullAppChecks

@MainActor
private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError("CHECK FAILED: \(message)") }
}

@MainActor
private func until(_ reason: String, _ predicate: () -> Bool) async {
    let deadline = Date().addingTimeInterval(20)
    while !predicate() {
        if Date() > deadline { fatalError("Navigation timeout: \(reason)") }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

@MainActor
private func runNavigationChecks() async throws -> Int {
    guard let outputPath = ProcessInfo.processInfo.environment["PC_NAVIGATION_OUT"] else {
        throw NSError(domain: "NavigationChecks", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "PC_NAVIGATION_OUT is required"])
    }
    let outputRoot = URL(fileURLWithPath: outputPath).standardizedFileURL
    let root = outputRoot.appendingPathComponent("synthetic-\(UUID().uuidString)", isDirectory: true)
    guard root.path.hasPrefix(outputRoot.path + "/") else { throw CocoaError(.fileWriteInvalidFileName) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let inbox = root.appendingPathComponent("inbox", isDirectory: true)
    let archive = root.appendingPathComponent("archive", isDirectory: true)
    let dump = root.appendingPathComponent("dump", isDirectory: true)
    try [inbox, archive, dump].forEach {
        try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true)
    }
    let cfg = PCConfig(paths: PathsConfig(inbox: inbox.path, archive: archive.path, dump: dump.path),
                       files: FilesConfig(rawExtensions: ["RAF"], jpgExtensions: ["JPG", "JPEG"]))

    func addSession(_ date: String, count: Int, lastIndex: Int = 0,
                    complete: Bool = false) throws {
        let folder = inbox.appendingPathComponent(date, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for i in 0..<count {
            let url = folder.appendingPathComponent(String(format: "P%02d.JPG", i))
            let color = CGColor(red: CGFloat(i + 1) / CGFloat(count + 1), green: 0.2,
                                blue: date == "20250101" ? 0.8 : 0.1, alpha: 1)
            let context = CGContext(data: nil, width: 12, height: 8, bitsPerComponent: 8,
                                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(color)
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 8))
            let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, context.makeImage()!, nil)
            precondition(CGImageDestinationFinalize(destination))
        }
        let session = Session.fresh()
        session.lastIndex = lastIndex
        if count > 0 {
            for i in 0..<count {
                let stem = String(format: "P%02d", i)
                session.setCrop(stem, CropRect(x: 0.1, y: 0.2, w: 0.5, h: 0.6))
                session.setTilt(stem, 2.5)
                session.setQuarter(stem, 1)
                if complete { session.set(stem, .keep) }
            }
        }
        try session.save(folder: folder)
    }

    try addSession("20240101", count: 3, lastIndex: 0)
    try addSession("20250101", count: 2, lastIndex: 1, complete: true)
    try addSession("20260101", count: 1)
    try addSession("20270101", count: 0)

    // The cursor is remembered per library root and folder, so this run's fresh
    // temporary root starts with none: no earlier run can decide where it opens.
    let app = AppState(cfg: cfg, makeClient: TestLibraryClient.factory(),
                       initializeAppearance: false, openInitialSession: false)
    var checks = 0
    func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        check(value(), message); checks += 1
    }

    let canvas = CanvasState()
    let viewport = CGSize(width: 800, height: 600)
    let portrait = CGSize(width: 400, height: 600)
    canvas.toggleDetail(at: CGPoint(x: 290, y: 120), container: viewport, fitted: portrait)
    expect(canvas.zoom == 2 && canvas.pan == CGSize(width: 0, height: 180),
           "detail zoom follows the click without exposing blank margins")
    canvas.move(to: CGSize(width: 90, height: -800), container: viewport, fitted: portrait)
    expect(canvas.pan == CGSize(width: 0, height: -300), "drag stops at the image edges")
    canvas.toggleDetail(at: .zero, container: viewport, fitted: portrait)
    expect(canvas.zoom == 1 && canvas.pan == .zero, "another double click returns to fit")

    await until("library listed") { app.sessions.count == 4 }
    app.open(date: "20240101")
    await until("A open") { app.pairs.count == 3 }
    app.setIndex(2)
    app.open(date: "20250101")
    await until("B open") { app.activeDate == "20250101" && app.pairs.count == 2 }
    // The cursor is a UI preference, not culling state: the store has no column
    // for it, so it is remembered per session and a legacy sidecar's `last_index`
    // is not imported (the sidecar is not a source any more).
    expect(app.index == 0, "a session with no remembered cursor opens at the first photo")
    app.setIndex(1)
    expect(app.focusedPane == .sessions, "opening preserves sidebar focus")

    app.open(date: "20240101")
    await until("A open again") { app.activeDate == "20240101" && app.pairs.count == 3 }
    expect(app.index == 2, "A→B→A restores the cursor the owner left")
    expect(app.currentCrop != nil, "the store's crop survives session switching")
    expect(app.currentQuarterTurns == 1, "the store's rotation survives session switching")
    expect(app.currentTilt == 2.5, "the store's tilt survives session switching")
    expect(app.decision(for: "P00") == .undecided,
           "a legacy decision of another session does not leak into this one")
    app.setIndex(1)
    app.open(date: "20250101")
    await until("B reopened") { app.activeDate == "20250101" && app.pairs.count == 2 }
    app.open(date: "20240101")
    await until("A reopened at the cursor") { app.activeDate == "20240101" && app.pairs.count == 3 }
    expect(app.index == 1, "a same-session reopen shows the position the owner left")

    app.filter = .active
    app.cursorDate = "20260101"
    app.moveCursor(.next)
    await until("stepped to A") { app.activeDate == "20240101" }
    expect(app.cursorDate == "20240101" && app.activeDate == "20240101",
           "filtered stepping skips completed sessions")
    app.moveCursor(.next)
    expect(app.activeDate == "20240101", "navigation boundary is a no-op")
    app.open(date: "20270101")
    await until("empty session open") { app.activeDate == "20270101" }
    app.nav(.next)
    app.nav(.prev)
    expect(app.pairs.isEmpty && app.activeDate == "20270101", "empty session navigation remains safe")

    // Switching sessions writes nothing: every decision already went to the
    // store, so no sidecar exists to fail and no incoming session can be hurt.
    let aFolder = inbox.appendingPathComponent("20240101", isDirectory: true)
    let bFolder = inbox.appendingPathComponent("20250101", isDirectory: true)
    let bSidecar = bFolder.appendingPathComponent(Session.fileName)
    let bBytesBefore = try Data(contentsOf: bSidecar)
    app.open(date: "20240101")
    await until("A open") { app.activeDate == "20240101" && app.pairs.count == 3 }
    app.setIndex(1)
    app.open(date: "20250101")
    await until("B open") { app.activeDate == "20250101" && app.pairs.count == 2 }
    expect(app.errorMessage == nil, "a session switch cannot fail on a save")
    let bBytesAfter = try Data(contentsOf: bSidecar)
    expect(bBytesAfter == bBytesBefore, "a session switch never writes another session's sidecar")

    // A folder the owner removed disappears from the list, and with it the open
    // session: the store has nothing left to show.
    app.open(date: "20240101")
    await until("A open") { app.activeDate == "20240101" && app.pairs.count == 3 }
    app.setIndex(2)
    try FileManager.default.removeItem(at: aFolder)
    app.reloadLibrary()
    await until("removed session gone") { app.activeDate == nil }
    expect(app.activeDate == nil && app.pairs.isEmpty, "reload removal clears active session state")
    expect(app.imageLoader.current == nil && !app.imageLoader.isLoading,
           "reload removal clears old image and pending load")

    let urlA = URL(fileURLWithPath: "/synthetic/A/P01.JPG")
    let urlB = URL(fileURLWithPath: "/synthetic/B/P01.JPG")
    let initial = FilmstripScrollTarget(date: "20240101", url: urlA, index: 1, openEpoch: 1)
    let sameIndexOtherSession = FilmstripScrollTarget(date: "20250101", url: urlB, index: 1, openEpoch: 2)
    let nextPhoto = FilmstripScrollTarget(date: "20240101", url: URL(fileURLWithPath: "/synthetic/A/P02.JPG"),
                                          index: 2, openEpoch: 1)
    let reopened = FilmstripScrollTarget(date: "20240101", url: urlA, index: 1, openEpoch: 2)
    expect(initial.behavior(from: nil) == .snap, "initial nonzero target snaps into position")
    expect(sameIndexOtherSession.behavior(from: initial) == .snap,
           "same-index cross-session target snaps")
    expect(initial != sameIndexOtherSession, "different session URLs are distinct scroll targets")
    expect(nextPhoto.behavior(from: initial) == .animate,
           "same-session photo navigation animates after edit revisions")
    expect(reopened.behavior(from: initial) == .snap, "same-session reopen recenters without traversal")
    return checks
}

@main
struct NavigationChecks {
    @MainActor static func main() async throws {
        let count = try await runNavigationChecks()
        print("Navigation checks: \(count) passed")
    }
}
