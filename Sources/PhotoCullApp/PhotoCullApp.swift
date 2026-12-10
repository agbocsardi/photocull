import SwiftUI
import AppKit
import PhotoCullCore
import PhotoCullHost
import PhotoCullImmich
import PhotoCullServer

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
        // that may name it. Home Server mode picks a different client for the
        // same window, so the Home Server wiring is installed first.
        let state = StartupConfiguration.current.makeAppState { cfg in
            try HomeServerWiring.libraryClient(for: cfg) {
                try LocalLibraryClient(
                    cfg: cfg, server: RemoteCullWiring.server, mode: LibraryMode.current,
                    immichConfigured: { RemoteCullWiring.immichUploaderRunning },
                    log: { message in RemoteCullWiring.log(message) })
            }
        }
        _app = StateObject(wrappedValue: state)
        AppDelegate.operationState = state
        HomeServerWiring.installOnce(app: state)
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
                    .disabled(app.currentPair == nil || app.isHomeServer)
                Divider()
                Button(app.isHomeServer ? "Reload Sessions" : "Reload Inbox") { app.reloadLibrary() }
                    .keyboardShortcut("r", modifiers: .command)
                // Local inbox repairs: a Home Server owns its files (§4.2).
                if !app.isHomeServer {
                    Button("Check RAW Pairing") { app.checkPairing() }
                        .disabled(app.sessions.isEmpty)
                    Button("Re-pair RAW Files…") { app.repairPairingInteractive() }
                        .disabled(app.sessions.isEmpty)
                    Button("Remove Empty Sessions…") { app.beginRemoveEmptySessions() }
                        .disabled(!app.canRemoveEmptySessions || !app.sessions.contains { $0.total == 0 })
                        .help("Remove empty session folders that hold only a legacy .photocull.json sidecar")
                }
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

/// The two libraries this Mac may cull, and the Settings ▸ Home Server switch
/// that picks between them (docs/ARCHITECTURE.md §4.2, §4.3).
///
/// Lives in the entry-point file on purpose: `RemoteLibraryClient` is a Host
/// type, and the headless check harnesses compile every other app source
/// against PhotoCullCore only.
@MainActor
enum HomeServerWiring {
    /// One client database per process. A second `RemoteClientStore` on the same
    /// `client.db` — and a second URLSession, outbox retry task and uploader with
    /// it — is pointless, so the store lazily outlives a client swap.
    private static var store: RemoteClientStore?

    /// The client the window serves: `RemoteLibraryClient` when the owner turned
    /// Home Server mode on, otherwise the client the entry point hands in (this
    /// Mac's library, built there because its Seams are Host-side).
    static func libraryClient(
        for cfg: PCConfig,
        local: () throws -> LibraryClient) throws -> LibraryClient {
        guard let target = HomeServerSettings.shared.target else { return try local() }
        return try remoteClient(server: target.server, token: target.token, cfg: cfg,
                                originalsCapBytes: target.cacheBytes)
    }

    /// Wire Settings ▸ Home Server once: the switch rebuilds the library client
    /// and hands the folders, the Mac's Immich uploader and the phone server back
    /// and forth between the Mac and the server.
    static func installOnce(app: AppState) {
        let settings = HomeServerSettings.shared
        app.isHomeServer = settings.target != nil
        // The mode flag and the Immich / phone-server handoff follow the client
        // swap, never lead it: a refused or failed swap leaves the old client
        // serving, so the switch is put back and nothing is handed over.
        settings.onChange = { [weak app] in
            guard let app else { return }
            let wantsServer = settings.target != nil
            app.reloadClient { swapped in
                if swapped {
                    app.isHomeServer = wantsServer
                    RemoteCullWiring.setHomeServerMode(wantsServer)
                } else if wantsServer != app.isHomeServer {
                    settings.restoreEnabled(app.isHomeServer)
                }
            }
        }
        // The Immich queue of whichever library the window culls, resolved per
        // call because the Home Server switch swaps the client underneath.
        app.immichQueueSource = ImmichQueueSource(
            status: { [weak app] in
                if let remote = app?.client as? RemoteLibraryClient {
                    return try await remote.immichStatus().map(summary)
                }
                return try await MacImmich.status().map(summary)
            },
            retry: { [weak app] in
                if let remote = app?.client as? RemoteLibraryClient {
                    return try await remote.retryImmich()
                }
                return try await MacImmich.retry()
            })
        app.serverStatusSource = { [weak app] in
            guard let client = app?.client as? RemoteLibraryClient else { return nil }
            return await Task.detached {
                let spool = (try? client.spoolStatus()) ?? []
                let uploading = spool.filter { $0.uploaded < $0.files }
                return ServerStatus(live: client.isLive,
                                    uploaded: uploading.reduce(0) { $0 + $1.uploaded },
                                    files: uploading.reduce(0) { $0 + $1.files },
                                    paused: spool.filter { $0.pausedError != nil }.count,
                                    unsynced: (try? client.store.pendingChanges().count) ?? 0)
            }.value
        }
        settings.probe = { server, token in
            do {
                let client = try remoteClient(server: server, token: token, cfg: app.cfg,
                                              originalsCapBytes: settings.cacheBytes)
                // A throwaway probe: it must not linger with a live URLSession.
                defer { client.stop() }
                try await client.checkHealth()
                return HomeServerProbe(ok: true,
                                       message: "The Home Server answered and serves API 2.")
            } catch {
                return HomeServerProbe(ok: false,
                                       message: "The Home Server did not answer: "
                                           + error.localizedDescription)
            }
        }
        // The spool is the running client's, so the panel asks the client the
        // window actually culls through (nil while this Mac's library is open).
        settings.loadSpool = { [weak app] in
            guard let client = app?.client as? RemoteLibraryClient else { return [] }
            let statuses = (try? await Task.detached { try client.spoolStatus() }.value) ?? []
            return statuses.map {
                HomeServerSpoolRow(id: $0.id, date: $0.date, uploaded: $0.uploaded,
                                   files: $0.files, pausedReason: $0.pausedError)
            }
        }
        settings.resumeSpool = { [weak app] id in
            guard let client = app?.client as? RemoteLibraryClient else {
                return "The Home Server client is not open."
            }
            do {
                try await Task.detached { try client.resumeSpoolSession(id: id) }.value
                return nil
            } catch {
                return error.localizedDescription
            }
        }
    }

    private static func summary(_ status: ImmichStatusResponse) -> ImmichQueueSummary {
        ImmichQueueSummary(pending: status.pending, failed: status.failed,
                           failures: status.items.map {
                               ImmichQueueFailure(stem: $0.stem, date: $0.date,
                                                  lastError: $0.lastError)
                           })
    }

    private static func remoteClient(server: String, token: String, cfg: PCConfig,
                                     originalsCapBytes: Int64) throws -> RemoteLibraryClient {
        guard let root = RemoteClientStore.defaultRoot(mode: LibraryMode.current) else {
            throw RemoteLibraryError.fixtureUnsupported
        }
        let database: RemoteClientStore
        if let store {
            database = store
        } else {
            database = try RemoteClientStore(root: root, mode: LibraryMode.current)
            store = database
        }
        return try RemoteLibraryClient(
            server: server, token: token, mode: LibraryMode.current, configuration: cfg,
            store: database, originalsCapBytes: originalsCapBytes,
            log: { message in RemoteCullWiring.log(message) })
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
    /// True while this Mac culls a Home Server: the server owns the library, so
    /// this Mac starts neither its Immich uploader nor its own phone listener.
    private(set) static var homeServerMode = false

    /// Called once from `PhotoCullApp.init`; starts serving again if the
    /// owner left "Cull from phone" on.
    static func installOnce(app: AppState) {
        guard !installed, !app.fixtureMode, Snapshot.requestedPath == nil else { return }
        installed = true
        homeServerMode = app.isHomeServer
        config = app.cfg
        // The entry point owns the client, like the phone server itself, so the
        // app shell stays free of the Immich module.
        ImmichUploads.shared.install(cfg: app.cfg) { origin, key in
            let client = ImmichClient(baseURL: origin, apiKey: key)
            return ImmichSender(ping: { try await client.ping() })
        }
        // §5: the Mac's one Immich uploader for this library root. Finalize
        // stages the keeper rows and commits them `pending`; this drains them,
        // and nothing here is derived from the archive after the fact.
        if homeServerMode {
            // The server uploads its own keepers; a Mac uploader would race it
            // for the queue it does not own.
            MacImmich.update(cfg: nil, target: nil, server: server)
        } else {
            MacImmich.update(cfg: app.cfg,
                             target: ImmichUploads.shared.target,
                             server: server)
        }
        app.immichDidQueue = { MacImmich.kick() }
        ImmichUploads.shared.targetDidChange = {
            guard !homeServerMode else { return }
            MacImmich.update(
                cfg: config,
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
            ImmichUploads.shared.updateConfig(applied)
            // Home Server mode: the Mac uploads nothing and serves nothing, so
            // there is no uploader and no listener to repoint.
            guard !homeServerMode else { return }
            MacImmich.update(cfg: applied,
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
        if homeServerMode {
            Task { await RemoteCull.shared.suspend() }
        } else {
            Task { await RemoteCull.shared.resumeIfEnabled() }
        }
    }

    /// Hand the library to a Home Server, or take it back. The owner's saved
    /// settings are untouched, so switching back to Local mode restarts the
    /// Mac's Immich uploader and phone server exactly as they were
    /// (docs/ARCHITECTURE.md §4.3: no 3-way Mac↔server↔phone loop).
    static func setHomeServerMode(_ on: Bool) {
        let wasOn = homeServerMode
        guard on != wasOn else { return }
        homeServerMode = on
        guard installed else { return }
        if on {
            MacImmich.update(cfg: nil, target: nil, server: server)
            Task { await RemoteCull.shared.suspend() }
        } else {
            MacImmich.update(
                cfg: config,
                target: ImmichUploads.shared.target, server: server)
            Task { await RemoteCull.shared.resumeIfEnabled() }
        }
    }

    static func shutdown() async {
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
    private static var current: (root: URL, archive: URL, origin: URL, apiKey: String)?
    private static var starting = false
    private static var kickPending = false
    private static var generation: UInt64 = 0
    /// True when an uploader is running or starting for a valid target.
    static var isRunning: Bool { uploader != nil || starting }

    /// Start, replace or stop the uploader for `cfg`'s library root, depending
    /// on what the owner has configured now; it reads keepers from `cfg`'s
    /// configured archive folder. One uploader per root: a finalize stages
    /// `immich_queue` rows only when this one is active, and its root lock is
    /// what keeps a Home Server from claiming the same queue.
    static func update(cfg: PCConfig?, target: (origin: URL, apiKey: String)?,
                       server: CullServerHost) {
        guard let cfg, let target else {
            stop()
            return
        }
        let libraryRoot = LibraryMode.uploaderRoot(forInbox: cfg.paths.inbox)
        let archive = URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.archive), isDirectory: true)
        if (uploader != nil || starting), let current,
           current.root.path == libraryRoot.path,
           current.archive.path == archive.path,
           current.origin == target.origin,
           current.apiKey == target.apiKey {
            return
        }
        generation &+= 1
        let myGen = generation
        let previous = uploader
        uploader = nil
        server.immich.current = nil
        current = (libraryRoot, archive, target.origin, target.apiKey)
        starting = true
        kickPending = false
        Task { @MainActor in
            if let previous { await previous.stop() }
            guard myGen == generation else { return }
            let bus = await server.events
            guard myGen == generation else { return }
            do {
                let made = try ImmichUploader(
                    root: libraryRoot, origin: target.origin, archive: archive,
                    apiKey: target.apiKey,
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
                // The phone's `/api/immich/*` reach this same uploader (§5).
                server.immich.current = made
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

    /// The running uploader's queue (`GET /api/immich/status`'s body), or nil
    /// when this Mac runs none.
    static func status() async throws -> ImmichStatusResponse? {
        guard let uploader else { return nil }
        return try await uploader.immichStatus()
    }

    /// Requeue every failed row through the running uploader.
    static func retry() async throws -> Int {
        guard let uploader else { return 0 }
        return try await uploader.retryFailedImmich()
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
        RemoteCullWiring.server.immich.current = nil
        current = nil
        starting = false
        kickPending = false
        if let previous { Task { await previous.stop() } }
    }

    static func shutdown() async {
        generation &+= 1
        let previous = uploader
        uploader = nil
        RemoteCullWiring.server.immich.current = nil
        current = nil
        starting = false
        kickPending = false
        if let previous { await previous.stop() }
    }
}
