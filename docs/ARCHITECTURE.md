# PhotoCull — Unified Client-Server Architecture

Status: **proposed target architecture (2026-12-09)**.
Supersedes the dual-library Mac↔server peer-sync model in [REMOTE-CULL.md](REMOTE-CULL.md) §2, §7–§10 while preserving the core safety gates (`LibraryMode`, `FinalizeSafety`, loopback-only API + `tailscale serve` HTTPS) and the portable Rust image core ([IMAGE-PIPELINE.md](IMAGE-PIPELINE.md)).

---

## 1. Core Principles

1. **One authority per library.** A PhotoCull library has **exactly one owner**. Clients never keep a second competing library or run two-way sidecar reconciliation.
2. **Three clean topologies, zero contradictory states:**
   - **Standalone Mac (Local mode — default):** Mac owns its local library on disk. Zero server, zero tokens, zero sync overhead.
   - **Mac-as-server + Phone (Local mode + "Share with phone"):** The Mac exposes its exact local library via an embedded `CullServer` + `tailscale serve`. Both Mac UI and Phone PWA talk to the same local `LibraryStore`.
   - **Linux Home Server + Mac client + Phone client (Home Server mode):** `photocull-serve` is the sole authority. **Both the Mac app and the Phone PWA are clients of the same HTTP API.**
3. **Plain photo files on disk, SQLite WAL for operational metadata.**
   - Photo originals (`inbox/`, `archive/`, `trash/`, optional Mac `dump/`) are always ordinary files in normal folders—never stored as database blobs. Deleting the database never loses a photo.
   - All mutable metadata—sessions, upload state, decisions, crops/tilts/rotations, EXIF cache, and the Immich upload queue—lives in one transactional **SQLite WAL** database (`state.db`), shared by both local Mac mode and `photocull-serve`.
4. **Originals are immutable after ingest.** Crop, tilt, and rotation are non-destructive metadata. Edited keepers are rendered byte-identically on any host via `image-core` at Finalize time.
5. **Works offline on the Mac without becoming a second library.** In Home Server mode, SD cards ingest into a disposable local spool so you can eject the card in seconds and cull offline (e.g. on a trip). Once uploaded and verified, RAWs are evicted immediately and full JPGs move into a bounded LRU cache.

```text
Mode A: Local Library (standalone Mac, optional phone culling)
  Mac App ──direct──▶ LocalLibraryClient ──▶ LibraryStore (SQLite WAL + local folders)
                                                   ▲
                                                   │ (optional "Share with phone")
                                            Embedded CullServer ◀──HTTPS── Phone PWA

Mode B: Home Server (Linux server + Mac client + Phone client)
  Mac App   ──▶ RemoteLibraryClient (HTTP/SSE + client.db: spool, outbox, LRU cache) ──┐
                                                                                        ├──▶ photocull-serve (Linux)
  Phone PWA ──▶ Web Client (HTTP/SSE + IndexedDB outbox) ──────────────────────────────┘      ├─ LibraryStore (state.db)
                                                                                              ├─ plain inbox/ archive/ trash/
                                                                                              ├─ image-core (previews + edits)
                                                                                              └─ ImmichUploader (SQLite queue)
```

---

## 2. Unified Host Storage (`LibraryStore` — SQLite WAL)

Both **Local Mac mode** and **`photocull-serve`** run the exact same `LibraryStore` in `PhotoCullCore`.

### 2.1 On-disk layout

The one shared `LibraryStore` layout is `.photocull/`: everything the library
derives lives there, beside the four plain folders it owns. The inbox must hold
photos and the session sidecar only, so derived data never goes inside it:

```text
<library root>/
  inbox/<session-folder>/        # Plain JPG and RAW files ONLY (no .photocull.json)
  archive/<folder>/              # Finalized keepers, keyed by the session's folder_name
  trash/<folder>/                # Server rejects (Linux); Local Mac uses macOS Trash
  dump/<YYYY-MM-DD>/             # Optional Mac-only JPG exports
  .photocull/
    state.db                     # Single SQLite database (WAL mode, busy_timeout)
    previews/<session-folder>/   # Disposable 2048 px sRGB preview cache (image-core)
    staging/                     # Temporary .part files while upload chunks stream in
    immich-tmp/                  # Disposable render + multipart spool, wiped at every start
    immich.lock                  # flock: exactly one ImmichUploader per library root
```

`archive/` and `trash/` are keyed by the session's `folder_name`, not by a bare
`YYYY-MM-DD`: two shoots on the same day never collide, and an upload-declared
session keeps its opaque id as its folder. A legacy date-addressed session's
folder name is a date, which is why the old folders keep the same shape.

`.photocull/previews/` is a pure cache: it can be deleted at any time and is
regenerated on demand, so nothing is migrated into it. A `.photocull-previews/`
folder beside the inbox is an older install's cache, is never read any more, and
can be deleted; `photocull-serve` says so once at startup. `.photocull/` itself
is shared state, so a symlinked `.photocull` is refused, never followed (the
uploader asserts it before wiping `immich-tmp/`, and the preview store before it
writes a preview).

### 2.2 SQLite packaging

Vendor the single-file SQLite amalgamation (`sqlite3.c` / `sqlite3.h`) in a small `CSQLite` target inside `Package.swift`, wrapped by a thin Swift layer in `PhotoCullCore`. This keeps `photocull-serve` statically linked in Docker with zero extra OS dependencies and guarantees identical SQLite behavior and WAL features across macOS and Linux.

### 2.3 Schema (`state.db`)

```sql
-- Open, finalizing, recovering, or finalized sessions.
-- Keyed by opaque session `id` (UUID/slug), not bare YYYY-MM-DD, so two shoots
-- on the same calendar day never collide or get locked out after Finalize.
CREATE TABLE sessions (
    id           TEXT PRIMARY KEY,
    date         TEXT NOT NULL,          -- 'YYYY-MM-DD' or 'undated'
    folder_name  TEXT NOT NULL,          -- subfolder under inbox/ while open
    status       TEXT NOT NULL,          -- 'open' | 'finalizing' | 'recovering' | 'finalized'
    rev          INTEGER NOT NULL DEFAULT 1,
    created_at   INTEGER NOT NULL,       -- Unix ms
    finalized_at INTEGER                 -- Unix ms
);

-- Photos belonging to a session (declared via upload manifest or discovered on disk).
CREATE TABLE photos (
    session_id    TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    stem          TEXT NOT NULL,         -- UPPERCASED stem
    jpg_name      TEXT,
    jpg_size      INTEGER,
    jpg_sha256    TEXT,
    jpg_mtime_ns  INTEGER,
    jpg_state     TEXT NOT NULL DEFAULT 'missing', -- 'missing' | 'partial' | 'complete'
    jpg_received  INTEGER NOT NULL DEFAULT 0,
    raw_name      TEXT,
    raw_size      INTEGER,
    raw_sha256    TEXT,
    raw_mtime_ns  INTEGER,
    raw_state     TEXT NOT NULL DEFAULT 'missing', -- 'missing' | 'partial' | 'complete'
    raw_received  INTEGER NOT NULL DEFAULT 0,
    preview_etag  TEXT,                  -- NULL while unavailable/pending
    exif_json     TEXT,                  -- cached camera/lens/ISO/shutter/aperture/captureDate/size
    PRIMARY KEY (session_id, stem)
);

-- Per-field LWW culling and edit state.
CREATE TABLE decisions (
    session_id   TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    stem         TEXT NOT NULL,
    decision     TEXT NOT NULL DEFAULT 'undecided', -- 'keep' | 'reject' | 'undecided'
    decision_at  INTEGER NOT NULL DEFAULT 0,
    rotation     INTEGER NOT NULL DEFAULT 0,        -- 0..3 quarter turns
    rotation_at  INTEGER NOT NULL DEFAULT 0,
    crop_json    TEXT,                              -- '{"x":..,"y":..,"w":..,"h":..}' or NULL
    crop_at      INTEGER NOT NULL DEFAULT 0,
    tilt         REAL NOT NULL DEFAULT 0,           -- -45..45 (0.25 deg grid)
    tilt_at      INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (session_id, stem)
);

-- Per-file durable Immich upload queue, shared by Linux server and standalone Mac.
CREATE TABLE immich_queue (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    session_id      TEXT NOT NULL,
    date            TEXT NOT NULL,
    stem            TEXT NOT NULL,
    kind            TEXT NOT NULL,       -- 'jpg' | 'raw'
    archive_path    TEXT NOT NULL,       -- relative to archive/<date>/
    capture_mtime   INTEGER NOT NULL,    -- Unix ms for Immich fileCreatedAt
    edit_json       TEXT,                -- non-null for JPG-only edited keepers needing render
    status          TEXT NOT NULL,       -- 'staged' | 'pending' | 'done' | 'failed'
    immich_asset_id TEXT,                -- enables future RAW+JPG /api/stacks
    attempts        INTEGER NOT NULL DEFAULT 0,
    next_retry_at   INTEGER NOT NULL DEFAULT 0,
    last_error      TEXT,
    UNIQUE (session_id, stem, kind)
);
```

### 2.4 Key invariants

- **Monotonic `rev`:** Every change to `photos` or `decisions` increments `sessions.rev = rev + 1` inside the same transaction. No FNV-1a hashing of raw sidecar/manifest bytes on every `GET`.
- **Disk reconciliation (Local mode & manual inbox edits):** Plain files on disk are truth for *which photos exist*; `state.db` is truth for *decisions, edits, EXIF, and queues*. On startup, session open, or `⌘R` Reload Inbox, `LibraryStore` reconciles `inbox/` folders against `photos`:
  - New file dropped into `inbox/<date>/` in Finder → inserted into `photos` as `undecided`.
  - JPG removed in Finder while RAW remains → `jpg_name = NULL`, stem becomes RAW-only, existing decision preserved, preview falls back to embedded RAW JPEG.
  - JPG modified in place (`size`/`mtime` changed) → cached preview & EXIF invalidated and regenerated on demand.
  - Folder removed in Finder → session marked absent instead of crashing.
- **One-time `.photocull.json` auto-import:** Go-app sidecar round-tripping is retired. On first encounter of an inbox folder containing `.photocull.json` whose session is not yet in `state.db`, `LibraryStore` imports its decisions, crops, tilts, and rotations once (preserving any pre-stamp decisions as valid entries). PhotoCull never writes `.photocull.json` again.
- **Finalize atomicity boundary:** SQLite cannot participate in POSIX `rename()`. Therefore:
  1. In SQLite, atomically transition `sessions.status` from `open` → `finalizing` (immediately rejecting concurrent edits and uploads with `409`, no cross-directory `flock` chains needed).
  2. Run `FinalizeSafety` for the physical file moves (exclusive renames, `O_NOFOLLOW`/pinned descriptors, identity checks, recovery journal). For edited keepers with a RAW, render via `image-core` into the claims folder and move the original JPG to trash.
  3. If a crash happens mid-move, startup detects the recovery journal and sets `sessions.status = 'recovering'`, blocking all writes/uploads to that session until recovered. Nothing about the files is inferred at startup: a `finalizing` session whose folder still holds Finalize's recovery record or a claims folder is held `recovering` for the owner's repair, and one that left neither moved nothing and is `open` again. A folder on disk (an `archive/<folder>/` day folder, a missing inbox folder) never decides whether a finalize completed.
  4. **Queue first, then commit.** Under the session-folder lock, Finalize's `beforeMoves` hook stages the session's `immich_queue` rows as `staged` in one transaction, built from exactly the sidecar Finalize acts on and the files it is about to move (keep decisions, JPG/RAW presence, `edit_json` for a JPG-only edited keeper, a RAW-only keeper as its RAW) with `capture_mtime` from an `lstat` of each source — a source that cannot be read throws and refuses the finalize with nothing moved. A `staged` row is invisible: the uploader only reads `pending`, and no count or retry reports it. Once every file has moved, **one atomic SQLite transaction** in Finalize's `allMoved` hook sets `sessions.status = 'finalized'`, `finalized_at = now`, and flips this session's `staged` rows to `pending`; the host then only drops the archived date's derived data (preview cache, upload staging) and publishes its events, with no second store transaction and nothing re-derived from the archive. If that transaction fails, Finalize's recovery record is still in place, so the session is `recovering` with its rows still `staged` — a repair, never a guessed completion. Any refusal or reopen (`abandonFinalize`) retracts the rows that finalize staged.

---

## 3. HTTP API v2 (Unified Client Protocol)

Both **Mac (`RemoteLibraryClient`)** and **Phone (`pwa/`)** speak the same API over loopback `127.0.0.1` + `tailscale serve` HTTPS with `Authorization: Bearer <token>`.

### 3.1 Culling & library routes (registered on both Mac embedded server and `photocull-serve`)

| Route | Purpose |
|---|---|
| `GET /api/health` | `{"ok": true, "api": 2, "name": "...", "mode": "dev\|real\|fixture", "upload": bool, "finalize": bool, "immich": {"pending": N, "failed": M}}` |
| `GET /api/sessions` | Open & recovering sessions, newest first, with counts, upload progress (`verified`/`required`), `status`, and `rev`. |
| `GET /api/sessions/{id}` | Full session detail: `id`, `date`, `status`, `rev`, and `photos[]` (stem, `hasRaw`, `jpgState`, `rawState`, decision, rotation, tilt, crop, `preview` URL, `original` URL when JPG is complete, and lightweight `exif` summary). |
| `GET /api/sessions/{id}/photos/{stem}/preview` | 2048 px sRGB JPEG via `image-core`. `ETag`, `If-None-Match` → `304`, `Cache-Control: private, max-age=31536000, immutable`. |
| `GET /api/sessions/{id}/photos/{stem}/original` | Verified full-res JPG for Mac 1:1 zoom (`0`). Same `ETag` / `304` / `immutable` semantics. |
| `POST /api/sessions/{id}/changes` | Batch of `{stem, field, value, at}` (fields: `decision`, `rotation`, `crop`, `tilt`). Clamps `at ≤ server_now + 60s`, merges per-field in one SQLite transaction (`incoming.at > stored.at`, deterministic tie-break on equal `at`), bumps `rev`, returns authoritative session detail. `409` if `finalizing` or `recovering`; `410` if `finalized`. |
| `POST /api/sessions/{id}/finalize` | Callable from **Mac or Phone** (when host advertises `finalize: true`). Runs all refusal checks (`still_arriving`, `undecided`, `collision`, `recovering`, `finalizing`) before moving any file. Returns summary. |
| `GET /api/events` | Server-Sent Events (SSE) stream emitting lightweight notifications (`session_updated {id, rev}`, `session_finalized {id}`, `upload_progress {id, verified, required}`, `immich_updated {pending, failed}`). Gives ~1 s live sync between Mac and Phone; clients gracefully fall back to `rev` polling if disconnected. |
| `GET /api/immich/status` / `POST /api/immich/retry` | Inspect pending/failed Immich items and trigger retries from the UI without SSHing into the server. |

### 3.2 Upload routes (registered on `photocull-serve` only)

| Route | Purpose |
|---|---|
| `POST /api/uploads/sessions` | Create or resume an upload session with client-generated `id`, `date`, and manifest (`photos[{stem, jpg?, raw?}]` with name, size, `sha256`, `mtime_ns`). Idempotent; rejects mutating an already-declared file with `409`. |
| `GET /api/uploads/sessions/{id}` | Per-file upload state (`missing` / `partial` + `received` / `complete`) and preview readiness. |
| `PUT /api/uploads/sessions/{id}/previews/{stem}` | Upload a Mac-rendered 2048 px preview (`image-core`) ahead of originals so the phone can start culling within minutes over slow travel Wi-Fi. |
| `PUT /api/uploads/sessions/{id}/files/{name}?offset=N` | Streamed, resumable raw bytes to `.photocull/staging/`. On final byte, verifies SHA-256, applies mtime, exclusively renames into `inbox/<session-folder>/`, and atomically sets `complete` + bumps `rev` in SQLite. Write-once / immutable once complete. |

### 3.3 Explicitly removed from the API

- The whole legacy date-addressed `/api/sync/*` protocol (manifest, preview, file
  and edit routes) and the `SyncReceiver` host side. API v2's
  `POST/GET /api/uploads/sessions…` is the only upload path; a request to
  `/api/sync/sessions` answers `404`. Deleted with the Mac `SyncClient` that
  called it, together with `.photocull-incoming/` (staging) and
  `.photocull-finalized/` (tombstones).
- `PUT / DELETE /api/sync/sessions/{date}/edits/{stem}` and `X-Photocull-Edit-Rotation` (obsolete now that `image-core` renders byte-identical edits on Linux).
- `.photocull-finalized/<date>` tombstones and `409 {"finalized": true}` upload-skip loops (eliminated by session IDs + spool eviction).

---

## 4. Mac App Architecture (`LibraryClient`)

`AppState` stops talking directly to `FileManager` / `SessionStore` and instead talks to a Swift protocol (`LibraryClient`) with two implementations selected by a **mutually exclusive Library Mode** in Settings:

### 4.1 `LocalLibraryClient` (Default — Standalone Mac & Mac-as-Server)

- Backed directly by `LibraryStore` on local disk (`~/Pictures/PhotoCull`, gated by `LibraryMode`).
- Keeps full native Mac capabilities: direct ImageIO hardware display, "Reveal in Finder", "Open in Preview", macOS Trash, optional `dump/` exports, and the unified SQLite-backed `ImmichUploader`.
- Optional **"Share with phone"** toggle inside Local mode starts an embedded `CullServer` pointing at this same `LibraryStore` (and `tailscale serve` helper). Because `CullServer` and `AppState` share one SQLite `LibraryStore` in-process, remote phone writes trigger an immediate in-process event—no 1-second sidecar poll needed.
- AppState keeps itself current from `LocalLibraryClient.changes()`: session changes, finalizes, upload progress and the Immich queue depth arrive as events. The stream is bounded, and a consumer that falls far enough behind loses the individual changes but receives one `resync`, which it answers by refetching its whole view—an overflow is never a silent gap.
- The library is two folders: the inbox (one subfolder per session) and the database root beside it (`<parent of inbox>`, holding `.photocull/`, `trash/`, previews and upload staging). Both are resolved through symlinks and gated by the library mode before any store is opened, by the same function `PCConfig.validate` uses, so Settings cannot accept a folder this client would refuse.

### 4.2 `RemoteLibraryClient` (Home Server Mode)

Backed by a private client database and cache under `~/Library/Caches/PhotoCull/remote/` (mode-scoped for DEV vs REAL; never touches `~/Pictures/PhotoCull`):

```text
~/Library/Caches/PhotoCull/remote/<mode>/
  client.db          # SQLite WAL: spool_sessions, spool_files, outbox, cache_index
  spool/<id>/        # Temporary SD card copies awaiting server SHA-256 verification
  cache/previews/    # Open-session 2048 px previews (~350 KB/photo)
  cache/originals/   # Bounded LRU cache of full-res JPGs (default 2–4 GB)
```

#### Offline-capable SD card ingest & upload flow

1. **Ingest:** Plug in an SD card (at home on fast Wi-Fi, or offline on a hiking trip). PhotoCull copies files into `spool/<session-id>/` grouped by capture date, computing each file's `sha256` and `(size, mtime)` as it copies. You can eject the SD card in seconds.
2. **Immediate local culling:** While in the spool (online or offline), the session appears seamlessly in the sidebar. The Mac reads previews and 1:1 full-res directly from the warm spool at native speed.
3. **Upload order (per session):**
   1. `POST /api/uploads/sessions` (registers session + manifest on server)
   2. Flush pending outbox changes for that session (so any offline rejects made on the Mac already inform the RAW skip!)
   3. Upload **previews** (`PUT .../previews/{stem}`) — ~80 MB for 200 photos (1–5 min even on slow travel Wi-Fi)
   4. Upload **JPGs** (`PUT .../files/{name}`) — always uploaded & verified before their paired RAW
   5. Upload **non-rejected RAWs** (`PUT .../files/{name}`) — re-checking the server's latest reject set periodically
4. **Spool tamper/corruption safety:** Before uploading any spool file, verify `(size, mtime)` (and `sha256` on read). If a spool file is missing or modified before reaching the server, pause that session with an error requiring re-ingest rather than uploading corrupted bytes or an orphaned RAW.

#### Tiered eviction & bounded Mac disk footprint

| Asset | Lifecycle on Mac in Home Server mode |
|---|---|
| **RAWs** (~85% of bytes, never displayed) | **Deleted from spool immediately** once SHA-256 verified on the server. Zero procrastination bloat, zero UX loss. |
| **Full-res JPGs** (~13%, only for `0` 1:1 zoom) | Once verified on the server, moved from `spool/` into `cache/originals/` under a **bounded LRU cap (default 2 GB, configurable 1–8 GB)**. Newly ingested shoots stay instant for 1:1 zoom; procrastinated shoots age out automatically and re-fetch on demand (`GET .../original`, ~200 ms on home Wi-Fi). Verified against `(size, mtime, sha256)` on read—any local modification or deletion simply triggers a clean re-fetch from the immutable server copy. |
| **2048 px Previews** (~1%, ~350 KB/photo) | Kept in `cache/previews/` for all open sessions (under a generous cap, e.g. 2 GB ≈ 5,500 photos) for instant browsing and offline culling. |
| **On server Finalize** | Session disappears from sidebar; its `cache/previews/` and `cache/originals/` entries are purged immediately. |

#### Change outbox (replaces `DecisionSync`)

- Every keep/reject/crop/tilt/rotation inserts/upserts `(session_id, stem, field, value, at)` in `client.db`'s `outbox` table and updates `AppState` optimistically.
- Online: flushes immediately via `POST /api/sessions/{id}/changes`. On `200 OK`, deletes the flushed outbox rows and applies the server's authoritative response.
- Offline: rows remain in `outbox` until the server is reachable, then flush cleanly. Because flushed rows are deleted on `200 OK`, server clock clamping can never cause infinite push loops.
- `AppState` subscribes to `GET /api/events` (SSE) so decisions made on the Phone appear on the Mac within ~1 second (and vice versa).

#### Finalize on Mac

- Clicking Finalize in Home Server mode opens the same confirmation sheet (using server counts) and calls `POST /api/sessions/{id}/finalize`. There is no separate Mac Finalize in Home Server mode.

### 4.3 Simplified Settings UI

Replace the six overlapping tabs with a clear top-level **Library** choice:

- **Local Library** *(default)*: Folders, File Extensions, Finalize & Exports, Immich (direct), and **"Share with phone"** (QR + Tailscale).
- **Home Server**: Server URL + Token + Connection/Immich status + Cache size cap + Spool status. Local Folders, Mac Immich, and "Share with phone" are hidden so conflicting modes (like a 3-way Mac↔Server↔Phone loop) cannot be configured.

---

## 5. Unified Immich Hand-off

One `ImmichUploader` actor in `PhotoCullHost` (or `PhotoCullCore` + `PhotoCullImmich`) drives the `immich_queue` table identically in both `photocull-serve` and Local Mac mode:

- **Atomic enqueue:** Finalize stages the `immich_queue` rows of its keepers while it holds the session-folder lock, from the sidecar it is moving on and the pairs it is about to move (`PhotoCullHost/FinalizeQueue.swift`), and the one SQLite transaction in its `allMoved` hook both marks the session `finalized` and flips those rows to `pending` (docs/ARCHITECTURE.md §2.4 step 4). A `staged` row is never uploaded and never counted, so rows describing files still in transit cannot reach Immich, and a commit that fails leaves the session `recovering` with its rows still staged rather than a finalized session with a half-built queue. A file that disappears from the archive after the moves still has its row: the uploader records a retryable `failed` row, which is visible in `/api/immich/status`, instead of the keeper disappearing silently.
- **Exactly one uploader per library root:** it holds a non-blocking `flock` on `<root>/.photocull/immich.lock` for its lifetime, and a second uploader — in any process — fails to start (`Refusal.alreadyRunning`) instead of racing the first. That is what the queue rests on: a row needs no lease, no ownership token and no renewal, so reading the next due row *is* the claim and a settle is a plain update by id. A stopped run has nothing to hand back, and a crash leaves a pending row the next uploader reads at once. Because `immich-tmp/` is nobody else's while the lock is held, every start wipes it and recreates it.
- **Attempts count failures, not claims:** `attempts` is charged by the settle that records a failure, and the retry delay runs from the failure itself, so an upload that works first time, an idle pass or a stopped run never inflates a row's backoff.
- **Edited keepers:**
  - Keepers **with a RAW** are already archived as their `image-core` edited JPEG (with original JPG in trash), so `ImmichUploader` simply uploads the archived JPG + RAW.
  - **JPG-only** edited keepers keep their uncropped original in `archive/<date>/` and carry `edit_json` on their `immich_queue` row; `ImmichUploader` renders on demand via `image-core` into `immich-tmp/`.
  - A render failure of any kind — the core refusing the edit, or the disk not taking it — is a normal retry with backoff, so the edit is not thrown away. Only after `ImmichUploader.renderFallbackAttempts` (3) failed attempts does the archived JPG go up instead, with a log line saying so.
- **Per-file failure classification & retry:** Permanent errors (unreadable missing file, non-retryable 4xx) mark only that file `failed` with `last_error` without blocking other photos or sessions; transient errors (network, 5xx, 401/403/408/429) back off exponentially (1–30 min). Failed rows can be retried from the UI/API.
- **Safety gate preserved:** DEV builds only allow loopback Immich origins (`127.0.0.1`, `::1`, `localhost`); fixture runs never upload; API keys are never logged and scrubbed from `last_error`.
- **Stacking-ready:** Recording `immich_asset_id` on confirmed rows makes future `/api/stacks` RAW+JPG grouping a small additive step.

---

## 6. What Gets Retired / Deleted

| Legacy component | Why it goes away |
|---|---|
| `SyncClient.syncEdits`, `PUT/DELETE .../edits/{stem}`, `X-Photocull-Edit-Rotation`, `.photocull-edits/` | `image-core` renders byte-identical edits on Linux at Finalize time. |
| `DecisionSync.swift`, `SessionStore.alignStamps`, `RemoteSessionNotice.aligned`, 65 s clock-skew refusal | Replaced by a simple client change outbox + server-authoritative SQLite LWW merge. |
| **Retired in 5c:** `/api/sync/*` (`CullServer`, `SyncReceiver`), `SyncStore.swift`, `SyncLedger.swift`, `CoreSyncReceiver.swift`, the `SyncFileStatus`/`SyncStatusResponse` DTOs, `.photocull-incoming/`, `.photocull-finalized/`, `ImmichEdits`' request/date staging (`plan`/`prepare`/`publish`), and `.photocull-previews/` (now `.photocull/previews/`) | The Mac uploads through API v2 (`/api/uploads/sessions…`) and `LibraryStore`, so the date-addressed file protocol had no caller left. What stayed for a concrete caller: `SyncFile`'s role is `UploadFile` (the v2 declaration), `SyncHash` is the shared hashing utility, and `WireValidation` holds the name/size/date/JPEG checks the routes still need. |
| `.photocull-finalized/` tombstones, `409 {"finalized": true}` skip loops, `ServerSync.swift` 30 s full-library poll, `<date>.verified.json` | Eliminated by single-authority ownership, session IDs, and automatic spool eviction. |
| `SyncStore.swift` (1,766 lines of file-based manifests, `.lock` files, receipts, and 6 dot-directories) | Replaced by `LibraryStore` (SQLite WAL) + `.photocull/staging/`. |
| Duplicated Mac `ImmichUpload.swift` / `ImmichArchive.swift` queue & retry engine | Replaced by the single SQLite-backed `ImmichUploader`. |
| Go-app `.photocull.json` write compatibility & `AppState` 1 s sidecar poll | Replaced by SQLite `LibraryStore` + one-time `.photocull.json` auto-import. |

---

## 7. Staged Migration Plan

Detailed slice-by-slice checklist lives in [2026-12-09_unified-architecture_TODO.md](../2026-12-09_unified-architecture_TODO.md). Each slice builds, passes `scripts/test.sh` and the pinned Linux `swift:6.2-noble` Docker build, and preserves live-data isolation:

1. **Slice 0 — Trim dead weight:** Remove Mac→Server edit-render upload routes and `syncEdits`.
2. **Slice 1 — `CSQLite` + `LibraryStore`:** Vendor SQLite amalgamation, implement `LibraryStore` (schema, WAL, transactions, one-time `.photocull.json` auto-import, disk reconcile, `immich_queue`), verify on macOS + Linux.
3. **Slice 2 — `photocull-serve` + API v2:** Wire `photocull-serve` and `CullServer` to `LibraryStore` (session IDs, `GET .../original`, EXIF via `image-core`, `GET /api/events` SSE, `recovering` guard, unified `ImmichUploader`, Immich retry endpoints).
4. **Slice 3 — Local Mac on `LibraryStore` + `LibraryClient` protocol:** Extract `LibraryClient`, implement `LocalLibraryClient` over `LibraryStore` + unified `ImmichUploader`, remove `.photocull.json` writer and 1 s sidecar poll.
5. **Slice 4 — `RemoteLibraryClient`:** Implement `client.db`, offline SD-card ingest spool, previews→JPGs→RAWs uploader, immediate RAW eviction + bounded LRU JPG cache + open-session preview cache, change outbox, SSE sync, and Mac-triggered server Finalize.
6. **Slice 5 — Settings cleanup, PWA v2, legacy deletion:** Mutually exclusive Local vs. Home Server Settings UI, update `pwa/` for session IDs / EXIF / SSE / `recovering`, delete `SyncStore`, `SyncClient`, `DecisionSync`, `ServerSync`, and obsolete `Immich*` duplicates.
