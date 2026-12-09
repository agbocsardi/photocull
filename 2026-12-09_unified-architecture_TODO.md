# Unified Client-Server Architecture — Migration TODO

Design spec: `docs/ARCHITECTURE.md`.
Hard safety rules: `AGENTS.md` (never touch `~/Pictures` or `~/.config/photocull`; verify with `find ~/Pictures/PhotoCull ~/.config/photocull -newer <marker>` after startup/storage changes; build with `--build-system native`).

## Slice 0 — Remove obsolete Mac→Server edit-render uploads
- [x] Delete `PUT/DELETE /api/sync/sessions/{date}/edits/{stem}`, `X-Photocull-Edit-Rotation`, and edit-upload handling in `CullServer`, `CoreSyncReceiver`, and `SyncStore`
- [x] Delete `SyncClient.syncEdits`, `EditFingerprint`, and `.edits.json` cache logic
- [x] Simplify `CoreFinalizer` to always render edited keepers on the server via `image-core` (no Mac-upload fallback)
- [x] Verify macOS (`scripts/test.sh`, `PhotoCull` build) and pinned `swift:6.2-noble` Linux `photocull-serve` build

## Slice 1 — `CSQLite` + `LibraryStore` in `PhotoCullCore`
- [x] Add `Sources/CSQLite` target with vendored SQLite amalgamation (`sqlite3.c` / `sqlite3.h`, WAL + FTS off / minimal flags) so macOS and static Linux Docker builds share the exact same SQLite with zero system deps
- [x] Add thin, typed Swift SQLite wrapper (prepared statements, transactions, `busy_timeout`, WAL pragma, foreign keys)
- [x] Implement `LibraryStore` schema (`sessions`, `photos`, `decisions`, `immich_queue`, schema versioning/migrations) under `<root>/.photocull/state.db`
- [x] Implement disk reconciliation (`inbox/` ↔ `photos` table) preserving decisions when files change/disappear and invalidating previews/EXIF on `(size, mtime)` change
- [ ] Implement one-time `.photocull.json` auto-import (including pre-stamp decisions) when opening an inbox folder not yet tracked in `state.db`
- [x] Implement atomic session state transitions (`open` → `finalizing` → `finalized` + `immich_queue` insert; `recovering` on crash journal detection)
- [ ] Add `PhotoCullTests` coverage for `LibraryStore` (WAL concurrency, LWW merge, disk reconcile, one-time sidecar import, crash/recovering guard) and verify macOS + Linux builds

## Slice 2 — `photocull-serve` + HTTP API v2
- [x] Add EXIF summary extraction to `image-core` / `PhotoCullCore` (using `kamadak-exif`) so Linux servers populate `photos.exif_json`
- [ ] Migrate `CoreCullBackend`, `CoreSyncReceiver`, and `CoreFinalizer` to `LibraryStore` (session IDs instead of bare date keys; monotonic `rev`; `recovering` 409 guard)
- [ ] Add API v2 routes to `CullServer`:
  - `GET /api/sessions/{id}/photos/{stem}/original` (verified full-res JPG, ETag/304/immutable)
  - `POST /api/uploads/sessions` + `GET /api/uploads/sessions/{id}` + `PUT .../previews/{stem}` + `PUT .../files/{name}?offset=N`
  - `GET /api/events` (SSE stream for live session/upload/Immich updates)
  - `GET /api/immich/status` and `POST /api/immich/retry`
- [ ] Replace file-based `ImmichQueue` / `ImmichHandoff` with unified SQLite-backed `ImmichUploader` (per-file status, `immich_asset_id` capture, on-demand `image-core` render for JPG-only edited keepers, DEV loopback safety gate)
- [ ] End-to-end DEV validation of `photocull-serve` in `swift:6.2-noble` Docker container + `HOME-SERVER.md` update

## Slice 3 — Local Mac on `LibraryStore` + `LibraryClient` protocol
- [ ] Define `LibraryClient` protocol in `PhotoCullApp` (sessions list, session detail, preview/original image access, decision/edit writes, ingest, finalize, live change stream)
- [ ] Implement `LocalLibraryClient` backed by `LibraryStore` + unified `ImmichUploader`
- [ ] Refactor `AppState` to drive all UI state through `LibraryClient`
- [ ] Remove `.photocull.json` writes, `SessionStore` flock retry loops, and `AppState`'s 1-second sidecar polling timer (embedded `CullServer` notifies `LocalLibraryClient` directly in-process)
- [ ] Verify `scripts/check-all.sh --with-fixture-startup` and real-data isolation

## Slice 4 — `RemoteLibraryClient` (Home Server mode on Mac)
- [ ] Implement `RemoteClientStore` (`~/Library/Caches/PhotoCull/remote/<mode>/client.db`: `spool_sessions`, `spool_files`, `outbox`, `cache_index`)
- [ ] Implement offline-capable SD-card ingest into local spool (recording ingest-time `sha256` + `(size, mtime)`)
- [ ] Implement background uploader (`previews → JPGs → non-rejected RAWs`, never uploading a RAW before its paired JPG is verified, pausing on spool tamper/missing file)
- [ ] Implement tiered eviction:
  - Immediate RAW deletion upon server SHA-256 verification
  - Bounded LRU cache (default 2 GB, configurable) for verified full-res JPGs, with `(size, mtime, sha256)` validation and on-demand `GET .../original` re-fetch
  - Open-session 2048 px preview cache, purged immediately on server Finalize
- [ ] Implement change outbox (optimistic UI, flush via `POST /changes`, delete on `200 OK`) + SSE listener (`GET /api/events`) with `rev`-poll fallback
- [ ] Wire Mac Finalize sheet to `POST /api/sessions/{id}/finalize` in Home Server mode
- [ ] End-to-end DEV validation: offline ingest + cull on Mac → reconnect → upload + RAW eviction → concurrent Phone PWA cull → Finalize from Mac → Immich hand-off

## Slice 5 — Settings UX, PWA v2, and legacy cleanup
- [ ] Simplify `SettingsView` into mutually exclusive **Local Library** vs. **Home Server** modes (hide conflicting tabs/controls per mode; add LRU cache size control and Immich retry UI)
- [ ] Update `pwa/` for API v2 (`session_id`, EXIF display, SSE live updates, `recovering` state handling)
- [ ] Delete legacy code: `SyncStore.swift`, `SyncLedger.swift`, `SyncClient.swift`, `DecisionSync.swift`, `ServerSync.swift`, `ImmichArchive.swift`, `ImmichUpload.swift`, `SessionStore.swift`, and obsolete `2026-11-20_remote-cull_TODO.md`
- [ ] Update `README.md`, `docs/CORE-SPEC.md`, `docs/HOME-SERVER.md`, and `docs/REMOTE-CULL.md`
- [ ] Run full verification: `scripts/check-all.sh --with-fixture-startup`, pinned Linux Docker build, and real-data isolation check

## Log

### 2026-12-09 (Slice 1c)
- Disk reconciliation (`Sources/PhotoCullCore/InboxReconcile.swift`): `InboxReconcile.reconcile(store:sessionID:folder:jpgExtensions:rawExtensions:)` plus `reconcile(store:sessionID:config:)`, which resolves `inbox/<folderName>` from the session. One pass scans the folder with `FilePairs.scan` (same pairing as the app, orphan RAWs kept as RAW-only stems) and, per stem, inserts, rewrites, leaves alone or deletes: a stem whose file name/size/mtime all match writes **nothing** (no `rev` bump, no cache loss); a changed file drops its `*_sha256` and the stem's `preview_etag`/`exif_json` (both describe the old bytes, possibly of the RAW's embedded JPEG); a stem with no files left is deleted, a folder that is gone is reported as `folderMissing` and left intact, and `decisions` is never written, so a stem that disappears and returns keeps its culling. A row that is only *declared* (both members `missing`/`partial`, i.e. an upload still in staging) is never deleted by a scan. Writes go through `upsertPhoto`/`deletePhoto`, so each row is its own `BEGIN IMMEDIATE` transaction that re-checks the session is `open` and skips an identical row; two connections reconciling the same folder converge (tested) instead of racing, and a `finalizing` session is refused before any row is touched.
- New `InboxReconcile` suite (90 checks, temp dirs only): discovery of pairs/JPG-only/orphan RAW, idempotent second pass that keeps hash/preview/EXIF and does not bump `rev`, in-place size change and mtime-only change invalidating caches while keeping decisions, JPG removal → RAW-only row, both-files-gone → row deleted with the decision kept, declared uploads surviving a scan, missing folder reported not destroyed, `finalizing` session refused, and two connections reconciling concurrently. macOS `scripts/test.sh` (766 checks), `swift build --build-system native --product PhotoCull`, and the pinned `swift:6.2-noble` Linux build (`PhotoCullTests` + `photocull-serve`) with both new suites green. Live-data check empty.
- Next: the one-time `.photocull.json` import, wiring reconciliation into `CullServer`/`AppState` (Slice 2/3).

### 2026-12-10
- `LibraryStore` (Slice 1, first half): `Sources/PhotoCullCore/LibraryStore.swift` opens `<root>/.photocull/state.db` through the vendored `SQLiteDatabase` (unmodified) and migrates `user_version` 0 → 1 in one transaction, creating the §2.3 tables. Migrations are an ordered list, so v2 appends one entry. Public surface: `createSession`, `session(s)`, `requireWritable` (refuses `finalizing`/`recovering` with `sessionNotWritable`, `finalized` with `sessionFinalized`), `beginFinalize`, `finalize(immich:)` (status + `finalized_at` + queue rows in one transaction), `markRecovering`, `resumeFinalize`, `upsertPhoto`/`deletePhoto`/`photos`, `applyChanges` (per-field LWW, future stamps clamped to now + 60 s, `rev` bumped once and only on a real change), `decisions`, `detail`, `immichQueue`. Type names avoid the existing `PhotoCullServer.SessionStatus`/`SessionDetail`/`SessionChange`: the status is `LibrarySessionStatus`, the detail is `LibrarySessionDetail`, and LWW input reuses `PhotoCullCore.SessionChange`.
- New `LibraryStore` suite (106 checks, temp dirs only) covering the empty-root migration, reopen idempotence, illegal transitions, the recovering guard on every write path, the full finalize transaction, LWW (stale/equal/newer stamps, order-independent merge, clamping, invalid values), `rev` monotonicity and two WAL connections writing concurrently; plus macOS `scripts/test.sh`, `swift build --build-system native --product PhotoCull`, and the pinned `swift:6.2-noble` Linux build + the same two suites in `/tmp/build`. Live-data check empty.
- Next: disk reconciliation (`inbox/` ↔ `photos`) and the one-time `.photocull.json` import, which are the rest of Slice 1.

### 2026-12-09
- Merged Slice 0 (edit-upload removal), Slice 1a (vendored SQLite 3.55.0 + `SQLiteDatabase` wrapper) and the image-core EXIF summary (`pc_exif_json`), each after an adversarial review. Review fixes: a failed server edit render no longer keeps a stale `-edit.jpg` for Immich; EXIF orientation now matches the probe's oriented size, and CR3 reports `is_raw`; SQLite sets `busy_timeout` before WAL, checks that WAL took effect, and rejects multi-statement `prepare`.
- Next: `LibraryStore` schema and state transitions, then disk reconcile and the `.photocull.json` import.
