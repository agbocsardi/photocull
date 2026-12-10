# Portable image pipeline — design

Status: **accepted 2026-12-06**, being implemented per `2026-12-06_image-pipeline_TODO.md`.
Owner decisions are recorded in §9.
Nothing here changes product code. Benchmarks used synthetic images only, built in a
scratch crate outside the repository.

## 0. Summary

- **Problem.** Decoding, orienting, downscaling, crop/tilt/rotation and JPEG encoding all
  go through ImageIO/CoreGraphics. Because of that, `photocull-serve` (Linux) cannot
  make previews, cannot render edited keepers, and a second renderer would produce
  different pixels from the Mac's.
- **Recommendation.** Keep the Swift app and add one small **Rust image core**
  (`image-core/`, a crate with a C ABI). It links **libjpeg-turbo** (TurboJPEG 3 API,
  vendored source, static) for decode and encode, and **fast_image_resize** for Lanczos3
  downscaling. Rotation, tilt and crop are about 200 lines of our own fixed-point Rust,
  done in one pass. The Mac app, Finalize, the Immich render and `photocull-serve` all call
  the same core, so their output is byte-identical by construction. The Mac keeps ImageIO
  for interactive display (browsing, zoom, thumbnails).
- **Measured.** A 6000×4000 (24 MP) JPEG becomes a 2048 px preview in about **133 ms**.
  A full-size tilt + crop render takes about **270 ms**. Both were measured on arm64 in a
  Linux container with 4 vCPUs. On the home server (x86_64, AVX2, Docker capped at 4 CPUs)
  the same steps took 155 ms and about 500 ms. The outputs were **byte-identical** on
  arm64 macOS, arm64 Linux, x86_64 SSE4.1 (Rosetta) and the home server's x86_64 AVX2. The core adds about 3–4 MB to the
  binary. libvips would add about 129 MB to the Docker image.
- **Runner-up.** libvips via a system library. It wins if PhotoCull ever needs many
  formats (HEIC, TIFF, PNG, RAW development), streaming of huge images, or smart crops.
  It cannot give byte-identical output across architectures, and bundling it into a
  notarized universal Mac app is heavy.
- **Rune / full Rust rewrite.** This is a real long-term option, but **not now.** Rune
  is six weeks old, pre-release, and pinned to a git revision of forked winit/wgpu
  (§6). A rewrite would not solve the image problem any better than the Rust core does.
  The core is the piece a future Rust app would reuse unchanged, so choosing it now keeps
  that door open.

## 1. Inventory of Apple image APIs today

| Where | API | What it does | Must preserve |
|---|---|---|---|
| `ImagePipeline.load(url:/data:maxPixel:)` | `CGImageSourceCreateThumbnailAtIndex`, `FromImageAlways`, `WithTransform`, `ShouldCacheImmediately` | Decode, downscale so the long edge ≤ `maxPixel`, apply EXIF orientation. Resampler is Apple's, unspecified. | Orientation semantics (all 8 cases); "long edge ≤ N". The exact pixels can change. |
| `ImagePipeline.embeddedThumbnail` | thumbnail with `FromImageAlways:false`, `IfAbsent:false` | The JPG's embedded EXIF thumbnail (~160 px) as an instant placeholder (`ImageLoader`, Mac only). | Mac display only. Keep on ImageIO. |
| `ImagePipeline.thumbnail` | thumbnail with `IfAbsent:true` | 256 px filmstrip/session thumbnails (`ThumbnailStore`, `HeadlessCheck`). | Mac display only. Keep on ImageIO. |
| `ImagePipeline.orientedPixelSize` | `CGImageSourceCopyPropertiesAtIndex` | Pixel size with orientation 5–8 swapped (export, `AppState` aspect math, checks). | Exact (it is metadata, not pixels). |
| `ImagePipeline.crop` | `CGImage.cropping(to:)` | Normalized top-left rect → pixel rect: floor of origin, round of size, clamp. | **Exact integer rect math.** It is the contract with the sidecar's `CropRect`. |
| `ImagePipeline.rotateQuarter` / `applyOrientation` | `CGContext` + affine, `interpolationQuality = .none` | Lossless quarter turns and flips; RGBA premultiplied in the source colour space. | Exact (a pure pixel shuffle). |
| `ImagePipeline.coverScale` | Swift math | Scale so a rotated canvas stays covered. Shared with the GPU live-tilt view (`ImagePane.liveTiltImage`). | **Exact formula** (the editor overlay depends on it). |
| `ImagePipeline.rotateToFill` | `CGContext.rotate/scale/draw`, default interpolation | Tilt about the centre, scaled up by `coverScale`, same canvas size, source colour space. | Geometry exact. Interpolation may change (tilt always magnifies, so bilinear is enough). |
| `ImagePipeline.export` | the above + `writeJPEG` *(now `ImageCore.render`, q95)* | Order: quarter turns → tilt → crop → JPEG at `exportQuality` 0.9. With no edit, a byte copy. Used by Finalize `.applyCrop` and `ImmichEdits.render` (the Mac's cache, and the server's own Finalize renders in REMOTE-CULL §8). | Order and geometry exact; byte copy when there is no edit. |
| `ImagePipeline.encodeJPEG` / `writeJPEG` | `CGImageDestination`, `LossyCompressionQuality` | JPEG encode. **Metadata: none is copied** (verified: DateTimeOriginal, Make and Orientation are all absent from today's edited export). The **ICC profile is kept** (a Display P3 source stays P3). | Owner decision (§7 Q2). Proposal: keep the ICC and carry EXIF with orientation reset to 1. |
| `PreviewStore.generate` + `sRGB()` | `load(data:)` at 2048, then a `CGContext` redraw into sRGB when the source is not sRGB, quality 0.8 | Remote-cull previews: long edge ≤ 2048, orientation applied, no edits, sRGB, `formatVersion = 1`. Mac only; Linux serves cached or uploaded previews. | 2048 rule, orientation, sRGB, the cache/ETag/stamp machinery. The pixels can change (bump `formatVersion`). |
| `PreviewStore.previewStatus` | `ImagePipeline.canDecode` (64 px decode) | "Can this host make a preview?" | Semantics only. |
| `ExifReader` (`Exif.swift`) | `CGImageSourceCopyPropertiesAtIndex` | Inspector fields, orientation, and **`captureDate` for Ingest date folders**. Linux: file size only. | `captureDate` must agree exactly with today's (it names folders). Ingest is Mac-only, so keep ImageIO there. |
| `EditRenderer` (App) | `rotateQuarter`, `rotateToFill`, `crop` on the displayed image *(now `ImageCore.renderRGBA`)* | "Exact pipeline" preview of the edit at **display resolution** (not full-size). | Geometry matches the export. Pixels can only match at the same input resolution (§5). |
| `RemoteCullSupport.QRCode` | CoreImage `CIQRCodeGenerator` | Pairing QR. | Unrelated. Keep. |
| Tests/Harness | `CGContext`, `CGImageDestination` | The synthetic fixture `20240503-DSCF2771.jpeg` (2048×1365, Fuji EXIF) and pattern images. | The repo ships **no fixture image files**; every check generates its own images. |

**RAW.** Nothing decodes RAW today. Previews are generated only for stems with a JPG
(`allowGenerate: item.jpg != nil`). RAW-only stems get no preview, and ImageIO's RAF/RW2
metadata reads are best-effort. **The portable pipeline needs JPEG only.** A later option
is a preview for RAW-only stems from the JPEG embedded in the RAW (LibRaw `unpack_thumb`
or rawler). That is extraction, not development, and it is out of scope.

**Display path vs export path.** The Mac's display path (`ImageLoader`, `ThumbnailStore`,
embedded previews, SwiftUI `Image`, GPU live tilt) is interactive and macOS-only, and it
benefits from ImageIO's hardware decode: ImageIO measured 80 ms for the 2048 px decode,
against 133 ms for the core. Only artefacts that leave the process and must match across
hosts need the portable core: previews, edited exports, and Immich renders.

## 2. Library options

Measurements are from the scratch benchmark (§8) on one synthetic 6000×4000 q92 4:2:0
JPEG of 8.7 MB. "Preview" means decode, downscale to 2048×1365, and encode at q80.

| Option | Speed (24 MP) | Memory | Cross-host identical? | Colour / metadata | Maturity, licence | Build (macOS + Docker) | Swift interop |
|---|---|---|---|---|---|---|---|
| **libjpeg-turbo (TurboJPEG 3) + fast_image_resize + own geometry, in a Rust crate** | Preview **133 ms** (DCT ½ scaling + Lanczos3) / 186 ms (full decode). Tilt+crop **271 ms** (4 threads), 437 ms (1 thread). | Full decode is 68 MB RGB. A fused render needs ~150 MB per job. | **Yes, measured**: same SHA-256 on arm64 macOS, arm64 Linux, x86_64 SSE4.1 and the home server's x86_64 AVX2; SIMD and scalar resize equal; libjpeg-turbo 3.1.0 vendored = 3.2.0 Homebrew. | ICC: we read and copy the APP2 segments ourselves; sRGB conversion in our own code (§5). EXIF: `kamadak-exif` 0.6.2 for reading (security fix 2026-11); a raw APP1 copy for writing. | libjpeg-turbo 3.1.x/3.2 (BSD-style/IJG/zlib), the standard everywhere. `turbojpeg` crate 1.5.1 (2026-07). `fast_image_resize` 6.2.0 (2026-11, MIT/Apache). | cargo + cmake (+ nasm on x86_64) at build time; static, no runtime deps. Adds ~3–4 MB to the binary. | C ABI via cbindgen, wrapped by a small Swift target. |
| Pure Rust: `zune-jpeg` + `jpeg-encoder` + `fast_image_resize` | Preview 208 ms (full decode). zune decode 131 ms vs turbo 104 ms. | Same as above. | Matched on the three hosts tested, but its x86 AVX2 IDCT path was not exercised (Rosetta has no AVX2). Its pixels differ from libjpeg-turbo's, which is fine if it is used everywhere. | Same as above. `jpeg-encoder` gave 15% bigger files at "q80". | zune-jpeg 0.5.15 stable, 0.5.16 in RC (2026-10). jpeg-encoder 0.7.1. Younger than libjpeg-turbo. | **No C toolchain**: plain cargo. | Same. |
| `image` crate 0.25.10 (uses zune-jpeg) | ≈ pure Rust plus overhead. | Higher (DynamicImage copies). | As above. | Orientation helpers, `moxcms` ICC. | Very widely used (Rune uses it). | cargo only. | Same. |
| libvips 8.19 (C, system library or Rust bindings) | `vipsthumbnail` 0.28–0.34 s incl. process start (Debian 8.16, arm64 container). Arbitrary-angle `rotate` + crop 1.3–1.7 s. Quarter-turn + crop 0.2 s. | **Lowest**: streaming; thumbnail 98 MB RSS, crop 63 MB. | **No guarantee.** Float pipelines, compiler FMA contraction, and Highway SIMD differ per architecture. | Excellent: `autorotate`, ICC via lcms2, metadata kept, many formats. | Very mature (8.19.0, 2026-11-30). **LGPL-2.1**: fine as a shared library; static linking into the app adds relinking obligations. | Docker: **+129 MB** (95 packages on noble). macOS: bundle glib + vips + ~20 dylibs, universal, or build from source. Heavy. | System-library target (pkg-config) on Linux; bundled dylibs on macOS. |
| libjpeg-turbo + resampler in plain C (no Rust) | Same as row 1. | Same. | Same, if we write the resampler/geometry in C with `-ffp-contract=off`. | Same work. | Same. | We would maintain CMake/SwiftPM C targets ourselves. Cargo already vendors and builds libjpeg-turbo for us. | C target directly. |
| lcms2 (C) / `moxcms` (Rust) for ICC | n/a | small | Float transforms, so cross-architecture identity is not guaranteed. | Full ICC. | lcms2 2.19 (MIT, very mature); moxcms (pure Rust, used by `image` and Rune). | lcms2: C build; moxcms: cargo. | Internal to the core. |
| LibRaw 0.22.3 / `rawler` 0.7.2 | n/a | n/a | n/a | RAW decode/thumbs. | LibRaw LGPL/CDDL, had a 2026 CVE; rawler is not SemVer-stable. | — | **Not needed** (see RAW above). |
| ImageIO on Mac + a different library on Linux | — | — | **No.** This is the problem we are solving. | — | — | — | Rejected. |

ImageIO reference (Mac, same file): 2048 px preview 80 ms; full decode + q0.9 encode
280 ms (without any transform). ImageIO's "0.8" is not libjpeg's q80: its preview came
out 579 KB, against 222 KB from libjpeg-turbo at q80. Quality settings must be
re-calibrated, not copied (§7 Q3).

## 3. Recommendation

**Rust crate `image-core` (in this repo) = libjpeg-turbo via `turbojpeg` (vendored,
static, `require-simd`) + `fast_image_resize` (Lanczos3) + our own fixed-point geometry +
`kamadak-exif` for reading.** It exposes a C ABI and is wrapped by a Swift target
`PhotoCullImage` that Core depends on.

Why:

1. **Byte-identical output across hosts** is the owner's real requirement, and it was
   measured. That needs integer or fixed-point math we control. libjpeg-turbo's accurate
   (islow) DCT and colour conversion are bit-exact by design. fast_image_resize's
   convolution produced equal results for SIMD and scalar. Our geometry uses
   fixed-point weights, and its trigonometry comes from the pure-Rust `libm` crate, not
   the platform libm (Apple's libm and glibc differ in the last ulp).
2. **Speed and memory fit the server.** DCT-domain ½/¼ scaling makes previews cheap.
   One fused pass (output pixel → crop → tilt → quarter turn → EXIF orientation → source
   pixel) means a full-size edit holds only the decoded source plus the output.
3. **Battle-tested** where it matters: libjpeg-turbo is the JPEG codec of Chrome,
   Firefox, Android and libvips itself. The parts we write are small and pure.
4. **No runtime dependencies.** One static library inside both the notarized app and
   the static `photocull-serve`. Docker grows by megabytes, not 129 MB.
5. **Rust, as the owner prefers.** The same crate is the natural first brick of any
   later Rust server or app (§6).

**Runner-up: libvips.** Choose it if the scope grows into a general image tool: HEIC/
AVIF/TIFF/PNG input, RAW-only previews via its LibRaw-backed loader, smart crop, very
large images on a small machine. Accepting it means giving up byte-identity: Mac and
server output would have to be "perceptually equal" (a tolerance check), or only one
host renders. **Pure-Rust zune** is the fallback if the cmake/nasm build dependency
proves annoying. It slots in behind the same C ABI, at about 20% slower decode and
larger files.

## 4. Integration shape

```
image-core/            Rust workspace member (Cargo.lock committed, built with --locked)
  src/lib.rs           pure Rust API: probe, preview, render (bytes in, bytes out)
  src/ffi.rs           extern "C" layer, cbindgen → include/photocull_image.h (committed)
Sources/CPhotoCullImage/   C target: include/photocull_image.h (symlink to image-core's) + empty .c
Sources/PhotoCullImage/    Swift wrapper: Data in, Data out, typed errors
Sources/PhotoCullCore/     PreviewStore / ImagePipeline.export call PhotoCullImage
```

**API.** Small and stateless. It takes **bytes, never paths**: path safety (pinned
directory fds, `O_NOFOLLOW`, identity re-checks) stays in Swift exactly as
`PreviewStore.readSource` and Finalize do it today.

- `pc_probe(bytes) → {width, height, orientation, has_icc, colour_space}`
- `pc_preview(bytes, max_edge, quality) → jpeg`: orient, convert to sRGB, Lanczos3.
- `pc_render(bytes, {quarter_turns, tilt_deg, crop x/y/w/h}, quality, metadata_policy) → jpeg`
- `pc_cover_scale(w, h, deg)`, `pc_crop_rect(w, h, rect) → ints`: the geometry the Mac
  editor shares.
- `pc_free(buf)`. Every call is thread-safe. The Swift wrapper bounds concurrency
  (the server uses 2 render workers; preview warm-up keeps today's 3).

**Linking options** (shipped: option 2, `scripts/build-image-core.sh` into
`.build/image-core/lib`, linked by the `CPhotoCullImage` C target; options 1 and 3 remain
alternatives):

1. **Static library + `binaryTarget(path:)` artifact bundle.** SE-0482 (Swift 6.2)
   added static-library artifact bundles on Linux. The Docker stage builds the crate, then
   `swift build`. On macOS, an artifact bundle with a universal `.a` (built with `lipo`
   from `aarch64-` and `x86_64-apple-darwin`) needs to be checked against
   CommandLineTools-only SwiftPM (no `xcodebuild -create-xcframework`). **Spike in
   slice (a).**
2. **Fallback: `systemLibrary`/C target + `linkedLibrary("photocull_image")`**, with
   the `.a` built by `scripts/build-image-core.sh` into `.build/image-core/` and the
   library path passed by our scripts. Root-package `unsafeFlags` are allowed. Works
   everywhere, but bare `swift build` then needs the script first.
3. **Helper process** (`photocull-image` CLI over stdin/stdout). Best crash isolation
   for a decoder fed external files, with zero linking questions. Costs an extra signed
   binary in the bundle and a few ms per call. Keep it in reserve. UniFFI is overkill for
   five functions.

**Build and CI.**
- `scripts/test.sh` / `check-all.sh` run `scripts/build-image-core.sh` first (a cargo
  no-op when nothing changed).
- `build-app.sh` builds the universal `.a` when `UNIVERSAL=1`.
- `release.yml` adds `rustup target add x86_64-apple-darwin` (the runner has rustup).
- `deploy/Dockerfile` adds `apt-get install cmake nasm` + rustup (or a `rust:` stage)
  before `swift build`. The runtime stage is unchanged.
- The Rust toolchain becomes a build dependency on the Mac, in Docker and in CI
  (§7 Q5).

**Mac display stays on ImageIO.** Browsing, zoom, thumbnails, embedded previews and the
GPU live tilt keep their current speed. How the editor matches the export:

- Geometry is single-sourced. `coverScale` and the crop-rect integer math move into the
  core. Swift's `ImagePipeline.coverScale` becomes a call into it (or a checked
  duplicate), so the overlay, the GPU live tilt and the exporter use one formula.
- `EditRenderer` (the "exact pipeline" preview after Apply) calls `pc_render` on the
  display-resolution decode. That is the same code as the export, run at a smaller input.
  It matches the export **geometrically and visually**, and only a full-size render is
  pixel-identical to the export. That is the honest guarantee, and the same one the app
  gives today.

## 5. Exact-match strategy

**Rules the core enforces:**

1. One library build everywhere: vendored libjpeg-turbo pinned by `Cargo.lock`, built
   with `--locked`, the same crate versions on Mac and in Docker.
2. Decode: TurboJPEG `RGB` output, accurate DCT (never `TJFLAG_FASTDCT`), fancy
   upsampling on (the default). For previews, DCT scaling is chosen by one fixed rule: the
   smallest of ⅛/¼/½ whose decoded long edge is still ≥ the target, else full size (the
   libvips shrink-on-load rule; a 24 MP file decodes at ½, then Lanczos3 3000 → 2048).
3. Orientation: the 8 EXIF cases as an index remap fused into sampling. Quarter turns are
   lossless.
4. Resample: Lanczos3 via fast_image_resize for downscaling. Tilt uses bilinear with
   8-bit fixed-point weights. Tilt always magnifies (`coverScale ≥ 1`), so bilinear
   does not alias. The inverse matrix uses `libm::sin/cos`, quantized to 2⁻²⁰. There is
   no float math per pixel, so FMA contraction or SIMD choice cannot change a byte.
5. Colour:
   - **Previews** convert to sRGB, as today. Most camera JPEGs are sRGB or have no
     profile, which is the fast path with nothing to do. For matrix/TRC profiles
     (Display P3, Adobe RGB) the core builds an integer transform: 16-bit LUTs plus a
     fixed-point 3×3 matrix, using the profile's parsed values (moxcms or a small parser).
     That is deterministic by construction. Rare LUT-based profiles fall back to moxcms,
     with no cross-host guarantee, and the preview records that.
   - **Exports** stay in the source space and copy the source ICC segments verbatim.
     That is today's behaviour, and it needs no conversion at all.
   - **Adobe-RGB-hint sources** (no ICC, InteropIndex "R03"): exports keep the pixels
     unconverted and write no profile, exactly as the ImageIO export does today.
     Accepted limitation; only previews act on the hint.
   - Also needed: a policy for EXIF `ColorSpace = Uncalibrated` / Adobe RGB interop
     without an embedded ICC (some Fuji/Nikon settings). Proposal: treat it as Adobe RGB
     for previews. ImageIO's handling of this case must be checked once in slice (b).
6. Encode: TurboJPEG, baseline, `optimize = true`, fixed quality and subsampling per
   artefact kind. No timestamps or random fields are written, so the bytes are a pure
   function of the input.
7. CPU dispatch: the home server's AVX2 path matched (measured 2026-12-06). If a later
   CPU or crate update ever disagrees, the core pins `fast_image_resize` to SSE4.1/NEON
   (`set_cpu_extensions`). The golden check catches that.

**Verification (needs owner approval: the repo rule is "no new tests unless asked").**
Add a check binary like the existing `Tests/*` checks. It generates the same synthetic
images (as the harness already does), pushes them through `probe` / `preview` / `render`
(each EXIF orientation, ±tilt, a crop, quarter turns, a P3 source), and compares SHA-256
hashes against a committed `image-core/golden.txt`. Run it in `scripts/check-all.sh` on
the Mac and in the pinned `swift:6.2-noble` container. A hash change is then a deliberate
event: bump `PreviewStore.formatVersion` and the render version, then regenerate
golden. If the owner prefers, the alternative is a perceptual-diff check (e.g. SSIM ≥
0.995) against ImageIO output, which is weaker but tolerates library updates.

**The golden check (approved, owner decision 4).** `image-core/examples/golden.rs` builds
every input in code — JPEGs at a few sizes with each EXIF orientation and odd edges, the
sizes that take the ⅛ and ½ DCT-scaling branches, one Orientation stored as a LONG, one
EXIF that restates its own size, a Display P3 ICC source (its profile bytes are built
there too), an Adobe RGB (InteropIndex "R03") source, and RAF/DNG/RW2-shaped containers
whose embedded preview it must pick — then hashes the output of `probe`, `preview` (2048
and 256), `render` (each quarter turn, ±3.5°, ±45°, a crop, crop+tilt+turn, every EXIF
orientation through all three stages, and the P3, Adobe RGB and rewritten-EXIF exports),
`render_rgba`, `crop_rect` and `cover_scale` with SHA-256. The hashes are
committed in `image-core/golden.txt`, and the check reads and writes nothing else.

- `scripts/check-image-core.sh` checks it (needs cargo + cmake, nasm on x86_64) and runs
  as part of `scripts/test.sh`.
- `cargo run --release --locked --manifest-path image-core/Cargo.toml --example golden --
  --write image-core/golden.txt` regenerates it.
- **Any change to `golden.txt` requires a `RENDER_VERSION` bump**, in a commit that says
  why the bytes changed. The check also renders a few tilt cases through 1, 3 and 7 bands
  and fails if the bytes differ, so a thread count can never change an output.
- The file is byte-identical on arm64 macOS, arm64 Linux (the pinned Debian container)
  and x86_64 (Rosetta), which is what makes it an alarm rather than a formality.

**Existing artefacts:**

| Artefact | What happens |
|---|---|
| Previews (`.photocull-previews`, Mac and server) | Bump `PreviewStore.formatVersion` 1 → 2. The stamp prefix and ETag change, so every v1 preview, including Mac-uploaded ones on the server, misses and regenerates. The server can now generate them itself. A Mac-uploaded v2 preview and a server-generated one are the same bytes (the ETag still gains the upload's content tag once, a harmless refetch). An upload is stamped with the receiving host's version, so after a core bump an old app's upload counts as current until its source changes; acceptable while Mac and server are updated together. |
| `.photocull-immich-renders`, `.photocull-edits` (pending renders) | Add a `renderVersion` to the C2 fingerprint (`<date>.edits.json`) so pending renders are redone once with the new pipeline. Renders already in Immich stay as they are. |
| Archive, dump, trash | Untouched: originals are never re-encoded. Already exported cropped dump JPEGs stay as ImageIO made them. |
| Sidecar crop/tilt/rotation values | Unchanged meaning, so the contract holds. |

## 6. The "ditch Swift" alternative: a native Rust PhotoCull on Rune

### What Rune is (checked 2026-12-06)

- A GPU-rendered Rust UI framework by anomalyco (the OpenCode team), MIT. Repo created
  **2026-10-22**, ~9.7k stars, very active (thousands of commits; its CHANGELOG has ~8,000
  lines already). **Pre-release**: no tagged releases. Apps pin a git rev of `dev` and
  must copy its `[patch.crates-io]` list of **vendored forks** (winit, wgpu-hal, naga,
  accesskit…) into their own workspace at the same rev. Breaking changes are announced
  as "apps pinning dev must update their patch rev".
- Its own renderer, text stack (Parley), layout (Taffy) and springs, on a native Metal
  backend on macOS. "Unified look, native behaviour": it draws its own controls (the
  OpenCode look) rather than AppKit's. It does have native menus, a status-bar item
  (`NSStatusItem`, so the menu-bar extra is covered), global shortcuts, native file
  dialogs, `NSAlert`, file drag in/out, VoiceOver via AccessKit, login items, and
  `Live<T>` for zoom/pan.
- **Headless by design**: every app can render to PNG, dump its element tree and replay
  scripted input. That fits this repo's agent-driven, headless-check workflow very well.
- Images: `rune-image` decodes with `image` + `jpeg-decoder` + `moxcms`, builds
  linear-light mips and an atlas. `Pixels` streams dynamic RGBA buffers. A culling app
  would feed it pixels from our own core (faster than its decoder). A 24 MP texture is
  well within Metal limits.
- Not provided, so we would need extra crates: Keychain (`security-framework`), Trash
  (`trash`, which wraps `NSFileManager trashItem`), IOKit power assertions, QR
  (`qrcode`). Notarization is the same as for any Rust binary in a hand-made `.app`
  (codesign + notarytool). Today's DMG is ad-hoc signed, so nothing is lost there.

### What carries over and what is rewritten

| Piece | Keep Swift + Rust core | Full Rust on Rune |
|---|---|---|
| Image pipeline | **New Rust crate** (this doc). | The same crate, used natively. |
| `PhotoCullApp` (8.2k lines SwiftUI/AppKit) | Unchanged except the edit render call. | **Rewritten**: every view, keyboard map, crop overlay, live tilt, settings, remote-cull panel, toast, menu-bar extra. |
| `PhotoCullCore` (7.1k: Finalize safety, flock, pinned fds, recovery, sync store, preview store) | Unchanged except image calls. | **Ported.** It is the most safety-critical code in the repo, hardened over many review rounds. Rust's `rustix`/`nix` cover `openat`/`renameat`/`flock`, but every invariant must be re-earned. |
| Server/Host/Serve/Immich (3.9k, Hummingbird) | Unchanged. | Ported to axum/tokio (mature). |
| Headless checks (2.1k + 2.5k) | Unchanged. | Rewritten as cargo tests or check binaries. Rune's headless snapshots are a plus for UI checks. |
| PWA | Unchanged. | Unchanged. |
| Sidecar JSON, API v1, on-disk layout, ETags | Unchanged. | Unchanged. They are language-neutral, which gives a strong **oracle**: run the Swift and the Rust `photocull-serve` against the same DEV fixture library and diff API responses and disk state. |
| Docker build | +Rust stage. | Simpler: Rust only, no Swift toolchain image. |

### Effort and risk (rough, agent-driven with the current review loop)

| Path | Effort | Main risks |
|---|---|---|
| **A. Swift + Rust image core** (recommended) | Slices (a)–(c) ≈ 1–2 weeks; (d)–(e) ≈ 1–2 more. | Build plumbing (cargo inside SwiftPM/CI/Docker); the AVX2 identity check; JPEG quality calibration. |
| **B. Full Rust rewrite on Rune** | Core + server port ≈ 4–8 weeks; UI ≈ 4–8 weeks; parity and polish on top. **≈ 2–4 months**, during which the Swift app must be frozen or both maintained. | Re-introducing Finalize data-loss bugs the Swift code already fixed; Rune API churn on a pinned fork stack; a non-native look; a single-team framework only weeks old. |
| B′. Rust rewrite on a mature toolkit (egui, Slint, Tauri) | Similar to B. | Less native feel than SwiftUI. Tauri means a web UI, which could share code with the PWA, an interesting angle. |

### Honest verdict

A Rust PhotoCull would buy one language across app, server and core, possible Linux/
Windows desktops, and a nicer headless UI test story. It would **not** improve the image
problem beyond what path A already achieves, and it would cost months plus a real risk of
regressing the safety-hardened Finalize code. The deciding factor today is Rune's
maturity: six weeks old, untagged, built on forks. **Recommendation: path A now.**
Revisit B when Rune has semver releases and no fork pins, or when there is a concrete
need for a non-Mac desktop or a Swift-free server.

**Staged route that keeps B open:**

1. *(now)* `image-core` as a Rust crate with a pure Rust API and a thin C ABI. Swift
   calls it.
2. *(optional, later)* Port `photocull-serve` (Server/Host/Serve/Immich + the parts of
   Core the server uses) to Rust/axum, verified against the Swift server with the
   contract oracle. The Mac app keeps working against either.
3. *(optional)* Move shared Core logic (sidecar merge, Finalize planning) into Rust
   behind the C ABI, so the Swift app and a Rust server share one implementation.
4. *(only then)* A Rust UI (Rune or whatever is mature by then) over a core that already
   exists and is proven.

Each step stands alone. Rule for step 1, so it stays reusable: no Swift-shaped types in
the Rust API, bytes in and bytes out, and no file-system policy inside the core.

## 7. Migration slices

Each slice is mergeable on its own, uses fixtures, synthetic images and DEV libraries
only, and ends with `find ~/Pictures/PhotoCull ~/.config/photocull -newer <marker>`
printing nothing.

**(a) Core + Swift wrapper. Blocks everything else.**
Scope: the `image-core` crate (probe/preview/render/geometry, metadata copy), the cbindgen
header, the `CPhotoCullImage`/`PhotoCullImage` targets, `scripts/build-image-core.sh`, the
Dockerfile Rust stage, `release.yml` universal build, the linking spike (§4), JPEG quality
calibration against ImageIO on synthetic images, and the golden check if approved. **No
product call site changes.**
Risks: SwiftPM linking on macOS with CommandLineTools only; the universal `.a`; AVX2.
Validate: `scripts/test.sh`, `swift build --product PhotoCull`, the pinned
`swift:6.2-noble` `photocull-serve` build, golden hashes equal on Mac arm64, Mac x86_64
(Rosetta) and Linux, plus one owner-run command on the server (x86_64 AVX2).

**(b) Previews everywhere** (after a; parallel with c).
Scope: `PreviewStore.generate`/`canDecode` call the core on both platforms; drop the
`#if canImport(ImageIO)` gates in `PreviewStore`; `formatVersion = 2`; Linux generates
lazily on request (at most three renders at once on any host; the Mac also warms up);
`-pending` while the source is absent or has no renderable image (a `.jpg.none` marker
keyed on the source stamp stops re-reading it).
Mac preview upload stays (previews still travel before originals) and now produces the
same bytes. REMOTE-CULL §4/§7 wording updated.
Risks: server CPU contention with Immich (keep warm-up at low priority, bounded); the
Uncalibrated/Adobe RGB policy.
Validate: a DEV `photocull-serve` container on a seeded fixture library generates
previews; Mac-generated and server-generated bytes compare equal; ETag and 304 behaviour
unchanged.

**(c) Shared edit rendering** (after a; parallel with b).
Scope: `ImagePipeline.export` → `pc_render` (byte copy when there is no edit stays);
Finalize `.applyCrop` and `ImmichEdits.render` no longer need ImageIO, so their Linux
`unsupportedPlatform` paths disappear; `EditRenderer` uses `pc_render`; `coverScale` and
crop math come from the core; `renderVersion` goes into the C2 fingerprint; metadata
policy per Q2.
Risks: the Finalize export path (verify-visible and identity checks around the call must
stay exactly as they are); editor-overlay alignment.
Validate: render fixture edits (8 orientations × turns × ±tilt × crop) on the Mac and in
the container and compare hashes; DEV Finalize `.applyCrop` dump; `check-edit-rendering.sh`;
the C1/C2 /tmp harness flows from the TODO log.

**(d) API + sync for crop and tilt** (contract first; implementation after c).
**Status:** implemented — REMOTE-CULL §3 accepts
`crop`/`tilt` changes with per-field stamps, `GET` carries both with their stamps,
`DecisionSync` reconciles all four fields (pull, push, host-stamp adoption,
clock-skew rule), and a `photocull-serve` Finalize renders edited keepers itself
for the §9 hand-off into `.photocull-edits/` (ported image-core export) and
re-keys them to the archive names. The Mac renders and uploads no edits at all:
the server's own render is the only edited keeper (REMOTE-CULL §7/§8).
Scope: REMOTE-CULL §3 `POST …/changes` accepts `crop` (`{x,y,w,h}` or null) and `tilt`
(degrees, bounded like the Mac slider ±45, 0.25 steps), with stamps; `GET` already
carries `crop`, so add `tilt` and their stamps; `DecisionSync` reconciles all four fields;
server Finalize renders edited keepers itself for the §9 hand-off. The Mac's
`.photocull-edits` upload was retired with it: the server's render is the only
edited keeper.
Risks: merge semantics for rect values (one field, one stamp); the clock-skew clamp
already exists.
Validate: DEV e2e like the decision-sync harness (phone crop → Mac sees it → server
Finalize renders → fake loopback Immich receives the edit after the originals).

**(e) Phone crop/tilt UI** (after the d contract).
**Status:** implemented — the PWA has `crop.js` (the shared geometry: `coverScale`
matched to `ImageCore.cover_scale`, `normalizeCrop`/`normalizeTilt` matching
`CropRect.clamped(minSize: 0.02)`/`isFullFrame` and the Mac's 0.25° tilt grid,
`resizedCrop` matching `CropOverlay`, and the frame layout that both the editor and the
browsing view use), a crop editor with 8 handles, an aspect strip and a −45…+45 tilt
slider, and the cull view draws saved crops/tilts as the render would. Both fields are
committed through the existing outbox with independent stamps. A DEV-host run compared
its display transform against `ImageCore.render_rgba` samples (1800 interior points per
size across quarter turns 0–3, tilts ±3.5/±12.25/±45 and two asymmetric crops: agreement
within 0.71 px, the 8-bit pattern's own resolution; a deliberately flipped tilt sign
mismatches by up to 256 px). The server-rendered `GET …/preview?edit=1` was not added:
the CSS preview is a standalone approximation, and Finalize renders the exact bytes.
Scope: a PWA crop overlay and tilt slider on the 2048 preview using the same normalized
geometry (`coverScale` ported to JS, checked against the core's values), plus an optional
`GET …/preview?edit=1` for a server-rendered exact view.
Validate: browser run against a DEV server; renders compared with the Mac's for the same
sidecar.

**(f) Optional: portable EXIF.** `kamadak-exif` (or the core's probe) for the Linux
inspector fields. Keep ImageIO for Mac `captureDate` unless a parity run on the
synthetic and fixture files shows identical output.

Parallel plan: **a** → (**b** ∥ **c** ∥ the **d** contract draft) → **d** → **e**.
b and c touch different Swift files, and different core modules (preview vs render).

## 8. Benchmark notes

A throwaway Rust binary, kept outside the repo, built the synthetic 6000×4000 image
(gradients, hash noise, hard edges), encoded it at q92 4:2:0, and ran each pipeline as
the best of 3–5 runs.

| Pipeline | M1 Pro macOS native | arm64 Linux container (4 vCPU) | x86_64 (Rosetta, SSE4.1) |
|---|---|---|---|
| Preview: DCT ½ + Lanczos3 + q80 | 133 ms | 133 ms | 220 ms |
| Preview: full decode + Lanczos3 + q80 | 186 ms | 197 ms | 347 ms |
| Preview: zune + jpeg-encoder | 208 ms | 211 ms | 291 ms |
| Edit: decode + tilt 3.5° (4 threads) + crop 4800×3200 + q90 | 271 ms | 301 ms | 654 ms |
| Edit: decode + quarter turn + crop + q90 | 330 ms | 448 ms | 640 ms |
| ImageIO preview 2048 / decode+encode (reference) | 80 / 280 ms | — | — |
| Peak RSS (whole benchmark process) | 289 MB | 262 MB | 334 MB |
| Output SHA-256 (preview ½ / tilt edit) | `11e875ef…` / `06e46e60…` | identical | identical |

The Rosetta numbers are emulated, so they are an upper bound. **Server expectation**
(native x86_64, 8 cores): preview ≈ 120–200 ms, full-size edit ≈ 300–500 ms; a 300-photo
session's previews in ≈ 15–25 s with 3 workers; ~150 MB per concurrent render with the
fused pass. The benchmark's quarter-turn path was a naive unfused copy; the fused
sampler removes that extra pass. libvips reference (Debian 8.16 in the same container):
`vipsthumbnail` 0.28–0.34 s / 98 MB, arbitrary rotate + crop 1.3–1.7 s.

### JPEG quality calibration

We encoded two synthetic 2048×1366 scenes (sky/foliage texture, and smooth skin-like
tones with red chroma edges) with ImageIO, then with libjpeg-turbo at several settings,
and scored each against the lossless source.

| Setting | Photo scene: size / PSNR(Y) / SSIM | Portrait scene: size / PSNR / SSIM |
|---|---|---|
| ImageIO 0.8 (today's preview) | 627 KB / 44.0 / 0.994 | 436 KB / 44.1 / 0.970 |
| ImageIO 0.9 (today's export) | 763 KB / 46.6 / 0.996 | 617 KB / 45.0 / 0.976 |
| turbo q88 4:2:0 | 461 KB / 39.0 / 0.984 | 247 KB / 43.4 / 0.965 |
| turbo q92 4:2:0 | 571 KB / 41.9 / 0.991 | 340 KB / 44.0 / 0.969 |
| turbo q95 4:2:0 | 733 KB / 45.6 / 0.995 | 538 KB / 44.9 / 0.975 |
| turbo q95 4:4:4 | 885 KB / 45.6 / 0.995 | 620 KB / 44.9 / 0.975 |

ImageIO 0.8 sits near turbo q92–95, and ImageIO 0.9 near q95. Chroma 4:4:4 adds about
20% size with no luma gain. **Decision:**

- **Previews: q88, 4:2:0, optimized Huffman.** About 25–40% smaller than today. That
  helps phone loads over the tailnet, and the artefacts are invisible at phone scale.
- **Edited exports and Immich renders: q95, 4:2:0, optimized Huffman.** About today's
  quality and size. These are the keeper copies, so they are not shrunk.

The quality constants live in the core (`PreviewQuality`, `ExportQuality`), not in
Swift, so every host uses the same values.

### Accepted limitations

- **CMYK/YCCK JPEGs** are not decoded (`Unsupported`): they get no preview, and an
  edited CMYK keeper fails its export. ImageIO handled them; cameras never write them.
- **Adobe RGB by EXIF hint only** (no ICC): previews convert, exports keep the pixels
  unconverted with no profile (§5 rule 5), as the ImageIO export did.

### RAW-only previews

A RAW-only stem gets a preview from the RAW's **embedded JPEG**, through a small parser
of our own, with no RAW development. We don't use `rawler`: it is LGPL-2.1, its API is
not semver-stable, and its 0.7.2 preview extraction is implemented only for DNG.

- **RAF:** the embedded JPEG's offset and length sit at fixed big-endian header
  offsets 84 and 88.
- **TIFF-based RAWs** (RW2, CR2, NEF, ARW, DNG, ORF, PEF): walk IFD0, its chain, SubIFDs
  (0x014A) and the EXIF IFD, collecting `JPEGInterchangeFormat`/`Length`
  (0x0201/0x0202), RW2's `JpgFromRaw` (0x002E), and strips marked old-style JPEG
  compression (Compression 6/7, as in DNG preview IFDs). Take the largest candidate
  that decodes.
- **CR3** (ISO-BMFF) is out of scope for now. It gets no preview, as today.
- **Orientation** comes from the RAW's IFD0 when the embedded JPEG has none.
- **Hardening:** every offset is bounds-checked, and the parser caps IFD count and depth.
  It runs only on bytes Swift already read through its pinned descriptors.

## 9. Owner decisions (2026-12-06)

1. One-time visual change and preview regeneration: **accepted**.
2. EXIF in edited exports: **yes**. Carry EXIF with Orientation = 1 and the embedded
   thumbnail dropped; keep the ICC profile.
3. JPEG settings: the agent decides. Previews q88 4:2:0, exports q95 4:2:0 (see the
   calibration above).
4. Golden-hash check in `check-all.sh`: **yes**.
5. Rust toolchain (cargo, cmake, nasm) as a build dependency: **yes**.
6. Rune spike: **no**.
7. Server identity run: **done**. Byte-identical with AVX2.
8. RAW-only previews: **yes**, via the embedded-JPEG parser above (CR3 deferred).

The original questions follow, for the record.

### Original open questions

1. **Accept a one-time visual change** from ImageIO output to the portable output
   (different resampler and encoder), with all previews regenerated once?
2. **EXIF in edited exports**: keep today's behaviour (no EXIF, ICC kept), or carry
   EXIF with Orientation = 1 and the embedded thumbnail dropped (recommended: the dump
   copy and Immich then show the right date and camera)?
3. **JPEG settings**: proposal is previews at q82 4:2:0, exports at q92 4:4:4,
   calibrated in slice (a) so file size and quality are at least today's. Any
   preference?
4. **Golden-hash check**: may slice (a) add it to `check-all.sh` (it is a new test), or
   should a perceptual check against ImageIO be used instead?
5. **Rust toolchain as a build dependency** on the Mac, in Docker and in CI (cargo,
   cmake, nasm on x86_64): OK? If not, the pure-Rust zune stack needs cargo only.
6. **Rune**: agree with "path A now, revisit a Rust app later", or do you want a
   time-boxed Rune spike (a read-only culling view over the DEV library) to judge the
   feel first-hand?
7. **Server run**: slice (a) needs one command run on the home server (x86_64 AVX2) to
   confirm byte-identity there.
8. **RAW-only stems**: is a preview from the RAW's embedded JPEG worth a later slice?

## Sources

- [libjpeg-turbo releases](https://github.com/libjpeg-turbo/libjpeg-turbo/releases), [SIMD coverage](https://libjpeg-turbo.org/About/SIMDCoverage)
- [turbojpeg crate](https://lib.rs/crates/turbojpeg) (1.5.1, 2026-07)
- [fast_image_resize releases](https://github.com/Cykooz/fast_image_resize/releases) (6.2.0, 2026-11-20)
- [zune-jpeg](https://lib.rs/crates/zune-jpeg) (0.5.15; 0.5.16-rc3 2026-10)
- [jpeg-encoder](https://docs.rs/crate/jpeg-encoder/latest) (0.7.1)
- [image crate](https://docs.rs/crate/image/latest) (0.25.10)
- [kamadak-exif 0.6.2 security fix](https://github.com/mangoleaf/ferrofin/pull/741) (GHSA-53gf-vqf6-qvp8), [nom-exif](https://github.com/mindeng/nom-exif), [little_exif](https://lib.rs/crates/little_exif)
- [moxcms](https://github.com/awxkee/moxcms), [rust-lcms2](https://github.com/kornelski/rust-lcms2) (LCMS 2.19.1)
- [libvips releases](https://github.com/libvips/libvips/releases) (8.19.0, 2026-11-30), [libvips developer checklist (thumbnail, shrink-on-load)](https://www.libvips.org/API/8.17/developer-checklist.html)
- [LibRaw downloads](https://www.libraw.org/download) (0.22.3), [rawler](https://crates.io/crates/rawler), [dnglab](https://github.com/dnglab/dnglab)
- [jpegli moved out of libjxl](https://github.com/oximg/oximg/issues/211)
- [SE-0482: static library binary targets on non-Apple platforms](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0482-swiftpm-static-library-binary-target-non-apple-platforms.md) (implemented in Swift 6.2)
- [Rune](https://github.com/anomalyco/rune): [README](https://github.com/anomalyco/rune/blob/dev/README.md), [crate README](https://github.com/anomalyco/rune/blob/dev/crates/rune/README.md), [ARCHITECTURE](https://github.com/anomalyco/rune/blob/dev/ARCHITECTURE.md), [PLAN](https://github.com/anomalyco/rune/blob/dev/PLAN.md), [rune-image Cargo.toml](https://github.com/anomalyco/rune/blob/dev/crates/rune-image/Cargo.toml)
