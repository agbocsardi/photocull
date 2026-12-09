# Slice 3 plan — the Mac on `LibraryClient`

Status: **3a landed (2026-12-11), 3b/3c next.** Design spec: [ARCHITECTURE.md](ARCHITECTURE.md)
§1, §2, §4.1, §4.3. This note is the map for 3b/3c; it does not describe AppState code
that exists yet.

## Where things live, and why

| Piece | Target | Why |
|---|---|---|
| `LibraryClient` + `LibrarySessionSummary`/`Snapshot`, `LibraryImageVariant`, `LibraryChange`, `LibraryFinalizeRequest/Outcome`, `LibraryClientError` | `PhotoCullCore/LibraryClient.swift` | The app's headless check harness compiles every `Sources/PhotoCullApp` source against **Core only** (`scripts/lib/check-build.sh`: `APP_SOURCES`, no Host), so a protocol AppState imports must be in Core. It is also mode-agnostic: nothing here knows HTTP or the embedded server. |
| `LocalLibraryClient` | `PhotoCullHost/LocalLibraryClient.swift` | Needs `CullEventBus` (Server) — the bus the embedded `CullServerHost` serves `/api/events` from — and belongs beside the other store-backed host code (`LibraryCullBackend`, `CoreFinalizer`). `swift run`/DMG builds link it; the App checks don't, which is why AppState may not import Host. |
| `RemoteLibraryClient` (Slice 4) | `PhotoCullHost` | Same reason; it is `URLSession` + a client database, no AppKit. |
| Root gate | `LibraryMode.requireLibraryRoot(_:mode:)` | Next to the gate it enforces. DEV → `devContains` (the rule `PCConfig.validate`/`loadDev` already apply); REAL → everything *except* the dev root; FIXTURE → everything except the dev root and real data (`~/Pictures/PhotoCull`, `~/.config/photocull`). Called in `LocalLibraryClient.init` **before** `LibraryStore(root:)`, which would otherwise create `<root>/.photocull/`. |

Wiring (3b): one `CullEventBus` per process, created in `PhotoCullApp.swift`'s wiring
alongside `RemoteCullWiring`, handed to **both** `CullServerHost(events:)` and
`LocalLibraryClient(cfg:events:mode:)`. `LocalLibraryClient` publishes every write it
commits and subscribes to the same bus, so a phone `POST /changes` arrives in the Mac UI
as `LibraryChange.sessionChanged(id:rev:)` and a Mac decision appears on the phone's SSE
stream — no 1 s sidecar poll. `StartupConfiguration.makeAppState()` must move into that
entry-point file (or take the client as a parameter) because it cannot build a Host type
in the harness; the fixture checks then pass a test-local stub client (Core protocol only).

## AppState → `LibraryClient` map (`Sources/PhotoCullApp/AppState.swift`)

Reads, all synchronous today against `Library`/`Session` on disk:

| Today | Line | Becomes |
|---|---|---|
| `sessions` (`[SessionRow]`), `reloadLibrary()` | 104, 382–384 | `client.sessions()` → `[LibrarySessionSummary]`; rows key on `session.id`, `session.date` is display only; `FolderStatus` derived from `counts`, cropped badge needs a `COUNT(crop_json)` column (3b, one line in `LibraryStoreQueries.cullCounts`). |
| `pairs: [FilePair]`, `open(date:)` via `Session.load` + `Library.pairs` | 109, 455–477 | `client.session(id:)` → `LibrarySessionSnapshot`; the view model keeps `(stem, hasRAW, decision, crop, tilt, turns)` and resolves bytes lazily through `client.image(sessionID:stem:variant:)`. |
| `session: Session?`, `currentDecision`/`currentCrop`/`currentTilt`/`currentQuarterTurns` | 115, 344–372 | In-memory snapshot + draft; no reference-typed `Session`. |
| `loadCurrent()`: `ExifReader.read(pair.jpg)`, `imageLoader.load` | 480–500 | Native; the URL comes from `client.image(.display)`. `PhotoRecord.exifJSON` (already cached by the host) can replace the per-photo `ExifReader` read; ImageIO decode stays. |
| `refreshRow(_:)`/`refreshRows()` | 797–821 | Refetch `client.sessions()` for a `.sessionChanged` whose id the UI does not hold, or one session for the open one; `rev` in the UI suppresses its own echo. |
| `ServerSync.shared.invalidateStatuses()` | 289, 580, 597, 615, 696, 1242 | Deleted with `ServerSync` (3c). |
| `watchSidecar()`/`reloadSidecar()`/`SidecarSignature` | 646–706 | Deleted; a `LibraryChange` task replaces them (`adoptRemoteStamps` 307–315 also goes — the store's LWW owns stamps). |

Writes, all currently `Session` mutation + `SessionStore.merge`:

| Today | Line | Becomes |
|---|---|---|
| `mark`/`clearDecision`/`rotateQuarter`/`commitCrop`/`clearCrop` | 738, 755, 851–901 | Build `[SessionChange]` (`at:` = action time), `client.apply(changes:sessionID:)`, adopt the returned authoritative snapshot. |
| `run()` + `persist`/`writeMerge`/`flushPersist`/`schedulePersist` | 509–553, 565–640 | The debounce and the merge disappear: each action is one `apply`. Undo/redo keep their stacks but must write a **new** stamp per step (an undo is a new last-writer, not a lower one). |
| `session?.lastIndex` (cursor) | 715 | No store column. Either drop it or keep it in `AppDefaults`; Finalize's sidecar keeps its own `last_index` untouched. |
| `observeRemoteChanges()`/`scheduleRemoteRow`/`drainDeferredRemoteUpdates` | 280–306, 771–791 | One `Task` over `client.changes()`; bulk operations still defer the refresh (`bulkOperation` guard stays). |

Non-library behaviour, unchanged:

| Today | Line | Stays |
|---|---|---|
| `openInPreview`/`revealInFinder` | 1030–1048 | Native `NSWorkspace`; the URL is `client.image(…, .original/.display)`. |
| `beginIngest` card detection (`Ingest.detectSDCards`) | 1324–1334 | Native (`/Volumes/*/DCIM` scan + the sheet). |
| `PairRepair.plan/apply` | 1397–1455 | Native renames; afterwards `client.sessions()` re-reconciles the renamed files into `photos`. |
| `Finalize.emptySessions`/`removeEmptySessions` | 1275–1318 | Native folder removal; **gap**: the store keeps the session row (reconcile reports `folderMissing`). 3b adds `LibraryStore.discardSession(id:)` (only for a session whose folder is gone and which has no photos) so the row leaves the list. |
| `warmPreviews`/`discardPreviews` | 1252–1270 | Native derived-data policy (`PreviewStore`); a finalized date's cache is disposable. |
| `ImageLoader`, `ThumbnailStore`, crop geometry, undo stacks, sheets, toasts | throughout | Untouched. |
| `SessionsPane`/`InfoPane`/`FilmstripPane`/`ContentView` reads of `app.sessions`/`app.pairs` | `SessionsPane:27`, `InfoPane:24–78`, `FilmstripPane:26–54`, `ContentView:81–97` | Only field plumbing (`id` vs `date`); no client calls in views. |
| `HeadlessCheck.swift` `--check` | `HeadlessCheck.swift:68–84` | 3c decides: read the store, or keep the disk read as a diagnostic. |

## Ingest

`LocalLibraryClient.ingest(source:progress:)` runs `Ingest.run` on a system thread (its
own `DispatchQueue`, like AppState's bulk helpers), then for every folder it wrote calls
`LibraryStore.openInboxFolder` (one-time `.photocull.json` import) + `InboxReconcile`, and
publishes `sessionUpdated(id:rev:)` per session. Ingest therefore creates the sessions —
AppState no longer has to rescan the inbox to discover them, and a new session id is the
signal a listener needs to refetch its list. AppState keeps the card detection, the
progress throttle and the toast.

## Mac Finalize (3b) — the store is authoritative, Finalize still moves the files

The Mac's Finalize is not the server's: it writes `dump/` exports, moves rejects to the
macOS Trash, **suffixes** a colliding archive name instead of refusing it, treats an
undecided photo as keep instead of refusing, and its Immich render pass reports through
AppState's toast. So `LocalLibraryClient.finalize` runs `Finalize.runMultiPartial`
(the Mac's existing machinery, `dump`/`Trash`/suffix intact) and only the *queue and the
session state* come from the store — the same shape `CoreFinalizer` uses:

1. Resolve id → `SessionRecord`; the folder Finalize moves is `record.folderName`.
2. `Finalize.summarySnapshot` at sheet-open (native, unchanged) is the consent baseline,
    passed in the request; the run's `prepare` hook keeps the existing "changed since
    Finalize was opened" refusal.
3. `store.beginFinalize` (`open` → `finalizing`): from here every edit/upload is refused.
4. Merge sidecar ↔ store while still `open` (`CoreFinalizer.mergeSidecar`: sidecar fields
    stamped later are pushed through `applyChanges`), then write the merged state with
    `ServerFinalize.writeSidecar` (`SessionStore.merge` under the folder lock). This is
    the one piece to **extract from `CoreFinalizer` into `PhotoCullCore`** and share, not
    copy. Undecided photos are *not* refused (Mac policy) — the store's count is only
    reported.
5. `Finalize.runMultiPartial` with the Mac's default hooks plus
    `beforeMoves: FinalizeQueue.stage(store:…)` (rows built from the sidecar + pairs about
    to move, under the lock) and `allMoved: FinalizeQueue.commit(store:…)` (`finalizing` →
    `finalized` + staged→pending in one transaction). `FinalizeQueue` is already in
    `PhotoCullHost`; only `immichConfigured` decides whether rows are staged.
6. A refusal that moved nothing → `abandonFinalize`; a failure that may have moved files
    (`ServerFinalize.interrupted`) → `markRecovering`; `FinalizeQueue.dropDerivedData`
    afterwards. Then publish `sessionFinalized` + `immichUpdated`.
7. Immich: keep `ImmichUploads.prepareEdits`/`attachEdits` around the call (renders of
    edited keepers, keyed by `result.archivedNames`); `ImmichUploads.enqueue(dates:)` goes
    away — the store's queue rows are committed by step 5.

## Slices

- **3a (this commit):** the protocol, `LocalLibraryClient` (list/detail/write/image/ingest/
  change stream, Finalize stubbed with `TODO(3b)`), the shared-bus wiring through
  `CullServerHost(events:)`, `InboxReconcile.syncInbox` shared with the server, per-session
  `cullCounts`/`uploadProgress`, `LibraryMode.requireLibraryRoot`. Tests:
  `PhotoCullTests --suite LocalLibraryClient` (57 checks) — reconcile + sidecar import,
  stamped write bumping `rev` and appearing on the stream, a `LibraryCullBackend` write on
  the same store/bus reaching the client, refused roots creating nothing.
- **3b:** AppState on the client (the tables above), the entry-point wiring, Mac Finalize
  as described, `discardSession`, cropped count, fixture checks with a stub client. Then
  `scripts/check-all.sh --with-fixture-startup`.
- **3c:** delete the disk paths nothing calls any more: `SessionStore` writes,
  `.photocull.json` writer, sidecar polling, `ServerSync`, `DecisionSync`, `SyncClient`,
  `ImmichUpload`/`ImmichArchive`, plus docs (§6 of ARCHITECTURE).
