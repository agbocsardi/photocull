# Slice 3 plan — the Mac on `LibraryClient`

Status: **3a, 3b and 3c landed (2026-12-11).** Design spec:
[ARCHITECTURE.md](ARCHITECTURE.md) §1, §2, §4.1, §4.3. This note is the map for 3b/3c;
the deviations the implementation found are listed under "3b: what landed" at the end.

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

The implementation notes for each row are in "3b: what landed" at the end.

| Today | Line | Becomes |
|---|---|---|
| `sessions`/`reloadLibrary()` | 104, 382–384 | `client.sessions()`; the row's `date` is the session's **folder name** (what the owner sees), with a folder→id map beside it; `FolderStatus` from `counts`; the crop badge comes from the new `COUNT(crop_json)` rollup. |
| `pairs`, `open(date:)` (`Session.load` + `Library.pairs`) | 109, 455–477 | `client.session(id:)`; the snapshot now carries each photo's display asset (`assets`), so a session open is one call rather than one per photo, and the view model keeps `(stem, hasRAW, decision, crop, tilt, turns)` in memory. |
| `session`, `currentDecision`/`currentCrop`/`currentTilt`/`currentQuarterTurns` | 115, 344–372 | In-memory snapshot + draft; no reference-typed `Session`. |
| `loadCurrent()`: `ExifReader.read`, `imageLoader.load` | 480–500 | Native; the URL comes from `client.image(.display)`. `PhotoRecord.exifJSON` replaces the per-photo read; ImageIO decode stays. |
| `refreshRow(_:)`/`refreshRows()` | 797–821 | Refetch the list for an unknown id or `.resync`, one session for the open one; `rev` suppresses our own echo. |
| `ServerSync.shared.invalidateStatuses()`, `watchSidecar()`/`reloadSidecar()`/`SidecarSignature`, `adoptRemoteStamps` | 289…1242, 646–706, 307–315 | Deleted; one `Task` over `client.changes()` replaces them, and the store's LWW owns stamps. |
| `mark`/`clearDecision`/`rotateQuarter`/`commitCrop`/`clearCrop`, `run()`+`persist`/`writeMerge`/`flushPersist`/`schedulePersist` | 738–901, 509–640 | One `[SessionChange]` batch per action (`at:` = action time) through `client.apply(changes:sessionID:)`, adopting the returned snapshot. The debounce and the merge disappear; undo/redo write a **new** stamp (an undo is a new last writer). |
| `session?.lastIndex` (cursor) | 715 | No store column: `AppDefaults`, keyed by **library root + folder name** so two libraries with a folder of the same name never share a cursor; a fixture launch keeps it in memory only. A legacy sidecar's `last_index` is not imported. |
| `observeRemoteChanges()`/`scheduleRemoteRow`/`drainDeferredRemoteUpdates` | 280–306, 771–791 | The one `client.changes()` task; the `bulkOperation` refresh guard stays. |
| `openInPreview`/`revealInFinder`, card detection, `PairRepair`, `emptySessions`/`removeEmptySessions`, `warmPreviews`/`discardPreviews`, `ImageLoader`, crop geometry, undo stacks, sheets, toasts | 1030–1048, 1324–1334, 1397–1455, 1275–1318, 1252–1270 | Stay native. The URL for the first two comes from the snapshot's asset. Removing an empty session now also calls `client.discardSessions(ids:)`, which drops the row through the new `LibraryStore.discardSession(id:)`. |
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
5. Read the `Session` **from the store** (`FinalizeStorePolicy.session`) and hand it to
   Finalize directly; no sidecar is written. There is no sidecar → store merge and no "merge while open" step: after 3b the Mac no
   longer writes `.photocull.json`, and the one-time import already happened at
   `openInboxFolder`.
6. `Finalize.runMultiPartial` with the Mac's default hooks plus
   `beforeMoves: FinalizeQueue.stage(store:…)` (under the session lock, from the state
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
- **3b (landed):** AppState on the client (the map above), the entry-point wiring, Mac
  Finalize and the Immich queue ownership as above, `discardSession`, cropped count,
  fixture checks with a store-backed test client. `scripts/check-all.sh
  --with-fixture-startup` passes.
- **3c (landed):** deleted what nothing called any more: `SessionStore`'s remote-change applier and stamp-alignment writers (the finalize write-through stays), `ServerSync`/`DecisionSync`/`SyncClient` and the status badges that read them (the Settings tab is now a "Home Server" placeholder), `ImmichUpload`/`ImmichArchive`'s pass, retry list and archive scanner (the settings state and the address/mode gate stay), and `HeadlessCheck`'s sidecar read is now a labelled diagnostic. `/api/sync` and `CoreSyncReceiver` stay until Slice 5c; `photocull-serve` still registers them.

## 3b: what landed, and where the plan was wrong

**Fixed in the plan.** `AppState` opens a session with **one** client call, not one per
photo: `LibrarySessionSnapshot` carries a display `asset` per stem, because
`image(sessionID:stem:variant:)` per photo would open one SQLite connection per photo
(N for a session, on the main thread) — the same reason a remote client would want the
URLs in the snapshot rather than N requests.

**The sidebar keeps the folder name as its key.** The plan suggested keying rows on
`session.id`; every view already keys on the folder name the owner reads, and the store's
ids are opaque. `AppState` keeps a `folder → id` map instead, so `SessionsPane`,
`MenuBarView` and `FilmstripPane` needed no changes and `open(date:)` stayed the same call.

**Consent needs a type in the protocol.** The "changed since Finalize was opened" refusal
is a Mac behaviour the plan wants kept, so `LibraryFinalizeRequest` carries the sheet's
`FinalizeConsentSnapshot` (now public) and the client checks it inside Finalize's `prepare`
hook, after the claim and before any destination exists. `finalizeSummary(sessionIDs:)`
serves both the sheet's numbers and that baseline from the store, so opening the sheet no
longer reads a stale sidecar either.

**Shared, not copied.** `FinalizeStorePolicy` (Core) is the one still-arriving check, the
one "sidecar built from the store", and the one store-based summary; `CoreFinalizer` and
`LocalLibraryClient` both call it. `FinalizePreparation.plannedArchiveNames` is filled by
`Finalize.run` right before `beforeMoves`, so `FinalizeQueue.stage` names the file the
archive really holds even when Finalize suffixed it. `ServerFinalize.run`'s `beforeMoves`
now hands the preparation rather than three of its fields.

**A session whose folder is gone is not listed.** `sessions()` hides an `open`/`recovering`
session with no folder on disk (the store row stays). The old UI scanned the disk and
would have dropped it; without this a folder the owner deleted stayed in the sidebar
forever.

**Immich on the Mac.** `ImmichUpload.prepareEdits`/`attachEdits`/`enqueue` are deleted:
Finalize stages the rows and commits them `pending`, and the entry point starts one
`ImmichUploader` for the library root (kicked with the new `ImmichUploader.kick()` when a
run commits). `FinalizeOperationChecks`' finalize hooks travel with the client, because
Finalize is the library's work now, not the window's.

**The app check harness.** `Tests/App/TestLibraryClient.swift` is a Core-only,
store-backed stand-in for `LocalLibraryClient`: the harness compiles app sources against
Core only, so a `LocalLibraryClient`-shaped client cannot link there. It covers AppState's
side of the seam (stamped writes into the store, the change stream, the sheet from the
store); the mode gate, shared bus, ingest reporting, Immich staging and the store-finalize
order stay with the real client's suites (`--suite LocalLibraryClient`, `--suite
MacFinalize`). A phone write reaching AppState is checked at both levels: the Host suite
drives a real `CullServer` backend into the client's stream, and the App suite publishes
the same event into the window.

**Deferred to 3c.** `ServerSync.shared.invalidateStatuses()` calls are gone from AppState
(as the plan says), so the sidebar's "safe to wipe" badge can be stale until that entry
point is hidden — it cannot work against this branch's server anyway. `ImmichUploads`
still holds the Mac's Immich settings, the Keychain key and a legacy retry list whose pass
only the owner's Retry button starts. 3c removed the entry point and the retry list; the
settings state and the address/mode gate stay.
