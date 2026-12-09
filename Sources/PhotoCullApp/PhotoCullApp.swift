import SwiftUI
import AppKit
import PhotoCullCore
import PhotoCullHost
import PhotoCullImmich

@main
enum PhotoCullMain {
    @MainActor static func main() {
        let args = CommandLine.arguments
        do {
            StartupConfiguration.current = try StartupConfiguration.resolve(
                arguments: Array(args.dropFirst()), bundleIdentifier: Bundle.main.bundleIdentifier)
        } catch {
            FileHandle.standardError.write(Data("PhotoCull: \(error.localizedDescription)\n".utf8))
            exit(2)
        }
        // Data-safety gate, decided once, before any config is loaded or
        // AppState exists. Fixture mode (resolved above) takes precedence;
        // otherwise REAL is only the installed /Applications (or
        // ~/Applications) bundle - every other executable is DEV and can
        // never reach the real library or real config.
        LibraryMode.current = StartupConfiguration.current.isFixture
            ? .fixture
            : LibraryMode.detect(bundleIdentifier: Bundle.main.bundleIdentifier,
                                  bundlePath: Bundle.main.bundleURL.path)
        if args.contains("--repair-pairs") {
            exit(HeadlessCheck.repairPairs(apply: args.contains("--apply")))
        }
        if args.contains("--check") {
            exit(HeadlessCheck.run())
        }
        PhotoCullApp.main()
    }
}

struct PhotoCullApp: App {
    @StateObject private var app: AppState
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    /// One-time wiring lives here, not in `body`: SwiftUI may evaluate `body`
    /// any number of times, and side effects there run on every pass.
    init() {
        // One library client per config, on the bus the phone server serves, so
        // a phone edit reaches this window as an event (docs/SLICE-3-PLAN.md,
        // Wiring). The client is a Host type; the entry point is the only file
        // that may name it.
        let state = StartupConfiguration.current.makeAppState { cfg in
            try LocalLibraryClient(
                cfg: cfg, server: RemoteCullWiring.server, mode: LibraryMode.current,
                immichConfigured: { RemoteCullWiring.immichUploaderRunning },
                log: { message in RemoteCullWiring.log(message) })
        }
        _app = StateObject(wrappedValue: state)
        AppDelegate.operationState = state
        RemoteCullWiring.installOnce(app: state)
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView()
                .environmentObject(app)
                .environmentObject(app.imageLoader)
                .environmentObject(app.canvas)
                .frame(minWidth: 940, minHeight: 620)
        }
        .defaultSize(width: 1400, height: 880)
        // Unified toolbar: the app title and actions live in the real title bar,
        // so the traffic lights and the drag zone behave natively.
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .sidebar) {
                Button("Show Info Inspector") { app.toggleInspector() }
                    .keyboardShortcut("i", modifiers: .command)
            }
            CommandMenu("Cull") {
                Button("Ingest from SD Card…") { app.beginIngest() }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                Button("Finalize Current Session…") { app.beginFinalizeCurrent() }
                    .keyboardShortcut("f", modifiers: .command)
                    .disabled(app.activeDate == nil)
                Button("Finalize Selected Sessions…") { app.beginGlobalFinalize() }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                    .disabled(app.sessions.isEmpty)
                Divider()
                Button("Crop Current Photo") { app.enterCropMode() }
                    .keyboardShortcut("k", modifiers: .command)
                    .disabled(app.currentPair == nil)
                Button("Open in Preview") { app.openInPreview() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .disabled(app.currentPair == nil)
                Button("Reveal in Finder") { app.revealInFinder() }
                    .disabled(app.currentPair == nil)
                Divider()
                Button("Reload Inbox") { app.reloadLibrary() }
                    .keyboardShortcut("r", modifiers: .command)
                Button("Check RAW Pairing") { app.checkPairing() }
                    .disabled(app.sessions.isEmpty)
                Button("Re-pair RAW Files…") { app.repairPairingInteractive() }
                    .disabled(app.sessions.isEmpty)
                Button("Remove Empty Sessions…") { app.beginRemoveEmptySessions() }
                    .disabled(!app.canRemoveEmptySessions || !app.sessions.contains { $0.total == 0 })
                    .help("Remove finalized session folders that hold only their sidecar")
            }
            // The standard “PhotoCull Help” search item is replaced by the
            // app's own guide — the Controls sheet already answers “which key?”.
            CommandGroup(replacing: .help) {
                Button("PhotoCull Getting Started") { app.modal = .guide }
                    .help("What PhotoCull is, the workflow, and where files live")
            }
        }

        // The real macOS settings window (⌘,): Folders / Files / Finalize /
        // General tabs, edited as a draft and applied through updateConfig.
        Settings {
            SettingsRoot()
                .environmentObject(app)
        }

        // Its ordinary menu contains a direct Finder action; do not insert it in fixture mode.
        MenuBarExtra(isInserted: .constant(!app.fixtureMode)) {
            MenuBarView()
                .environmentObject(app)
        } label: {
            // A single image is reliable in MenuBarExtra's status-item renderer.
            Image(nsImage: Self.menuBarIcon)
        }
        .menuBarExtraStyle(.window)
    }

    private static let menuBarIcon: NSImage = {
        let bundled = Bundle.main.url(forResource: "PhotoCullMenuBar", withExtension: "png")
        let development = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("resources/PhotoCullMenuBar.png")
        if let icon = bundled.flatMap({ NSImage(contentsOf: $0) })
            ?? NSImage(contentsOf: development) {
            // A transparent, monochrome 36px image displayed at 18pt.
            // Template tint follows the system's light or dark menu bar.
            icon.size = NSSize(width: 18, height: 18)
            icon.isTemplate = true
            return icon
        }
        return NSImage(systemSymbolName: "camera.aperture", accessibilityDescription: "PhotoCull")!
    }()
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set once by `PhotoCullApp.init`, before the delegate adaptor exists.
    static weak var operationState: AppState?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard Self.operationState?.prepareForTermination() != false else { return .terminateCancel }
        // A decision already sent must reach the library before the process goes
        // away: the quit is delayed (bounded by the queue's own timeout), never
        // silently dropped. The phone API's loopback listener is released in the
        // same breath.
        Task { @MainActor in
            // Saves still outstanding after the wait are the owner's call:
            // quitting now loses them, so ask instead of dropping them silently.
            if await Self.operationState?.flushPendingWrites() == false,
               !Self.confirmQuitWithPendingSaves() {
                NSApp.reply(toApplicationShouldTerminate: false)
                return
            }
            if RemoteCullWiring.installed { await RemoteCullWiring.shutdown() }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        KeyMonitor.shared.start()
        if !StartupConfiguration.current.isFixture {
            Snapshot.applyRequestedAppearance()
            Snapshot.scheduleIfRequested()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Asked when decisions are still being saved after the quit waited 5 s.
    /// "Keep Waiting" returns to the app (the saves carry on); "Quit Anyway"
    /// quits and loses them.
    @MainActor
    private static func confirmQuitWithPendingSaves() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Some decisions haven't been saved yet"
        alert.informativeText = "PhotoCull is still saving your latest edits to the library. "
            + "If you quit now, they will be lost."
        alert.addButton(withTitle: "Keep Waiting")
        alert.addButton(withTitle: "Quit Anyway")
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Cull from phone holds an idle-sleep assertion; drop it before the process goes away.
    func applicationWillTerminate(_ notification: Notification) {
        RemoteCull.releaseIdleSleep()
    }
}

/// Brings the embedded HTTP API up behind the "Cull from phone" panel.
///
/// Lives in the entry-point file on purpose: the headless check harnesses
/// compile every other app source without PhotoCullHost, so the app module
/// proper (AppState, RemoteCull, …) stays free of the server dependency.
@MainActor
enum RemoteCullWiring {
    /// The listener lives for the process; only the panel's hooks reach it. Its
    /// bus is the process's one bus: the Mac's library client subscribes to the
    /// same one, so a phone edit is an event in the Mac window instead of a 1 s
    /// sidecar poll and a Mac edit is already on the phone's stream
    /// (docs/ARCHITECTURE.md §3.1, §4.1).
    static let server = CullServerHost()
    /// The app's current, mode-gated config — the server's only library.
    private static var config: PCConfig?
    private(set) static var installed = false

    /// Called once from `PhotoCullApp.init`; starts serving again if the
    /// owner left "Cull from phone" on.
    static func installOnce(app: AppState) {
        guard !installed, !app.fixtureMode, Snapshot.requestedPath == nil else { return }
        installed = true
        config = app.cfg
        ServerSync.shared.install(cfg: app.cfg) { cfg, server, token, mode, progress in
            try await SyncClient(server: server, token: token, mode: mode).run(cfg: cfg, progress: progress)
        }
        // After ServerSync, so a configured home server is known before any
        // queued Immich retry can run at launch. The entry point owns the
        // client, like the phone server itself, so the app shell stays free of
        // the Immich module.
        ImmichUploads.shared.install(cfg: app.cfg) { origin, key in
            let client = ImmichClient(baseURL: origin, apiKey: key)
            return ImmichSender(
                ping: { try await client.ping() },
                upload: { item in
                    try await client.upload(fileAt: item.file,
                                            deviceAssetId: item.deviceAssetId,
                                            fileCreatedAt: item.createdAt,
                                            fileModifiedAt: item.modifiedAt,
                                            filename: item.filename)
                })
        }
        // §5: the Mac's one Immich uploader for this library root. Finalize
        // stages the keeper rows and commits them `pending`; this drains them,
        // and nothing here is derived from the archive after the fact.
        MacImmich.update(libraryRoot: LibraryMode.uploaderRoot(forInbox: app.cfg.paths.inbox),
                         target: ImmichUploads.shared.target,
                         server: server)
        app.immichDidQueue = { MacImmich.kick() }
        ImmichUploads.shared.targetDidChange = {
            MacImmich.update(
                libraryRoot: config.map { LibraryMode.uploaderRoot(forInbox: $0.paths.inbox) },
                target: ImmichUploads.shared.target,
                server: server)
        }
        RemoteCull.shared.hooks = .init(
            start: { port, token in
                guard let cfg = config else { throw CullServerHost.HostError.notConfigured }
                try await server.start(cfg: cfg, port: port, token: token)
            },
            stop: { await server.stop() })
        // Settings can repoint the library while serving: never keep answering
        // from the folders the app has left behind.
        app.configDidApply = { [weak app] applied in
            config = applied
            ServerSync.shared.updateConfig(applied)
            ImmichUploads.shared.updateConfig(applied)
            MacImmich.update(libraryRoot: LibraryMode.uploaderRoot(forInbox: applied.paths.inbox),
                             target: ImmichUploads.shared.target,
                             server: server)
            Task { @MainActor in
                do { try await server.reconfigure(cfg: applied) }
                catch {
                    let message = "Could not restart the phone server: \(error.localizedDescription)"
                    RemoteCull.shared.serverFailed(message)
                    app?.toastMessage(message)
                }
            }
        }
        Task { await RemoteCull.shared.resumeIfEnabled() }
    }

    static func shutdown() async {
        ImmichUploads.shared.stop()
        ServerSync.shared.stop()
        await server.stop()
        await MacImmich.shutdown()
    }

    /// True while this process runs an uploader for the current library root: a
    /// finalize stages `immich_queue` rows only then, so a Mac without an Immich
    /// target never queues work nobody drains.
    static var immichUploaderRunning: Bool { MacImmich.isRunning }

    /// Where a decision that is not an error goes (an edited keeper whose render
    /// fell back, an undecided photo archived as keep). Dev builds keep it in
    /// their own log-less path: nothing here writes the owner's config.
    nonisolated static func log(_ message: String) {
        #if DEBUG
        FileHandle.standardError.write(Data("PhotoCull: \(message)\n".utf8))
        #endif
    }
}

/// The Mac's one store-backed Immich uploader (docs/ARCHITECTURE.md §5).
///
/// It owns `immich_queue` at the library root: `ImmichUploader` takes that root's
/// uploader lock, so a Home Server and this Mac can never both claim a row. The
/// target comes from the owner's saved settings (mode-gated: fixture never
/// uploads, DEV must be loopback), and rebuilding the uploader happens only when
/// those settings or the library root change.
@MainActor
enum MacImmich {
    private static var uploader: ImmichUploader?
    /// What the running or starting uploader serves, so an unchanged target is
    /// not restarted (a restart would drop the root lock and any in-flight transfer).
    private static var current: (root: URL, origin: URL, apiKey: String)?
    private static var starting = false
    private static var kickPending = false
    private static var generation: UInt64 = 0
    /// True when an uploader is running or starting for a valid target.
    static var isRunning: Bool { uploader != nil || starting }

    /// Start, replace or stop the uploader for `libraryRoot`, depending on what
    /// the owner has configured now. One uploader per root: a finalize stages
    /// `immich_queue` rows only when this one is active, and its root lock is
    /// what keeps a Home Server from claiming the same queue.
    static func update(libraryRoot: URL?, target: (origin: URL, apiKey: String)?,
                       server: CullServerHost) {
        guard let libraryRoot, let target else {
            stop()
            return
        }
        if (uploader != nil || starting), let current,
           current.root.path == libraryRoot.path,
           current.origin == target.origin,
           current.apiKey == target.apiKey {
            return
        }
        generation &+= 1
        let myGen = generation
        let previous = uploader
        uploader = nil
        current = (libraryRoot, target.origin, target.apiKey)
        starting = true
        kickPending = false
        Task { @MainActor in
            if let previous { await previous.stop() }
            guard myGen == generation else { return }
            let bus = await server.events
            guard myGen == generation else { return }
            do {
                let made = try ImmichUploader(
                    root: libraryRoot, origin: target.origin, apiKey: target.apiKey,
                    mode: LibraryMode.current, events: bus,
                    log: { @Sendable message in RemoteCullWiring.log(message) })
                guard myGen == generation else {
                    await made.stop()
                    return
                }
                await made.start()
                guard myGen == generation else {
                    await made.stop()
                    return
                }
                uploader = made
                starting = false
                if kickPending {
                    kickPending = false
                    await made.kick()
                }
            } catch {
                if myGen == generation {
                    starting = false
                    current = nil
                }
                RemoteCullWiring.log("immich: \(error)")
            }
        }
    }

    /// A finalize committed fresh rows: upload them now rather than after the
    /// worker's backoff.
    static func kick() {
        if let uploader {
            Task { await uploader.kick() }
        } else if starting {
            kickPending = true
        }
    }

    static func stop() {
        generation &+= 1
        let previous = uploader
        uploader = nil
        current = nil
        starting = false
        kickPending = false
        if let previous { Task { await previous.stop() } }
    }

    static func shutdown() async {
        generation &+= 1
        let previous = uploader
        uploader = nil
        current = nil
        starting = false
        kickPending = false
        if let previous { await previous.stop() }
    }
}
