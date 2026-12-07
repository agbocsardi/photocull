# Deep State-Machine & Code-Quality Audit — TODO

Audited at `8d03a59` using `pi/openai-codex/gpt-6.2-sol` (state machine: Mac App, Core/Finalize/Sync/Immich, PWA) and `pi/claude-code/claude-opus-5-5` (code quality: App/Host/Server/Immich, Core/Image Pipeline/PWA).

## Group 1 — Data Safety, Gates & Finalize
- [x] **1.1 DEV Finalize symlink escape**: Checked `devRoot/{inbox,archive,dump}` in `LibraryMode.requireSafeDevRoot()`, and pinned `archive`/`dump` roots in `Finalize.swift` with `ensureChildDirectory` instead of canonicalizing `<date>`.
- [x] **1.2 Finalize consent binding**: Added `FinalizeConsentSnapshot` + `Finalize.summarySnapshot`; `AppState.confirmFinalize` verifies reviewed decisions & file identities under the Finalize lock before moving anything.
- [x] **1.3 Cross-volume & edited-JPEG durability**: `ImagePipeline.export` now writes durably via `FinalizeDirectory.writeAtomic`; `Finalize.copyRegularFile` verifies `S_IFREG` + same object via `fstat` and uses `PosixIO.writeAll`; `EXDEV` paths in `copyClaimed` and `promoteEditedJPEG` use `copyRegularFile` + directory `fsync` before unlinking.
- [x] **1.4 Ingest collision & RAW pairing safety**: `Ingest.sameFile` now compares file bytes via `PosixIO.filesIdentical`; Phase 1 groups captures by `(date, sourceDir, upperStem)` so JPG+RAW from the same folder share one collision suffix.
- [x] **1.5 Pair Repair ambiguity & case-fold safety**: `PairRepair.plan` buckets by folded key (no `Dictionary(uniqueKeysWithValues:)` trap), counts eligible candidates per target stem and marks multi-RAW targets `.ambiguous`; `apply` logs partial renames in `defer`.
- [x] **1.6 Out-of-range tilt normalization**: Clamped tilt to `[-45, 45]` in `Session.decode`, `Session.setTilt`, `Finalize.edit`, and `ImmichEdits.plan`/`isEdited`.

## Group 2 — Sync, "Safe to wipe" & Server State Machine
- [x] **2.1 "Safe to wipe" revision & identity verification**: Added `statusRevision` gating in `ServerSync`; `SyncClient` revalidates every local file's `SyncHash.stamp` against the verified manifest entry and requires BOTH Mac & server agreement (`intersection`) to exempt a rejected RAW.
- [x] **2.2 Server Finalize vs Manifest PUT & changes lock**: `SyncStore.saveManifest` rechecks `refuseFinalized` + `sessionDir.verifyVisible()` under both locks; `CoreCullBackend.applyChanges` checks `SyncStore.refuseFinalized`.
- [x] **2.3 Sync stamps & clock skew**: `Session.nextStamp` allocates monotonic local stamps above any stored future stamp; `Session.merged` & `apply` deterministically tie-break equal non-zero stamps so peers converge.
- [x] **2.4 Phone server lifecycle serialization & token reset**: Serialized `CullServerHost` `start`/`reconfigure`/`stop` around `desired` state with post-`await` rechecks; removed destructive pre-delete in `RemoteTokenStore.regenerate()` and preserved working token on Keychain save failure in `RemoteCull.resetPairing()`.

## Group 3 — Immich Reliability & Shared Logic
- [x] **3.1 Shared `PhotoCullImmich` helpers**: Added `ImmichHelpers.swift` (`ImmichOrigin`, `ImmichFailure`, `ImmichSourceProbe`, `ImmichSecret`) and delegated `ServeGate`, `ImmichHandoff`, `ImmichArchive`, and `ImmichReport` to it.
- [x] **3.2 `ImmichEdits.rekey` two-phase exclusive rename**: Replaced single-phase `renameat` with two-phase `exclusiveRename` through unique `.rekey-*.jpg` temp names.
- [x] **3.3 Server Finalize → Immich scheduling visibility & concurrency**: Protected `ImmichHandoff` `task` and `unqueuedDates` with `NSLock`, surfaced failed enqueues in `health()` (plus `ImmichQueue.fail` attempt), and reused one `AsyncStream` iterator in `run()`.
- [x] **3.4 Mac Immich retry batch scoping & duplicate JPG prevention**: Added `dateRevision` + active archive check in `ImmichUpload.run` so in-flight passes don't drop newly finalized work or cross-library dates; both Mac and Server drop renders *before* uploading fallback originals.

## Group 4 — Mac App UI, Edits, Caches & Responsiveness
- [x] **4.1 Image cache revision keying & invalidation**: Included file `ino:size:mtime` in `ImageCache.key(url:maxPixel:)` when present on disk, and invalidated `imageLoader` + `thumbs` in `finishFileOperation` and `updateConfig`.
- [x] **4.2 Bulk operation sidecar poll & sidebar deferral**: `watchSidecar` advances `seen` only after `reloadSidecar()` runs; `scheduleRemoteRow` retains dates while `bulkOperation != nil` and `drainDeferredRemoteUpdates()` drains both when bulk ownership ends (including Cancel).
- [x] **4.3 Undo/redo persistence & per-field scoping**: `undo()`/`redo()` roll back in-memory mutation and keep history intact if `persist` fails; `commitCrop()` diffs against opening `cropBase` so untouched fields aren't stamped; `reloadSidecar()` closes an open crop draft if the photo rotated remotely.
- [x] **4.4 Crop presets, aspect lock, pan & library-switch cleanup**: Presets account for `currentQuarterTurns`; `CropOverlay` locks `.original` and clamps locked dimensions together at bounds; `CanvasState.dragStartPan` makes pan cumulative; `enterCropMode` resets zoom/pan; `clearActiveSession` clears crop/draft state and `updateConfig` guards `!cropMode`.
- [x] **4.5 Keyboard dispatch priority & shifted commands**: Modal sheets take priority over Cmd-Z and command mode; presenting a modal exits command mode; `:F`/`:I`/`:R` and `J`/`K` match `key.shift`.
- [x] **4.6 Main-actor I/O & compiler warning**: Moved `Ingest.detectSDCards()` (`beginIngest`) and `Finalize.emptySessions` (`beginRemoveEmptySessions`) off the main actor via `onNativeQueue`; fixed Swift 6 `#ImplicitStrongCapture` warning in `ContentView.swift`.

## Group 5 — PWA Client State Machine & Service Worker
- [x] **5.1 Atomic IDB ack, overlay separation & cross-tab sync**: Single-tx `resolveSent` returning acknowledged records; structured JSON compound keys; `serverSession` vs projected `session` with `recomputeSession()`; rollback on IDB write failure; `BroadcastChannel` cross-tab outbox sync.
- [x] **5.2 Bounded batching, per-record isolation & startup drain**: Chunked POSTs (≤500 changes, <900 KB); binary-split on 400 to isolate bad records; server `normalizedCrop` clamps finite values like Core/PWA; startup kicks outbox drain when pending > 0.
- [x] **5.3 Gesture binding, crop draft isolation, focus & preview recovery**: Swipe gestures bound to `(date, stem)` and cancelled on navigation/crop/multi-touch/`lostpointercapture`; crop draft diffs against opening snapshot and closes on remote rotation; `resizedCrop` clamps locked ratio together at bounds; focused editor buttons keep Enter/Space; `showSessions` bumps route serial; preview retries on recovery; observed server stamps seed `lastAt`.
- [x] **5.4 Finalized UX, unpair disposal & SW cache hygiene**: Preserved `finalized: true` on `ApiError` and disabled editing on terminal 404/finalized; added `Sync.dispose()`, `authGen` guards, `clearTokenIfMatches`, and worker preview cache clear on unpair; bumped `SHELL_CACHE` to `v4`, required full precache before `skipWaiting`, and honored explicit `Authorization` headers in `sw.js`.

## Group 6 — Core, Image Pipeline & Contract Code Quality
- [x] **6.1 Shared POSIX safe-I/O helpers & descriptor-pinned listing**: Added `PosixIO.swift` (`writeAll` with `written == 0` guard, `readAll`, `fsyncFD`, `filesIdentical`, `FinalizeDirectory.entryNames`/`readRegular`/`writeAtomic`); validated cached preview JPEG bytes in `PreviewStore.cachedPreviewData`.
- [x] **6.2 Server/host contract hardening**: Clamped finite crops in `CullServer.normalizedCrop`, exposed `SyncStore.refuseFinalized` for `CoreCullBackend`. (Optional follow-up refactor: typed `SyncFileStatus.State` enum, extracting `CropRect` into a shared micro-target, and splitting `pwa/app.js` into sub-modules.)
- [x] **6.3 Image pipeline FFI & zero-copy**: Added compile-time ABI layout asserts in Rust (`image-core/src/ffi.rs`) and C (`Sources/CPhotoCullImage/image_core.c`), and switched `PhotoCullImage.take` to zero-copy `Data(bytesNoCopy:)`.
