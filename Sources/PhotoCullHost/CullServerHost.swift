import Foundation
import PhotoCullCore
import PhotoCullServer

// CullServerHost.swift — the Mac app's embedded API listener (docs/REMOTE-CULL.md §5).
//
// One CullServer on loopback, bound to whatever `PCConfig` the app resolved
// through `LibraryMode`. It is rebuilt whenever that config changes, so it can
// never keep serving a library the app no longer points at.

public actor CullServerHost {
    public enum HostError: Error, LocalizedError, Equatable {
        case notConfigured
        public var errorDescription: String? {
            switch self {
            case .notConfigured: return "Cull from phone has no library to serve."
            }
        }
    }

    private struct Running {
        var server: CullServer
        var cfg: PCConfig
        var port: Int
        var token: String
        var staticRoot: URL?
    }

    private struct Desired: Equatable {
        var cfg: PCConfig
        var port: Int
        var token: String
        var staticRoot: URL?
    }

    private var running: Running?
    private var desired: Desired?
    private var transition: Task<Void, Error>?
    private let hostName: String
    /// One bus for this host's whole lifetime, so `GET /api/events` keeps
    /// working across a reconfigure: the backends of every listener it starts
    /// publish into it (docs/ARCHITECTURE.md §3.1).
    ///
    /// It is handed in, not created here, because the Mac's own
    /// `LocalLibraryClient` publishes into and listens on the same bus: that is
    /// how a phone edit reaches the Mac UI in-process instead of through the 1 s
    /// sidecar poll (docs/ARCHITECTURE.md §4.1).
    public let events: CullEventBus
    /// `/api/immich/*` and the health queue depth for the phone: the Mac's one
    /// uploader, which is built, replaced and stopped apart from this listener
    /// (Settings, Home Server mode), so the routes follow whichever runs now.
    public nonisolated let immich = ImmichQueueRelay()

    public init(hostName: String = ProcessInfo.processInfo.hostName,
                events: CullEventBus = CullEventBus()) {
        self.hostName = hostName
        self.events = events
    }

    public var isServing: Bool { running != nil }

    /// Runs `body` strictly after any prior lifecycle transition finishes, so
    /// overlapping `start`/`reconfigure`/`stop` calls never interleave or leave
    /// a zombie listener running after `stop()`.
    private func serialized(_ body: @escaping () async throws -> Void) async throws {
        let previous = transition
        let current = Task {
            _ = await previous?.result
            try await body()
        }
        transition = current
        try await current.value
    }

    /// Starts serving `cfg` on `127.0.0.1:port`. Replaces a previous listener
    /// (same library or not) so the port and token are the ones just handed in.
    public func start(cfg: PCConfig, port: Int, token: String, staticRoot: URL? = nil) async throws {
        let target = Desired(cfg: cfg, port: port, token: token, staticRoot: staticRoot)
        desired = target
        try await serialized {
            try await self.reconcile(expected: target)
        }
    }

    /// Point a running listener at a new config (Settings changed the folders):
    /// same port, same token, fresh backend. A no-op when nothing is serving —
    /// the next `start` picks the new config up by itself.
    public func reconfigure(cfg: PCConfig) async throws {
        guard var target = desired else { return }
        guard target.cfg.paths != cfg.paths || target.cfg.files != cfg.files else { return }
        target.cfg = cfg
        desired = target
        try await serialized {
            try await self.reconcile(expected: target)
        }
    }

    public func stop() async {
        desired = nil
        _ = try? await serialized {
            if let current = self.running {
                self.running = nil
                await current.server.stop()
            }
        }
    }

    private func reconcile(expected: Desired) async throws {
        // Another call superseded this request while we waited for the queue.
        guard desired == expected else { return }
        if let current = running {
            running = nil
            await current.server.stop()
        }
        // Recheck after awaiting stop(): stop() or a newer reconfigure() may have arrived.
        guard desired == expected else { return }
        let server = CullServer()
        // Nothing may stay `finalizing` from an earlier run: every list hides it
        // and every write refuses it (docs/ARCHITECTURE.md §2.4 step 3). Settle
        // it before the listener answers for this library.
        LibraryCullBackend.recoverInterruptedFinalizes(cfg: expected.cfg) { message in
            FileHandle.standardError.write(Data("photocull: \(message)\n".utf8))
        }
        do {
            try await server.start(host: CullServer.defaultHost,
                                   port: expected.port,
                                   token: expected.token,
                                   staticRoot: expected.staticRoot ?? PWAStaticRoot.resolve(),
                                   backend: LibraryCullBackend(cfg: expected.cfg, hostName: hostName,
                                                               events: events),
                                   events: events,
                                   immich: immich)
        } catch {
            // Nothing is serving: a later `reconfigure` must not resurrect a
            // listener the owner was told failed to start.
            if desired == expected { desired = nil }
            throw error
        }
        // Recheck after awaiting start(): if stop() or reconfigure() arrived while
        // binding, tear down the listener immediately instead of leaking it.
        guard desired == expected else {
            await server.stop()
            return
        }
        running = Running(server: server, cfg: expected.cfg, port: expected.port,
                          token: expected.token, staticRoot: expected.staticRoot)
    }
}

/// The listener's view of the Mac's current Immich uploader (§5). With none
/// running, health reports no queue and `/api/immich/*` answers 404, as on a
/// host without an Immich target.
public final class ImmichQueueRelay: ImmichQueueHost, @unchecked Sendable {
    private let lock = NSLock()
    private var host: (any ImmichQueueHost)?

    public init() {}

    /// The uploader the routes reach now; nil while none runs.
    public var current: (any ImmichQueueHost)? {
        get { lock.lock(); defer { lock.unlock() }; return host }
        set { lock.lock(); host = newValue; lock.unlock() }
    }

    public func immichStatus() async throws -> ImmichStatusResponse {
        try await running().immichStatus()
    }

    public func retryFailedImmich() async throws -> Int {
        try await running().retryFailedImmich()
    }

    private func running() throws -> any ImmichQueueHost {
        guard let current else { throw CullBackendError.notFound("Immich uploads are not configured") }
        return current
    }
}

/// Where the phone web app is served from.
///
/// The installed app serves its bundled copy only. Development runs (any
/// non-REAL mode: `swift run`, `.build/*/PhotoCull`, `dist/PhotoCull.app`) also
/// fall back to this checkout's `pwa/`, so editing the web app needs no rebuild.
/// With no PWA at all the API still serves; only the web app is missing.
public enum PWAStaticRoot {
    public static func resolve(mode: LibraryMode = LibraryMode.current) -> URL? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("pwa"),
           isDirectory(bundled) {
            return bundled
        }
        guard mode != .real else {
            note("no bundled pwa/ — serving the API only")
            return nil
        }
        // Sources/PhotoCullHost/CullServerHost.swift → repository root.
        let repoPWA = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("pwa")
        if isDirectory(repoPWA) { return repoPWA }
        note("pwa/ not found — serving the API only")
        return nil
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// A GUI app has no interesting stderr; still, the Console log is where a
    /// developer looks when the phone shows a blank page.
    private static func note(_ message: String) {
        FileHandle.standardError.write(Data("photocull: \(message)\n".utf8))
    }
}
