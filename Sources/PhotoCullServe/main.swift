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
    // The preview cache moved under the library's own state folder; the old
    // dot-folder is derived data with no migration, so it is only announced.
    log("previews live in .photocull/previews/ now; a leftover .photocull-previews/ can be deleted")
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
    // The retired file queue (`<data root>/.photocull-immich/`, one record per
    // date) is never imported automatically: its worker uploaded every original
    // under `archive/<date>/`, which can include a session that already reached
    // Immich. A leftover record is reported here instead, with the explicit
    // `--immich-requeue-archive-date` repair to run.
    let uploader: ImmichUploader?
    if let immich {
        do {
            uploader = try ImmichUploader(
                root: URL(fileURLWithPath: library.cfg.paths.inbox).deletingLastPathComponent(),
                origin: immich.origin,
                archive: URL(fileURLWithPath: PCConfig.expandHome(library.cfg.paths.archive),
                             isDirectory: true),
                apiKey: immich.apiKey, mode: library.mode,
                archiveRetentionDays: options.archiveRetentionDays,
                events: events, log: log)
        } catch {
            throw StartupError("could not start Immich uploads: \(error)")
        }
        log("immich uploads to \(immich.origin.absoluteString)")
        if let days = options.archiveRetentionDays {
            log("archive retention: pruning confirmed keepers \(days == 0 ? "immediately" : "after \(days) day(s)")")
        }
        LegacyImmichQueue.warnAboutRecords(cfg: library.cfg, mode: library.mode, log: log)
        if let counts = try? await uploader?.immichStatus() {
            log("immich queue: \(counts.pending) pending, \(counts.failed) failed")
        }
    } else {
        uploader = nil
    }

    let server = CullServer()
    // A crash during an earlier finalize may have left a session `finalizing`,
    // which every list hides and every write refuses: settle it before the
    // listener can serve one (docs/ARCHITECTURE.md §2.4 step 3). One that may
    // have moved files keeps its recovery record and is held `recovering` for a
    // repair; one that moved nothing is writable again.
    LibraryCullBackend.recoverInterruptedFinalizes(cfg: library.cfg, log: log)
    // A host with an Immich target stages the just-archived keepers in
    // `immich_queue` under the finalize's own lock and hands them to the uploader
    // in the transaction that ends the session (§5); without one the finalize
    // queues nothing.
    let finalizer = CoreFinalizer(cfg: library.cfg, immichConfigured: uploader != nil,
                                  events: events, log: log)
    // A committed finalize (published once its rows are `pending`) kicks the
    // uploader, so its keepers go up now rather than after the idle poll.
    if let uploader {
        _ = events.observe { event in
            if case .sessionFinalized = event { Task { await uploader.kick() } }
        }
    }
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
                               // §3.2: the v2 upload routes exist only here —
                               // this host receives a Mac's library and (§8)
                               // finalizes sessions where they live; the app's
                               // API does neither.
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
    // §10: a one-shot repair, never a mode of the listener. It writes queue rows
    // for an archived date and exits before any token, PWA or listener exists.
    if let date = options.immichRequeueDate {
        let library = try ServeGate.resolve(options)
        log("mode \(library.mode == .real ? "REAL" : "DEV")")
        log("data root \(library.root)")
        _ = try LegacyImmichQueue.requeueArchiveDate(cfg: library.cfg, date: date, log: log)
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
