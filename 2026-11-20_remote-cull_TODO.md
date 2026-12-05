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
- [x] W2-e2e: run dev build headless server against seeded dev library, drive API + PWA, verify no real-data writes

## Wave 3 — home server
- [x] L1-core: Core + Server + Host + tests build on Linux (swift:6.1-noble Docker); Darwin/ImageIO behind `#if canImport`; macOS-only app target; Linux PreviewStore serves cached previews only
- [x] L2-serve: `photocull-serve` executable, own data root, DEV default + REAL behind `--real` + marker file
- [x] L3-deploy: Dockerfile + compose (host network, 127.0.0.1) for the home server, tailscale serve :8443 docs, dev-mode e2e against the container
- [x] Owner: verify macOS build/tests on the Mac after L1 (`scripts/test.sh`) — not checkable on Linux
- [ ] Owner: create REAL data root + token on the home server and start the service (docs/HOME-SERVER.md); pick a free tailnet port and check for an existing serve handler on the backend port
- [x] Mac → server sync: previews first, then originals (JPG before RAW, skip RAW of rejects), resumable, hash-verified
- [x] Per-file sync state + card “safe to wipe” (server status is the only evidence; rejected RAWs excluded, undecided photos must be complete)
- [ ] Mac cache eviction (only after server hash match; deferred to server-side Finalize → macOS Trash)
- [ ] Decision sync Mac ↔ server via the same change API (offline queue on Mac)

## Wave 4 — Finalize on server → Immich
- [ ] Server-side Finalize (Linux port: no macOS Trash; server trash folder with retention)
- [ ] Immich upload API for keepers (checksum dedupe; RAW+JPG grouping via the stacks API — Immich has no auto-stacker), delete own copy after confirm
  - [x] W4b: `PhotoCullImmich` client library (ping + streamed upload, SHA-1 pre-dedupe, cancellable, 2 per client); not wired yet
- [ ] Cropped keepers: rendered on Mac before Finalize, uploaded as separate asset
- [ ] Optional Immich target for single-machine users

## Homelab facts (2026-11-20, read-only survey)
- Ubuntu x86_64 home server, 8 cores, 7.5 GB RAM, Tailscale on, Docker
- Immich v3 via compose, ML disabled, own RAW+JPG auto-stacker; Immich owns its upload library (never put PhotoCull data inside it)
- Shared data disk with ~400 GB free

## Log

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
- Owner decisions: this slice builds the safe-to-wipe indicator only — Mac original eviction waits for server-side Finalize (Wave 4) and will move files to the macOS Trash. All implementer and reviewer agents are now Pi DeepSeek V4.1 Flash (thinking max); the coordinator writes briefs, verifies live-data isolation and merges. Live data stays untouched: fixtures/dev libraries/temp dirs only.
- W2-e2e done on merged main (DeepSeek, fixtures only): API + PWA + mode-gate refusals all green, token never logged, live-data find empty (re-verified by coordinator). Two doc nits found, deferred to the decision-sync slice: §2 says a cleared decision "removes it from its map" but the app intentionally writes an `.undecided` value back (crop/tilt/rotation clears do remove); §3 "replaying a queue is idempotent" is only approximate for a future-dated `at` (per-request clamp can bump the stamp).
- Parallel wave of 4 small tasks launched (S2-state was already running): W2-e2e (headless DEV validation of main, no code changes), W4a server-side Finalize (archive + trash-with-retention + staging cleanup; closes the abandoned-partials waiver), W4b Immich upload client module (library only, no wiring). Deferred until these land: two-way decision sync and Mac-side crop rendering (both touch the same files as running tasks).
- W4b merged (`8ed458e`): Immich v3 client library. Review (DeepSeek): no high; fixed cancellation not reaching the transfer or the queue, untyped local I/O errors, and two doc errors (deviceAssetId was removed in v3, not v2; Immich v3 has no automatic RAW+JPG stacking, so the Finalize hand-off must group via `/api/stacks` if wanted). Coordinator re-verified on merged main: `scripts/test.sh` 21/0, full Linux build incl. PhotoCullImmich, Package.resolved unchanged, live-data find empty. Open for the hand-off: point `TMPDIR` at disk in the container before uploads ship.
- S2-sync (per-file sync state + card “safe to wipe”) implemented on `t3/per-file-sync-safety`. Each pass ends with `GET S` and records the server’s per-file states in `.photocull-sync/<digest>/state/<date>.json`; `SyncRunResult` carries fresh per-session `verified/required/safeToWipe` to the app, which clears them when a pass fails. Sessions list shows a shield on safe sessions; Settings → Server sync lists X/Y verified per session. No eviction; contract §7 documents the definition and defers eviction to server Finalize.
- S2-sync review of `f052552`: `merge after fixes` (2 Medium, 4 Low). Medium 1: the answer outlived its premise — decision/edit writes, merged phone writes, pair repair and outside-Ingest copies never invalidated it, and the claim reused the upload-time reject set (only refreshed when a RAW was pending). Medium 2: sessions with entries the sync cannot send still claimed safe (`FilePairs.scan` skips subfolders, dotfiles, unconfigured extensions), so `IMG_4.JPG` + `CLIP.MOV` read "1/1 safe". Fixes committed (`e87d192`, `abda1f7`): unsyncable non-dot files/folders block with a reason, the reject set and folder are re-read at the end of each pass (a file that lands mid-pass blocks too), per-file `state/<date>.json` persistence dropped (never read; only the hash cache remains, and the recorded-name union with it), `checked` = when the server answered, 2-minute freshness fence in `SyncSessionStatus`, `ServerSync.invalidateStatuses()` (clear + one debounced pass) called from every decision/edit write, merged phone writes and the post-file-operation hook (ingest, pair repair, Finalize, cleanup), Settings shows "checked N s ago" and the block reason, sidebar status lookup is a dictionary. Contract §7 says what invalidates, what expires, and where the answer comes from. Validation: `scripts/test.sh` 0 failures, pinned `swift:6.2-noble` `photocull-serve` build, 18-check DEV e2e against `photocull-serve` (extra `.MOV` blocked, local and server-side un-reject blocked until the RAW is verified, stale `checked` not safe, mid-pass copy blocked, all-verified still safe), no writes under real data.
- S2 merged (`5b05da1`): doc/TODO conflicts with W4b resolved by keeping both (S2's §7 wording + W4b's §8/§9 Immich sections). Coordinator re-verified on merged main: `scripts/test.sh` 21/0, pinned Linux `photocull-serve` build, Package.swift/resolved unchanged, live-data find empty. W4a (server Finalize) fixes still running; it also touches SyncClient (finalized-date skip), so expect a code conflict there.
