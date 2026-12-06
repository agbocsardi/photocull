# Portable image pipeline — TODO

Design and owner decisions: `docs/IMAGE-PIPELINE.md` (§9). Integration branch:
`t3/portable-image-pipeline-design`; slices merge here, then main after an owner OK.
Implement with Pi DeepSeek V4.1 Flash (thinking high), one worktree per slice; review
each slice with a fresh DeepSeek agent before merging. No new tests beyond the approved
golden-hash check. Live data stays untouched: fixtures, synthetic images and DEV
libraries only.

## Fixed interfaces (set by the coordinator; change them only through the coordinator)
- C ABI: `image-core/include/photocull_image.h`, mirrored by `image-core/src/ffi.rs`.
- Rust API: the signatures in `image-core/src/lib.rs`, `raw.rs` and `color.rs`.
- Quality: previews q88 4:2:0, exports q95 4:2:0, optimized Huffman (`lib.rs` constants).
- Linking (spike verified with CommandLineTools only): C target `CPhotoCullImage` with
  `linkedLibrary("photocull_image")` plus `-L` pointing at the cargo output.

## Phase 1 — core and plumbing (parallel)
- [x] P1-jpeg: `src/jpeg.rs` (TurboJPEG decode with a fixed DCT-scaling rule, encode,
  APP1/APP2 parsing: orientation, ICC reassembly, Adobe RGB hint, EXIF rewrite with
  Orientation = 1 and the thumbnail dropped), `probe`, `preview` (orientation remap,
  Lanczos3, sRGB), and `color.rs` (fixed-point matrix/TRC → sRGB)
- [x] P1-geometry: `src/geometry.rs` — `crop_rect` (ImagePipeline.crop rounding), fused
  sampler (EXIF orientation → quarter turns → tilt rotate-to-fill → crop; bilinear,
  8-bit fixed-point weights; matrix quantized to 2⁻²⁰) on RGB8/RGBA8 buffers, `render_rgba`
- [x] P1-raw: `src/raw.rs` — RAF header plus TIFF IFD walk (IFD0 chain, SubIFDs, EXIF
  IFD, 0x0201/0x0202, RW2 0x002E, Compression 6/7 strips), largest candidate, IFD0
  orientation, bounds-checked and capped
- [x] P1-plumbing: `scripts/build-image-core.sh` (host / universal macOS / Linux),
  `Package.swift` C target + `PhotoCullImage` Swift wrapper (Data in, Data out, typed
  errors), test.sh/check-all.sh and build-app.sh hooks, Dockerfile Rust stage,
  release.yml, `docs/DEVELOPMENT.md`

## Phase 2 — glue and adoption
- [x] P2-render: `render()` (decode full-size → sampler → encode with the metadata
  policy) and the golden-hash check (`image-core` check binary over synthetic inputs:
  8 orientations, turns, ±tilt, crop, P3, RAW containers) wired into `check-all.sh`;
  hashes equal on the Mac and in `swift:6.2-noble`
- [x] P2-previews: `PreviewStore` generates through `PhotoCullImage` on both platforms
  (`formatVersion` 2, Linux warm-up, RAW-only stems previewed), `#if canImport(ImageIO)`
  gates removed there, REMOTE-CULL §4/§7 updated
- [x] P2-edits: `ImagePipeline.export` → `pc_render`; Finalize `.applyCrop` and
  `ImmichEdits.render` portable (Linux `unsupportedPlatform` paths gone); `EditRenderer`
  → `pc_render_rgba`; `coverScale` from the core; `renderVersion` in the C2 edit fingerprint

- Note for P2-previews/P2-edits: `scripts/lib/check-build.sh` builds Core and the app
  checks with raw `swiftc` and links `libPhotoCullCore.a` without
  `-L .build/image-core/lib -lphotocull_image`; the first Swift import of `PhotoCullImage`
  must add those flags there (and `-I` for the C module).

## Phase 3 — phone edits
- [x] P3-api: REMOTE-CULL §3 `crop`/`tilt` changes with stamps, `DecisionSync` for all
  four fields, server Finalize renders edited keepers for the §9 hand-off, Mac
  `.photocull-edits` upload deprecated
- [x] P3-pwa: phone crop overlay and tilt slider (normalized geometry, `coverScale` in
  JS checked against the core)

## Later / optional
- [ ] Portable EXIF for the Linux inspector (keep ImageIO `captureDate` on the Mac)
- [ ] CR3 embedded previews

## Log

### 2026-12-06
- Design committed (`ffdfb04`). Owner decisions: visual change OK, EXIF carried in
  exports, golden check OK, Rust toolchain OK, no Rune spike, RAW-only previews yes.
- Server run (x86_64 AVX2, Docker capped at 4 CPUs): every output hash identical to the
  Mac's; preview 155 ms, full-size tilt + crop ≈ 500 ms. JPEG quality calibrated (doc §8).
- Coordinator set the fixed interfaces (crate skeleton, header, FFI with panic guards,
  stubs); SwiftPM link spike passed with CommandLineTools only. Phase 1 launching.
- P1-raw merged (`f88d7fe`). Review: merge after fixes. Fixed on merge: candidates must be
  8-bit SOF0/1/2, so DNG/CR2 lossless-JPEG raw data can no longer win as the "largest
  preview" (checked with a synthetic DNG-shaped file); documented ORF (MakerNote, not
  walked), plain-TIFF container check, multi-strip/tiled skip. Waived: ORF MakerNote, nits.
  Process slip: that reviewer read real RAW files from ~/Pictures read-only (nothing
  written; live-data find empty). Later briefs forbid reading ~/Pictures at all.
- P1-jpeg done (`d4220c9`), in review. Planned tweak: DCT-scaling rule to "scaled long
  edge >= max_edge" so 24 MP previews take the ½-scale fast path.
- P1-geometry merged (`ca73e1d`): tilt valid at exactly ±45 (the slider reaches it),
  CropRect doc says turned+tilted frame. P1-jpeg merged (`2509aa0`): DCT rule changed to
  "scaled long edge >= target" (24 MP preview 130 ms incl. decode/resize/encode),
  colorimetric-only sRGB detection, RAW orientation only when the embedded JPEG has no tag,
  oversize ICC/EXIF dropped not truncated. P2-render launched. Found by P1-plumbing:
  the runtime image lacks libcurl, so photocull-serve cannot start (pre-existing since the
  Immich hand-off); fix on the plumbing merge.
- P1-plumbing merged (`3828604`). Fixed on merge: renderRGBA buffer-length check, the
  runtime image installs libcurl + CA certs (photocull-serve now starts: `--help` prints
  usage; image 260 MB, up from 242 MB), loud failure when CI lacks cargo, a runnable Linux test
  recipe in DEVELOPMENT.md. `scripts/test.sh` 21/0 on the merge. Note: the podman VM's
  git protocol v2 to GitHub is broken; local image builds need `protocol.version 0`.
- P2-render (`ff2597d`) reviewed: merge after fixes (stale EXIF dimension tags, LONG
  orientation passthrough, export ICC not in golden, check not wired). Golden set already
  matches on the home server (x86_64 AVX2), Rosetta and arm64 Linux. Fixes delegated.
- P2-render merged (`d337afe`, `ff2597d`): `render()` with the metadata policy,
  `examples/golden.rs` + `golden.txt` (109 cases), `scripts/check-image-core.sh`.
  Review fixes (this slice): exported EXIF must be *truthful* or it is dropped —
  ImageWidth/ImageLength and PixelXDimension/PixelYDimension rewritten to the output
  size, Orientation set to 1 (SHORT or LONG count 1, and `exif_facts` now reads the LONG
  form so decode and export agree), an Orientation that cannot be made 1 drops the whole
  EXIF, and unlinking IFD1 now also zeroes the thumbnail bytes it referenced (0x0201/
  0x0202, or a single 0x0111/0x0117 strip) so a crop cannot leave the discarded region
  recoverable. Golden gained the ⅛ and ½ DCT-scaling preview branches (long edges 2048
  and 512), an Orientation-as-LONG-6 source, an EXIF that restates its own size plus a
  real thumbnail extent, `p3/render` (identity and crop+turn) and `adobergb/render`, and
  a `core/render-version` case; `--check` now rejects duplicate lines. The RAW
  render-error case is single (all three containers hash the same string). The check runs
  in `run_regular()` (`scripts/test.sh`) and shares `.build/image-core/target` with
  `build-image-core.sh`; warm runtime 0.10 s. RENDER_VERSION stays 1 (nothing shipped). Coordinator on merge: no thumbnail zeroing
  when IFD0's next link is 0 (offset 0 would have zeroed from the TIFF header).
  Documented the accepted limitation in §5 rule 5: Adobe-RGB-hint sources export their
  pixels unconverted with no profile, as the ImageIO export does.
- P2-render merged (`5866c45`) with the fixes: golden 109/109, wired into test.sh.
- Coordinator (`9a1d7c8`): check-build.sh now links PhotoCullImage + the Rust staticlib
  (explicit modulemap with `link`, wrapper check module); a probe import linked in every
  check binary. check-image-core.sh pins MACOSX_DEPLOYMENT_TARGET (a shared target dir
  had rebuilt libjpeg-turbo for macOS 27 → link warnings). P2-previews and P2-edits
  launched in parallel (disjoint files).
- P2-edits merged (`ab8a796`): atomic export write (no write-through of a planted
  symlink), grayscale editor sources drawn in sRGB (blank canvas before), CMYK documented.
  Fixed on main: fixture-startup UserDefaults shadow lacked stringArray (`f84625a`), so
  `check-all.sh --with-fixture-startup` is green again.
- P2-previews merged (`a842448`): `.jpg.none` negative marker (listings no longer
  re-read unrenderable RAWs every poll), render failure after probe = pending/404 not 500,
  three render slots, canDecode removed. Linux photocull-serve + PhotoCullTests 312/312.
  Phase 2 done; P3-api next.
- P3-api merged (`16be5d1`) after fresh DeepSeek review (`merge after fixes`). Fixed on
  merge: (H1/M1/L1) edit rendering moved inside `Finalize`'s locked `beforeMoves` hook
  (after all readiness, trash and strict-archive checks pass, using the locked sidecar and
  pairs), removing `discardRenders` so concurrent/refused finalizes never wipe edits or
  waste CPU; (M2) a failed server render preserves any existing Mac-uploaded render while
  pruning identity/rejected stems; (M3) `DecisionSync` falls back to `decision`/`rotation`
  on HTTP 400 from an older server; (L2/N1) crop/tilt normalized before push via shared
  `Session.normalizedCrop`/`normalizedTilt`; (L3) fd-based `SyncStore.pruneEdits`; (L4)
  `SessionStore.applyWithBytes` snapshots bytes before mutating so `changed` is accurate;
  (N5/N6/N7) >255-byte render name guard, `@Sendable` log fix, doc touch-ups. Verified:
  `scripts/test.sh` 21/0, `PhotoCullTests` 491/491 macOS + 312/312 Linux (`swift:6.2-noble`),
  `/tmp` race/fallback/refusal/sync probe 0 failures, podman stopped, live-data find empty.
  Launching P3-pwa next.
- P3-pwa merged (`729c261`) after fresh DeepSeek review (`merge after fixes`). Fixed on
  merge: (H1/M3) explicit `#stage-img` `left`/`top` positioning instead of `inset:0;
  margin:auto` so odd quarter turns of landscape photos stay centred in the turned canvas
  (verified in headless Chrome across all 72 size×turn×tilt×crop cases: max error 125 px →
  0.000091 px); (M1) nearer-edge `hitHandle` with bounded inward zone so small crops keep
  all 8 handles and interior `move` on touch; (M2) `cropDrag.active` guard against
  second-finger hijack; (L3/L5/Nit) handle squares clamped inside the canvas, stale
  viewport cleared on photo switch, tilt halves rounded away from zero to match Swift.
  Verified: `node --check`, JS unit checks, 72-case Chrome DOM parity check,
  `scripts/test.sh` 21/0 (491 core checks, 109 goldens), podman stopped, live-data find
  empty. All planned phases (1–3) complete on `t3/portable-image-pipeline-design`, ready
  for owner review and merge to `main`.
- Full-branch correctness + code-quality audit (Gemini 4 Neon) applied on
  `t3/portable-image-pipeline-design`:
  - `image-core`: accept `0xC4` (DHT) / `0xC8` / `0xCC` (DAC) before SOF0 in RAW previews
    (`raw.rs`), accept LONG IFD0 orientation in `raw.rs`, fix transposed `SRGB_TO_XYZ_D50`
    comparison in `color.rs` `is_srgb`, accept TIFF `TYPE_IFD` (13) for ExifIFD + guard
    `zero_thumbnail` against overlapping TIFF header/IFD0 (`jpeg.rs`), bound `len <= isize::MAX`
    in `ffi.rs`, enable `turbojpeg` `require-simd`, add `srgb-icc` (asserting `AlreadySrgb`
    fast path) and `raf-dht-first` golden cases (116 total, byte-identical on macOS + Linux).
  - Swift/scripts/docs: `PreviewStore.previewStatus` is now `fstatat`-only (no whole-file
    reads on 5 s polls) and sanitizes host paths in `PreviewError`; overflow-safe
    `ImageCore.renderRGBA` guard; mod-4 `quarterTurns` in `ImagePipeline.export`; dead
    `load(data:)`/`encodeJPEG` removed; `ImmichEdits.isEdited` removes dummy-path double
    plan; `build-image-core.sh` requires `nasm` on x86_64/`UNIVERSAL=1`; `check-build.sh`
    hashes `photocull_image.h` + staticlibs and `run-checks.sh` builds `image-core` for
    standalone checks; stale comments/docs (`CORE-SPEC.md`, `DTO.swift`, `DecisionSync.swift`,
    `PhotoCullImage.swift`) fixed.
  - PWA: `Orig` preset uses turned canvas aspect; `setDraftTilt` syncs slider input value;
    `closeCropEditor` resets `cropDrag` and runs on view exit (`setView`); `onDropped` clears
    dropped 400/404 keys from `state.pending` and re-polls; `cropDrag` hoisted above `init()`.
  - Verified: `scripts/check-all.sh --with-fixture-startup` (491 core checks, 116 goldens,
    21/0 regular checks, 154 fixture-startup checks), standalone `scripts/check-edit-rendering.sh`,
    Linux `swift:6.2-noble` (`photocull-serve` + 116/116 goldens + 312/312 `PhotoCullTests`),
    headless Chrome E2E on PWA fixes, podman stopped, live-data find empty.
