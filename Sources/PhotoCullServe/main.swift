import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import PhotoCullCore
import PhotoCullHost
import PhotoCullServer

// photocull-serve — the home-server host for PhotoCull (docs/REMOTE-CULL.md §6).
//
// One library, one listener on loopback: the same CullServer +
// LibraryCullBackend the Mac app's embedded API uses. The mode gate runs first:
// DEV (default, the throwaway dev library) or an explicit, owner-marked REAL
// data root. Nothing here creates a library folder, and neither the token nor
// the Immich key is ever logged.

@Sendable
func log(_ message: String) {
    FileHandle.standardError.write(Data("photocull-serve: \(message)\n".utf8))
}

/// Resolves once SIGINT or SIGTERM arrives. Dispatch sources need their signals
/// ignored first, otherwise the default action would kill the process before
/// the server could stop in order.
final class TerminationSignal: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let sources: [DispatchSourceSignal]

    init() {
        var sources: [DispatchSourceSignal] = []
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [semaphore] in semaphore.signal() }
            source.resume()
            sources.append(source)
        }
        self.sources = sources
    }

    func wait() async {
        let semaphore = self.semaphore
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                semaphore.wait()
                continuation.resume()
            }
        }
    }
}

/// Runs until a termination signal, then stops the listener.
func run(_ options: ServeOptions) async throws {
    let library = try ServeGate.resolve(options)
    let token = try ServeGate.readToken(at: options.tokenFile ?? "")
    let pwa = try ServeGate.pwaRoot(options)
    // Both-or-neither was checked by the parser; a refused origin or key file
    // is a startup refusal (exit 1) like the token file.
    let immich = try ServeGate.immichTarget(options, mode: library.mode)
    let termination = TerminationSignal()

    log("mode \(library.mode == .real ? "REAL" : "DEV")")
    log("data root \(library.root)")
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: library.cfg.paths.inbox, isDirectory: &isDirectory),
       isDirectory.boolValue {
        log("inbox \(library.cfg.paths.inbox)")
    } else {
        log("inbox \(library.cfg.paths.inbox) does not exist; serving an empty session list")
    }

    // §3.1: one in-process bus. The backends, the upload receiver, the finalizer
    // and the uploader publish to it; `GET /api/events` reads it. Built before the
    // uploader so the uploader's own settles (`immich_updated`) reach connected
    // clients too.
    let events = CullEventBus()

    // §5: the upload hand-off is opt-in. Without the flags nothing is queued, no
    // `immich` field appears in health, and `/api/immich/*` does not exist.
    // One uploader per library root.
    //
    // No migration of the retired file queue (`<data root>/.photocull-immich/`,
    // one record per date) is attempted: this host layout never ran against an
    // owner's real library, so there is no legacy queue to import. A first run
    // simply starts with an empty `immich_queue`, and a date that the old
    // hand-off had queued is not re-uploaded by itself.
    let uploader: ImmichUploader?
    if let immich {
        do {
            uploader = try ImmichUploader(
                root: URL(fileURLWithPath: library.cfg.paths.inbox).deletingLastPathComponent(),
                origin: immich.origin, apiKey: immich.apiKey, mode: library.mode,
                events: events, log: log)
        } catch {
            throw StartupError("could not start Immich uploads: \(error)")
        }
        log("immich uploads to \(immich.origin.absoluteString)")
        if let counts = try? await uploader?.immichStatus() {
            log("immich queue: \(counts.pending) pending, \(counts.failed) failed")
        }
    } else {
        uploader = nil
    }

    let server = CullServer()
    // A crash during an earlier finalize may have left a session `finalizing`,
    // which every list hides and every write refuses: settle it before the
    // listener can serve one (docs/ARCHITECTURE.md §2.4 step 3). A finalize whose
    // files had all moved is completed here, with the same queue rows this host
    // would have written, so it too needs to know about the target.
    LibraryCullBackend.recoverInterruptedFinalizes(cfg: library.cfg,
                                                   immichConfigured: uploader != nil,
                                                   log: log)
    // A host with an Immich target writes the just-archived keepers into
    // `immich_queue` in the finalize's own transaction (§5); without one the
    // finalize queues nothing.
    let finalizer = CoreFinalizer(cfg: library.cfg, immichConfigured: uploader != nil,
                                  events: events, log: log)
    // Both once, at startup: the retention sweep and the listener.
    TrashRetention.sweep(cfg: library.cfg, days: options.trashRetentionDays, log: log)
    do {
        try await server.start(host: CullServer.defaultHost,
                               port: options.port,
                               token: token,
                               staticRoot: pwa,
                               backend: LibraryCullBackend(cfg: library.cfg,
                                                           hostName: ProcessInfo.processInfo.hostName,
                                                           events: events),
                               // This host receives a Mac's library (§7) and
                               // finalizes sessions where they live (§8); the
                               // app's API does neither.
                               sync: CoreSyncReceiver(cfg: library.cfg),
                               // §3.2: the v2 upload routes exist only here.
                               upload: CoreUploadReceiver(cfg: library.cfg, events: events),
                               finalize: finalizer,
                               events: events,
                               immich: uploader)
    } catch {
        throw StartupError("could not start the server: \(error)")
    }
    // Resume whatever the last run left queued, then keep watching for more.
    await uploader?.start()

    let boundPort = await server.boundPort ?? options.port
    log("listening on http://\(CullServer.defaultHost):\(boundPort)")
    if let pwa {
        log("serving PWA from \(pwa.path)")
    } else {
        log("API only")
    }

    await termination.wait()
    log("stopping")
    // Stop uploading first: a running transfer must not outlive the host.
    await uploader?.stop()
    await server.stop()
}

do {
    let options = try ServeOptions.parse(CommandLine.arguments)
    if options.help {
        print(ServeOptions.usage)
        exit(0)
    }
    try await run(options)
} catch let error as ServeOptions.UsageError {
    log(error.description)
    FileHandle.standardError.write(Data((ServeOptions.usage + "\n").utf8))
    exit(2)
} catch let error as StartupError {
    log(error.description)
    exit(1)
} catch {
    log("\(error)")
    exit(1)
}
