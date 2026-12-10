import Foundation

// PhotoCull test runner. Run: swift run PhotoCullTests
// Exit code 0 = all checks passed.
// Synthetic, no-Trash regression only: PhotoCullTests --finalize-safety-only

let allRunners: [(String, () throws -> Void)] = {
    var runners: [(String, () throws -> Void)] = [
        ("Config", suiteConfig),
        ("FilePairs", suiteFilePairs),
        ("Session", suiteSession),
        ("Exif", suiteExif),
        ("Ingest", suiteIngest),
        ("Finalize", suiteFinalize),
        ("FinalizeSafety", suiteFinalizeSafety),
    ]
    // Suites that decode or write JPEGs need ImageIO; the rest run everywhere.
    #if canImport(ImageIO)
    runners.append(("FinalizeParallel", suiteFinalizeParallel))
    #endif
    runners.append(("IngestConcurrent", suiteIngestConcurrent))
    #if canImport(ImageIO)
    runners.append(("ImagePipeline", suiteImagePipeline))
    runners.append(("Rotation", suiteRotation))
    #endif
    runners.append(("Library", suiteLibrary))
    // Portable image-core checks that do not need ImageIO: they run everywhere.
    runners.append(("ImageCoreExif", suiteImageCoreExif))
    #if canImport(ImageIO)
    runners.append(("EndToEnd", suiteEndToEnd))
    #endif
    runners.append(("PairRepair", suitePairRepair))
    // Vendored SQLite: C-only, so it runs identically on macOS and Linux.
    runners.append(("SQLite", suiteSQLite))
    // The unified host storage on top of it: temp dirs only, no real library.
    runners.append(("LibraryStore", suiteLibraryStore))
    // The Home Server client's private database (Slice 4a): spool, outbox and
    // the preview/original cache index under a throwaway temp root.
    runners.append(("RemoteClientStore", suiteRemoteClientStore))
    // Disk reconciliation of an inbox folder against the photos table.
    runners.append(("InboxReconcile", suiteInboxReconcile))
    // The one-time `.photocull.json` import into that store (Slice 1d).
    runners.append(("SidecarImport", suiteSidecarImport))
    // The v2 upload core: declare, resume, verify, land, complete (Slice 2c).
    runners.append(("UploadSessions", suiteUploadSessions))
    // The unified Immich hand-off: the SQLite queue's store operations and the
    // one uploader both hosts run (Slice 2). Driven by a stub client.
    runners.append(("ImmichQueue", suiteImmichQueue))
    runners.append(("ImmichUploader", suiteImmichUploader))
    // The culling API's host side on that store: sessions by id (Slice 2a).
    runners.append(("LibraryCullBackend", suiteLibraryCullBackend))
    // The Mac's library behind `LibraryClient` (Slice 3a): list/detail on the
    // store, stamped writes, the shared change stream, mode-gated roots.
    runners.append(("LocalLibraryClient", suiteLocalLibraryClient))
    // The Mac in Home Server mode against a real loopback CullServer (Slice 4b):
    // reads, the change outbox, the SSE listener and the image caches.
    #if canImport(Darwin)
    runners.append(("RemoteLibraryClient", suiteRemoteLibraryClient))
    #endif
    // The Mac's Finalize on that store (Slice 3b): the Mac's own file behaviour
    // (Trash, dump, suffixing, undecided-is-keep) with the store's queue and
    // session state.
    runners.append(("MacFinalize", suiteMacFinalize))
    // The finalize route on that store: claim, store-authoritative sidecar,
    // finalized commit, and the reopen/recovering responses to a refusal.
    runners.append(("CoreFinalizer", suiteCoreFinalizer))
    // Finalize's Immich queue rows: the keepers it archived, in the same
    // transaction that finalizes the session (Slice 2e).
    runners.append(("FinalizeImmichQueue", suiteFinalizeImmichQueue))
    // The v2 upload routes end to end: real CullServer on loopback, temp library.
    runners.append(("UploadRoutes", suiteUploadRoutes))
    // The Immich queue and live-sync routes, on a host assembled like
    // photocull-serve's (Slice 2e).
    runners.append(("ImmichRoutes", suiteImmichRoutes))
    // The retired `.photocull-immich/` file queue: its leftover records are
    // reported, and `--immich-requeue-archive-date` re-queues one date.
    runners.append(("LegacyImmichQueue", suiteLegacyImmichQueue))
    return runners
}()

let args = Array(CommandLine.arguments.dropFirst())
let runners: [(String, () throws -> Void)]
if args.isEmpty {
    runners = allRunners
} else if args == ["--finalize-safety-only"] {
    runners = [("FinalizeSafety", suiteFinalizeSafety)]
} else if args.count == 2 && args[0] == "--suite" {
    guard let selected = allRunners.first(where: { $0.0 == args[1] }) else {
        fputs("Unknown suite: \(args[1])\n", stderr)
        exit(2)
    }
    runners = [selected]
} else {
    fputs("Usage: PhotoCullTests [--suite NAME | --finalize-safety-only]\n", stderr)
    exit(2)
}

print("Selected \(runners.count) suite(s): \(runners.map(\.0).joined(separator: ", "))")
for (name, fn) in runners {
    let before = pcChecks
    suite(name, fn)
    print("  suite checks: \(pcChecks - before)")
}

print("\n" + String(repeating: "─", count: 48))
if pcFailures.isEmpty {
    print("PASS — \(pcChecks) checks")
    exit(0)
} else {
    print("FAIL — \(pcFailures.count) of \(pcChecks) checks failed:")
    for f in pcFailures { print("  • \(f)") }
    exit(1)
}
