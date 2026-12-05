# Remote culling (PWA + home server + Immich) — TODO

Contract: `docs/REMOTE-CULL.md`. Implement with Pi DeepSeek V4.1 Flash (thinking high),
review with Pi GLM-5.3 (thinking high). One worktree per task. No new tests unless asked.

## Wave 1 — single-machine phone culling (parallel)
- [x] W1-sync: sidecar `stamps`, per-field merge, locked read→merge→write store; AppState persists via merge and reloads on external sidecar change
- [x] W1-server: `PhotoCullServer` target (Hummingbird 2), API v1 routes, bearer auth, static PWA dir, backend protocol
- [x] W1-previews: `PreviewStore` in Core (2048px, cache outside inbox, invalidation, warm-up API)
- [x] W1-pwa: `pwa/` static app (session list, swipe/keys keep/reject, preload, IndexedDB offline queue, service worker, manifest)
- [x] W1-remote-ui: Settings "Cull from phone" panel, token gen/storage, QR, Tailscale detect + serve command, power assertion

## Wave 2 — wiring
- [x] W2-wire: core-backed `CullBackend` (Library + SessionStore + PreviewStore), start/stop from the panel, bundle `pwa/` into app, warm-up after ingest
- [ ] W2-e2e: run dev build headless server against seeded dev library, drive API + PWA, verify no real-data writes

## Wave 3 — home server
- [x] L1-core: Core + Server + Host + tests build on Linux (swift:6.1-noble Docker); Darwin/ImageIO behind `#if canImport`; macOS-only app target; Linux PreviewStore serves cached previews only
- [x] L2-serve: `photocull-serve` executable, own data root, DEV default + REAL behind `--real` + marker file
- [x] L3-deploy: Dockerfile + compose (host network, 127.0.0.1) for the home server, tailscale serve :8443 docs, dev-mode e2e against the container
- [x] Owner: verify macOS build/tests on the Mac after L1 (`scripts/test.sh`) — not checkable on Linux
- [ ] Owner: create REAL data root + token on the home server and start the service (docs/HOME-SERVER.md); pick a free tailnet port and check for an existing serve handler on the backend port
- [x] Mac → server sync: previews first, then originals (JPG before RAW, skip RAW of rejects), resumable, hash-verified
- [ ] Per-file sync state; Mac cache eviction only after server hash match; card "safe to wipe" after 2 verified copies
- [ ] Decision sync Mac ↔ server via the same change API (offline queue on Mac)

## Wave 4 — Finalize on server → Immich
- [x] Server-side Finalize (Linux port: no macOS Trash; server trash folder with retention) — §8 `POST /api/sessions/{date}/finalize`, keepers → `archive/`, rejects → `trash/`, staging + preview cleanup, `--trash-retention-days`
- [ ] Immich upload API for keepers (checksum dedupe, RAW+JPG stack), delete own copy after confirm
- [ ] Cropped keepers: rendered on Mac before Finalize, uploaded as separate asset
- [ ] Optional Immich target for single-machine users

## Homelab facts (2026-11-20, read-only survey)
- Ubuntu x86_64 home server, 8 cores, 7.5 GB RAM, Tailscale on, Docker
- Immich v3 via compose, ML disabled, own RAW+JPG auto-stacker; Immich owns its upload library (never put PhotoCull data inside it)
- Shared data disk with ~400 GB free

## Log

### 2026-12-05
- Server-side Finalize (Wave 4 part 1) on `t3/server-side-finalize`: contract §8 first, then implementation. `ServerFinalize` (Core) reuses Finalize's lock, claims, recovery record and exclusive renames; the `FinalizeHooks.trash` seam moves rejects into `<parent of inbox>/trash/<date>/` instead of the macOS Trash. `/api/sessions/{date}/finalize` exists only where a `SessionFinalizer` is passed (photocull-serve), so the Mac's embedded API keeps 404. Refusals are 409: still-undecided photos (stricter than the Mac, which treats undecided as keep), an occupied destination name (the Mac suffixes `_2`; a host has nobody to ask), or another Finalize holding the lock. `.photocull-incoming/<date>/` and `.photocull-previews/<date>/` are dropped after a successful move (closes the §7 abandoned-partials waiver). `--trash-retention-days N` (default 30, 0 = keep) sweeps whole `trash/<date>/` folders at startup only. `FinalizeSafetyError` became public so the host can map lock contention. No crops/tilt/rotation (ImageIO), no Immich, no Mac behaviour change. Verified: `scripts/test.sh` green, pinned Linux podman build of `photocull-serve`, DEV curl e2e (move layout, retained folder, 404/400/401/409s, staging + preview cleanup, retention 30 vs 0), and real-data isolation (`find ~/Pictures/PhotoCull ~/.config/photocull -newer` empty).

- Review fixes on the same branch ("merge after fixes"). The move machinery was sound; the refusal rules were not. (1) The undecided 409 now runs over the same photo set every route serves — disk pairs, orphan RAWs (so a RAW-only stem counts) unioned with the manifest — not `Finalize.summary`, which only saw JPG pairs. (2) A date with a §7 manifest refuses with 409 "N file(s) still arriving" until every declared file is `complete`, so the response summary really is the whole session. (3) A successful finalize writes a durable `.photocull-finalized/<date>` marker (before the staging cleanup) and every later upload for that date — manifest, preview, file — is a 409 with `"finalized": true`; `SyncClient` skips that date for the pass without counting a failure, so the Mac's next 30 s pass can no longer recreate the session. (4) Destination collisions are refused under the lock: `Finalize.run` takes opt-in `strictDestinations` (Mac defaults unchanged) instead of suffixing `_2`, so nothing is planned before the check and nothing moves. (5) Both refusals run through `FinalizeHooks.prepare`, after the socket lock and before any destination exists. (6) Trash retention `lstat`s the root (a symlink is refused, not swept through) and only removes entries that are `YYYY-MM-DD` real directories. Plus: strict `{"confirm": true}` body, POSIX ENOENT → 404, `removeIncoming` takes the staging flock and never unlinks `.lock` files, the trash hook pins its folder per run, and CORE-SPEC §7 now warns against "simplifying" the server wrapper back to Mac behaviour. Verified: `scripts/test.sh` green, pinned Linux podman build, DEV curl e2e (56 checks: RAW-only undecided, still-arriving, finalized 409 + no recreated inbox, in-lock collision with the source untouched, retention of dates vs non-dates vs symlinks, retained-folder row = `empty`), a DEV headless `SyncClient` pass (19 checks: finalized date skipped, other date still synced, pass succeeds), and a 40-request finalize-vs-removal race (200/404 only, no 500).

### 2026-11-20
- Designed architecture with owner: local-first Mac, server holds previews + originals, server Finalize → Immich upload API; Mac-as-server + tailscale serve for single-machine users.
- Wrote `docs/REMOTE-CULL.md` contract. Launching Wave 1.
- Wave 1 launched: 5 Pi DeepSeek (high) implementers in worktrees (sync, server, previews, pwa, remote-ui). Next: GLM-5.3 review per branch, fix, merge, then Wave 2 wiring.
- W1-previews merged (00ec7d2). Fixed: striped locks, remove-after-cancel doc. Waived: cross-process write race (no 2nd host yet), error/root-inbox nits.
- W1-sync merged. Fixed: verifyVisible before save, undo stale-target reload. Waived: init casing, permissive dup-stamp order.
- W1-server merged. Fixed: static symlink/NUL containment, /api prefix, concurrent start. Waived: stop-during-start (documented), at<=0 400, wording nits. Contract moved HTTPS to tailnet :8443 (Mac :443 already used by another app).
- W1-remote-ui merged after fixes (8443, timeout, surfaced failures).
- W1-pwa merged after fixes. Wave 1 complete. W2-wire running.
- W2-wire merged (de1a944). dist/PhotoCull.app (dev) bundles pwa/. Next: owner tries phone culling on dev build; decide Linux build approach (Docker on the home server recommended).

### 2026-11-21
- Working on the home server itself (no Swift on host): build/verify Linux in `swift:6.1-noble` Docker. Baseline: PhotoCullServer already builds on Linux; Core fails on Darwin/ImageIO.
- Plan: L1-core first (blocker), then L2-serve + L3-deploy in parallel against a fixed CLI contract. Implement: Pi DeepSeek V4.1 Flash (high); review: Pi GLM-5.3 (high).
- L1-core merged. Review clean on code; fixed: Linux docs now use swift:6.2-noble (6.1 can't parse Hummingbird 2.29's tools-version and re-resolves Package.resolved). Waived: st_dev Int32 truncation in FinalizeIdentity (needs same inode+type across devices sharing low 32 bits), Ingest mtime re-apply `try?` (only affects EXIF-less fallback dates on Linux), Config fstat error text. L2-serve running.
- L2-serve merged (a3c0991). Fixed: REAL gate refuses symlinked inbox/archive/dump (a symlinked inbox could write sidecars into the real library); docs say root + parent must be writable only by the service user (checks run once). Waived: dead `?? ""` on token path, `--port=N` form unsupported. PID-1 signal handling covered by compose `init: true`. L3-deploy in review.
- L3-deploy merged (2e55ba3). Review: no high/medium. Fixed: docs set env vars before using them, warn about an existing serve handler on the backend port, .env excluded from build context, restart-loop-on-refusal noted. Final check on merged main (swift:6.2-noble): build OK, 312 checks PASS, Package.resolved untouched, image builds. Not pushed. Next: owner verifies macOS (`scripts/test.sh`) and deploys; then Mac -> server sync (previews first).
- Mac check of L1–L3 on main (ab97564): `scripts/test.sh` CHECKS 21, FAILURES 0; `photocull-serve` builds on macOS.

### 2026-12-05
- Pushed main (re-authored the unpushed log commit with the noreply email; GitHub refused the private one).
- S1-sync started (Mac → server: previews, JPG, RAW minus rejects; resumable, SHA-256; auto + "Sync now"). Workflow changed: Pi Claude Opus 5.5 (high) implements in a worktree, Pi GPT-6.2-sol reviews. Eviction, decision sync, Finalize, Immich stay out of scope.
- S1-sync implemented on `t3/mac-server-sync` (442ddb9, ad16d62) after two interrupted runs: contract §7, `/api/sync/...` on photocull-serve only, manifest-first listing, staged + SHA-256 commits, resume, health `mode`/`upload` gate, Settings → Server sync. Implementer reports test.sh green, Linux build OK, DEV curl + SyncClient e2e pass, no real-data writes. GPT-6.2-sol review (2nd try; 1st was blocked by OpenAI's cyber filter): do not merge as-is. High: name validation misses a slash joined to a combining mark. Medium: concurrent retry can unlink a newer partial; symlink checks on writes only; open phone session never retries a late preview (rev/URL unchanged); RAW-only photos skipped; same-stem file on disk can shadow an upload. Low: preview only signature-checked; abandoned partials (waived: server Finalize will clean; documented).
- S1-sync review fixes committed on `t3/mac-server-sync` (7c4b126) after switching the fix worker to Gemini 4 Neon: UTF-8 byte path validation, stable per-file `.lock` + fstat/fstatat checks, `FinalizeDirectory`/`O_NOFOLLOW` on reads & macOS preview generation + manifest re-validation, `-pending` preview URL + manifest/preview-aware `rev`, RAW-only sync support & duplicate/non-syncable failure reporting, one-JPG/one-RAW-per-stem collision policy, structural JPEG preview validation (1..2048), and doc updates (incl. abandoned partials).
- GPT-6.2-sol re-review of `7c4b126`: `merge after fixes` (1 High: NFC/NFD Unicode collision accepted on Linux & traps `FilePairs.scan`; 5 Medium: unpinned child opens/preview reads/ImageIO write, poll sidecar-vs-rev race, preview readiness vs serving disagreement, in-progress ingest vs timer sync race, >200-byte stem temp/cache name overflow; 2 Low: scanless JPEG 204 + immutable preview ETag not reflecting replacement bytes, unsupported-only non-empty folders reporting "Up to date").
- Follow-up fixes committed on `t3/mac-server-sync` (7685061): exact UTF-8 byte filename checks & non-trapping UTF-8 scan sort, `openat`/`mkdirat` pinned child dirs + FD preview reads + in-memory `encodeJPEG`, single-snapshot `loadWithBytes`/`applyWithBytes` rev hashing, unified `sessionPhotos` preview readiness + macOS `canDecode`, atomic `.photocull-ingest-tmp` publish + `ServerSync.setIngesting`, short temp names + NFC/hashed cache basenames, SOS/scan-data JPEG validation + content-hashed preview ETags, and non-empty unsupported/non-date folder errors.
- GPT-6.2-sol re-review of `7685061`: `merge after fixes` (1 High: unpinned ingest staging parent symlink escape; 3 Medium: `moveItem` cross-volume fallback, ImageIO reopening original by path, APFS `sha256-` stem aliasing; 2 Low: concurrent save making poll 500 via FinalizeSidecar, first macOS preview GET ETag mismatch + embedded rev).
- Final fixes committed on `t3/mac-server-sync` (14671aa): pinned `inbox/.photocull-ingest-tmp/<run>` staging + `exclusiveRename` with dot-folder skip in `Library`/`SyncClient`/`CoreCullBackend`, FD-pinned `readSource` + `ImagePipeline.load(data:)`, `.h-` dot-prefixed hashed cache namespace, concurrent-save-safe `Session.loadWithBytes`, matching 3-field local vs 4-field uploaded preview ETags, and preview-aware embedded `rev`. Verified macOS `scripts/test.sh` + builds + DEV checks, pinned Linux podman build, `Package.resolved` unchanged, and real-data isolation. Final GPT-6.2-sol verification running.
- GPT-6.2-sol verification of `14671aa`: the 6 prior items all resolved; `merge after fixes` with 2 Medium + 1 Low, all in Ingest (one open FD per date hit EMFILE at 256 FDs; the pinned copy lost mode/xattrs and ignored failed mtime writes; a run could remove another run's staging parent). The quota died mid-fix; picked up on Pi: fixes committed (`1d0ae4f`) after macOS checks + pinned Linux build + real-data isolation re-check.
- Merged S1-sync into main (`f481ca2`, no-ff). `scripts/test.sh` on merged main: CHECKS 21, FAILURES 0. Not pushed. Owner next: deploy per docs/HOME-SERVER.md, then Settings → Server sync on the Mac.
