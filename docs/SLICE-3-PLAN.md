# Slice 3 plan — the Mac on `LibraryClient`

Status: **3a landed (2026-12-11), 3b/3c next.** Design spec: [ARCHITECTURE.md](ARCHITECTURE.md)
§1, §2, §4.1, §4.3. This note is the map for 3b/3c; it does not describe AppState code
that exists yet.

## Where things live, and why

| Piece | Target | Why |
|---|---|---|
| `LibraryClient`, `LibrarySessionSummary`/`Snapshot`, `LibraryImageVariant`, `LibraryChange` (+ `.resync`), `LibraryFinalizeRequest/Outcome`, `LibraryClientError` | `PhotoCullCore/LibraryClient.swift` | The App's headless check harness compiles every `Sources/PhotoCullApp` source against **Core only** (`scripts/lib/check-build.sh`: `APP_SOURCES`, no Host), so a protocol AppState imports must be in Core. It is also mode-agnostic: nothing there knows HTTP or the embedded server. |
| `LocalLibraryClient` | `PhotoCullHost/LocalLibraryClient.swift` | Needs `CullEventBus` (Server) and belongs beside the other store-backed host code (`LibraryCullBackend`, `CoreFinalizer`). `swift run`/DMG builds link it; the App checks don't, which is why AppState may not import Host. |
| `RemoteLibraryClient` (Slice 4) | `PhotoCullHost` | Same reason; it is `URLSession` + a client database, no AppKit. |
| Root gate: `LibraryMode.libraryRoot(forInbox:)` + `requireLibraryRoots(inbox:mode:)` | `PhotoCullCore/LibraryMode.swift` | One function derives the database root (`<parent of inbox>`) and judges **both** folders after symlinks are resolved: DEV both inside the dev library, REAL neither, FIXTURE only the generated fixture root `PCConfig.loadFixture` accepts (inbox inside it, never real data). `PCConfig.validate` calls the same function, so Settings and the client cannot disagree — including an inbox that *is* the dev root, which both refuse because its database root would be `~/Library/Caches`. Called in `LocalLibraryClient.init` **before** `LibraryStore(root:)`, which would otherwise create `<root>/.photocull/`. |
| Change stream | `LocalLibraryClient.changes()` | Each call is a subscription on the shared bus, with its own bounded queue (`changeBufferLimit`, 256). A consumer further behind loses the individual changes but gets one `.resync`; the bus hop under it is unbounded for this subscriber, so nothing drops unreported. A consumer **must** handle `.resync` by refetching its whole view. |
| Ingest | `LocalLibraryClient.ingest` | `Ingest.run` on a system thread, then `openInboxFolder` (one-time sidecar import) + `InboxReconcile` per folder, then `sessionUpdated(id:rev:)` per session. A folder that cannot be registered throws `ingestRegistrationFailed(folders:reason:)`: the copy happened, and a partial ingest is never reported as clean. |

Wiring (3b): one `CullEventBus` per process, created in `PhotoCullApp.swift`'s wiring
alongside `RemoteCullWiring`, handed to **both** `CullServerHost(events:)` and
`LocalLibraryClient(cfg:events:mode:)`. A phone `POST /changes` then arrives in the Mac UI
as `.sessionChanged(id:rev:)` and a Mac decision appears on the phone's SSE stream — no
1 s sidecar poll. `StartupConfiguration.makeAppState()` moves into that entry-point file
(or takes the client as a parameter) because it cannot build a Host type in the harness;
the fixture checks pass a test-local stub client (Core protocol only).

## AppState → `LibraryClient` map (`Sources/PhotoCullApp/AppState.swift`)

| Today | Line | Becomes |
|---|---|---|
| `sessions`/`reloadLibrary()` | 104, 382–384 | `client.sessions()`; rows key on `session.id`, `session.date` is display only; `FolderStatus` from `counts`; the cropped badge needs a `COUNT(crop_json)` column (3b). |
| `pairs`, `open(date:)` (`Session.load` + `Library.pairs`) | 109, 455–477 | `client.session(id:)`; the view model keeps `(stem, hasRAW, decision, crop, tilt, turns)` and resolves bytes through `client.image(sessionID:stem:variant:)`. |
| `session`, `currentDecision`/`currentCrop`/`currentTilt`/`currentQuarterTurns` | 115, 344–372 | In-memory snapshot + draft; no reference-typed `Session`. |
| `loadCurrent()`: `ExifReader.read`, `imageLoader.load` | 480–500 | Native; the URL comes from `client.image(.display)`. `PhotoRecord.exifJSON` replaces the per-photo read; ImageIO decode stays. |
| `refreshRow(_:)`/`refreshRows()` | 797–821 | Refetch the list for an unknown id or `.resync`, one session for the open one; `rev` suppresses our own echo. |
| `ServerSync.shared.invalidateStatuses()`, `watchSidecar()`/`reloadSidecar()`/`SidecarSignature`, `adoptRemoteStamps` | 289…1242, 646–706, 307–315 | Deleted; one `Task` over `client.changes()` replaces them, and the store's LWW owns stamps. |
| `mark`/`clearDecision`/`rotateQuarter`/`commitCrop`/`clearCrop`, `run()`+`persist`/`writeMerge`/`flushPersist`/`schedulePersist` | 738–901, 509–640 | One `[SessionChange]` batch per action (`at:` = action time) through `client.apply(changes:sessionID:)`, adopting the returned snapshot. The debounce and the merge disappear; undo/redo write a **new** stamp (an undo is a new last writer). |
| `session?.lastIndex` (cursor) | 715 | No store column: drop it or keep it in `AppDefaults`. |
| `observeRemoteChanges()`/`scheduleRemoteRow`/`drainDeferredRemoteUpdates` | 280–306, 771–791 | The one `client.changes()` task; the `bulkOperation` refresh guard stays. |
| `openInPreview`/`revealInFinder`, card detection, `PairRepair`, `emptySessions`/`removeEmptySessions`, `warmPreviews`/`discardPreviews`, `ImageLoader`, crop geometry, undo stacks, sheets, toasts | 1030–1048, 1324–1334, 1397–1455, 1275–1318, 1252–1270 | Stay native. The URL for the first two comes from `client.image`. **Gap:** removing an empty session leaves its store row; 3b adds `LibraryStore.discardSession(id:)`. |
| Views (`SessionsPane`, `InfoPane`, `FilmstripPane`, `ContentView`) | `SessionsPane:27`, `InfoPane:24–78`, `FilmstripPane:26–54`, `ContentView:81–97` | Field plumbing only (`id` vs `date`); no client calls in views. |
| `HeadlessCheck.swift --check` | 68–84 | 3c: read the store, or keep the disk read as a diagnostic. |

## Mac Finalize (3b) — the store is authoritative, Finalize still moves the files

The Mac's Finalize is not the server's: it writes `dump/` exports, moves rejects to the
macOS Trash, **suffixes** a colliding archive name instead of refusing it, and treats an
undecided photo as keep. So `LocalLibraryClient.finalize` runs `Finalize.runMultiPartial`
(the Mac's machinery, dump/Trash/suffix intact) and only the *queue and the session state*
come from the store, in this order:

1. Resolve id → `SessionRecord`; the folder Finalize moves is `record.folderName`.
   `Finalize.summarySnapshot` at sheet-open stays the consent baseline (`prepare` keeps
   the "changed since Finalize was opened" refusal).
2. **Claim first**: `store.beginFinalize` (`open` → `finalizing`). From here every edit
   and upload is refused, so nothing can arrive between the checks below and the moves.
3. `refuseStillArriving` — the server's declared-file check, moved out of `CoreFinalizer`
   into Core and shared by both hosts — runs right after the claim.
4. The Mac's undecided policy: undecided photos are keep. The store's count is reported,
   never a refusal.
5. Build the sidecar **from the store** and write it (`ServerFinalize.writeSidecar`).
   There is no sidecar → store merge and no "merge while open" step: after 3b the Mac no
   longer writes `.photocull.json`, and the one-time import already happened at
   `openInboxFolder`.
6. `Finalize.runMultiPartial` with the Mac's default hooks plus
   `beforeMoves: FinalizeQueue.stage(store:…)` (under the session lock, from the sidecar
   that run acts on) and `allMoved: FinalizeQueue.commit(store:…)` (`finalizing` →
   `finalized` + staged → `pending` in one transaction).
7. A refusal that moved nothing → `abandonFinalize`; a failure that may have moved files
   (`ServerFinalize.interrupted`) → `markRecovering`; then `FinalizeQueue.dropDerivedData`
   and publish `sessionFinalized` + `immichUpdated`.

## Immich on the Mac (3b) — one owner

The Mac's Finalize stages `immich_queue` rows through the **same** `FinalizeQueue`
hooks the server uses, from the same store-authoritative sidecar, so the Mac and a Home
Server cannot both claim the queue. The Mac then runs the shared `ImmichUploader` (one
per library root) instead of `ImmichUploads`: `ImmichUpload.prepareEdits`/`attachEdits`
and `ImmichUploads.enqueue(dates:)` go away, and `ImmichUploads` goes in 3c. Existing
`~/.photocull-immich/` records are not migrated silently: `LegacyImmichQueue` reports
them and `--immich-requeue-archive-date` re-queues one date into the store queue.

Archive names are Finalize's, not the source file's: the Mac suffixes a collision
(`IMG_0001_2.JPG`), so a row named after the inbox file would point at a file that is not
in the archive. `Finalize.run` plans every `jpgDst`/`rawDst` **before** it calls
`beforeMoves` (that is the same map `FinalizeResult.archivedNames` reports afterwards), so
`FinalizePreparation` carries the planned archive name per source and `FinalizeQueue.stage`
takes the row's `archive_path` and `capture_mtime` from that map. Nothing is staged in
`allMoved`: the commit hook has to stay a single transaction, and a planned destination is
never replaced by another file.

## Home-server sync on the Mac (3c)

The Mac's legacy date-addressed sync (`ServerSync`/`DecisionSync`/`SyncClient`) already
cannot work against this branch's server: Slice 2a moved culling to session-id routes
(`POST /api/sessions/{id}/changes`), while that client still speaks the old date/sidecar
routes. 3c therefore **hides and disables that entry point** with a message that says it is
replaced by the unified host (Slice 4), rather than pretending a sync happened. Nothing
that works on this branch today is removed: the embedded server, remote culling, v2
uploads, the Immich queue and Finalize all stay.

## Slices

- **3a (landed):** the protocol, `LocalLibraryClient` (list/detail/write/image/ingest/
  change stream with `.resync`, Finalize stubbed with `TODO(3b)`), the shared-bus wiring,
  `InboxReconcile.syncInbox`, per-session `cullCounts`/`uploadProgress`, the two-folder
  root gate shared with `PCConfig.validate`. Tests: `PhotoCullTests --suite
  LocalLibraryClient` (74 checks).
- **3b:** AppState on the client (the map above), the entry-point wiring, Mac Finalize and
  the Immich queue ownership as above, `discardSession`, cropped count, fixture checks with
  a stub client. Then `scripts/check-all.sh --with-fixture-startup`.
- **3c:** delete what nothing calls any more: `SessionStore` writes, the `.photocull.json`
  writer, sidecar polling, `ServerSync`/`DecisionSync`/`SyncClient`, `ImmichUpload`/
  `ImmichArchive`, plus docs (§6 of ARCHITECTURE).
