# PhotoCull Swift — Core Spec (port of the Go app)

Reference implementation: the Go `photocull` app (sibling repository).
The Swift core must be **behaviourally identical** and **data-compatible**.

Build/test loop (no Xcode, CommandLineTools only — XCTest is NOT available):

    swift build
    swift run PhotoCullTests      # exit 0 = pass

## 1. Config (`Config.swift`)

Path: `~/.config/photocull/config.toml`. Created with defaults on first run.

    [paths]
      inbox = "~/Pictures/PhotoCull/inbox"
      archive = "~/Pictures/PhotoCull/archive"
      dump = "~/Downloads"

    [files]
      raw_extensions = ["RAF", "RW2"]
      jpg_extensions = ["JPG", "JPEG"]

- Missing file → write defaults, then continue with defaults. Never fatal.
- Parse failure → also fall back to defaults (do not crash).
- `~/` expanded for all three paths.
- `toTOML()` must produce the same key names/shape Go writes (2-space indent under
  each section header, `key = "value"`, `key = ["A", "B"]`).
- `TOMLParser.parse` handles: `#` comments, `[section]` headers, `key = "str"`,
  `key = ["a", "b"]`, blank lines, optional trailing comments, whitespace.
  Keys outside any section go under `""`.

## 2. Session (`Session.swift`)

File: `<inbox>/{date}/.photocull.json`.

    {"version":1,"decisions":{"DSCF1234":"keep","P1000567":"reject"},"last_index":12}

- Decision values: `keep` | `reject` | `undecided`. Absence == undecided.
- Stem keys are **UPPERCASED**.
- `save` writes sorted keys, 2-space indent, and includes `crops`, `tilts`,
  `rotations` and `stamps` only when non-empty. A sidecar with no stamps still
  encodes byte-identically to the Go shape.
- `load` on a missing file → `Session.fresh()` (no throw). Corrupt JSON → fresh session
  is acceptable, but prefer throwing only on I/O errors; a corrupt file must not crash.
- `folderStatus`: no stems → `.empty`; no stem present in `decisions` → `.unstarted`;
  every stem present → `.complete`; else `.inProgress`.
- `CropRect.isFullFrame` tolerance 0.005 per edge. `clamped(minSize:)` clamps to 0...1
  and ensures `w >= minSize`, `h >= minSize` while keeping the rect inside the frame.

### Sync stamps and merge (`SessionStore.swift`)

`stamps[STEM][field]` is the Unix-ms time of the last change to that field
(`decision`, `crop`, `tilt`, `rotation`); a missing stamp reads as 0. Every
setter records "now" and accepts an explicit stamp for replaying a change.
Clearing a value (undecided, no crop, zero tilt, zero rotation) removes it from
its map but **keeps its stamp**, so a clear can win over an older set.

Merge is per (stem, field): the larger stamp wins, an equal stamp keeps the
value already on disk, and `last_index` is not merged (the writer's own cursor
is written). `Session.merged(with:)` applies that rule, `Session.apply(_:)`
applies one `SessionChange` with it (replays are idempotent), and
`SessionStore.merge`/`SessionStore.apply` do read → merge → atomic write under
the session folder's `flock` — the same lock Finalize holds for its whole run.
A lock held elsewhere throws the distinct `SessionLockedError` immediately
(HTTP 409) instead of blocking; a strictly unreadable sidecar throws instead of
being replaced. The Mac app writes only through the store, adopts the merged
result in place, and polls the sidecar (~1 s) to fold other writers' changes
into the open session without ever writing on its own.

## 3. File pairs (`FilePair.swift`)

- Scan directory entries (skip subdirectories and dotfiles).
- Key = uppercased filename stem. Extension matched case-insensitively against the
  uppercased `jpgExts` / `rawExts` sets.
- JPG+RAW → pair; JPG only → pair with `raw == nil`; RAW only → `orphanRAWs`.
- Pairs sorted ascending by stem (plain lexicographic, same as Go's byte compare).
- Multiple JPGs sharing a stem: last one wins (Go behaviour).

## 4. Library (`Library.swift`)

- `loadSessions`: list immediate subdirectories of `cfg.paths.inbox`; skip unreadable
  ones; sort **newest date first** (descending string compare). Missing inbox → `[]`.
- `SessionRow.cropped` = number of stems with a crop in that folder's session.
- `Library.pairs(cfg:date:)` = `FilePairs.pairs` on the inbox folder.

## 5. EXIF (`Exif.swift`) — use ImageIO, not third-party code

Use `CGImageSourceCreateWithURL` + `CGImageSourceCopyPropertiesAtIndex`.
- `camera` = `"{Make} {Model}"` (single space; if only one is present, use it alone).
- `lens` = `kCGImagePropertyExifAuxDictionary` → LensModel, else EXIF LensModel.
- `iso` = EXIF ISOSpeedRatings first element, as decimal string.
- `shutter` = ExposureTime: `1/250s` when numerator is 1, else `n/ds`.
- `aperture` = FNumber formatted `f/%.1f`.
- `size` = `"{PixelWidth}×{PixelHeight}"` using the **U+00D7 multiplication sign**.
  When unavailable, `String(format: "%.1f MB", bytes/1e6)`.
- `dateTimeOriginal` = EXIF DateTimeOriginal, formatted `yyyy-MM-dd HH:mm:ss`.
- `orientation` = `kCGImagePropertyOrientation`, default 1.
- RAW files: ImageIO often can't read RAF/RW2 metadata; return an info struct with
  only `fileSizeBytes` set, and do not throw.
- `captureDate` returns `yyyy-MM-dd` from DateTimeOriginal, else the file's
  modification date, else `"undated"`.

## 6. Ingest (`Ingest.swift`)

- `detectSDCards`: directories under `/Volumes/` that contain a `DCIM` subdirectory,
  returned as the `DCIM` URL, sorted by path. Sorted case-insensitively.
- `run`: `source == nil` → auto-detect; none found → throw `.noSourceFound`.
- Recursively collect files whose uppercase extension is in jpg ∪ raw, sorted by path.
- For each: date folder = `captureDate`; `mkdir -p inbox/{date}`; collision-safe name
  (below); skip when destination exists with the same byte size; else copy the bytes.
- `safeDestName`: `seen[UPPER_STEM] += 1`; count 1 → original basename;
  else `"{stem}_{count}{ext}"` preserving the original case of stem and ext.
- `folders` in the result = sorted unique date folders written to.
- `onProgress` reports `total` once, then `current`/`copied` per file, then
  `running=false, done=true`. Errors go into `progress.error` **and** are thrown.
- Copying must preserve file modification dates (`FileManager.copyItem` does).

## 7. Finalize (`Finalize.swift`)

`summary(cfg:date:)`: counts by decision over the folder's pairs.

`run(cfg:date:dump:cropMode:dumpOverride:)`:
1. Resolve dump folder: `dumpOverride` if given, else `cfg.paths.dump/{date}`.
   Only created when `dump == true`. `FinalizeHooks.prepare` runs after the
   session lock is taken and before any destination exists; throwing there
   aborts with nothing moved.
2. For each pair, decision `reject` → trash `jpg` and `raw` (RAW first is fine).
3. Otherwise (keep **or** undecided) → archive `jpg` and `raw` into
   `cfg.paths.archive/{date}/`, and when `dump == true` write the JPG into the dump
   folder. With `.original` copy bytes; with `.applyCrop` and a non-full-frame crop,
   write a re-encoded cropped JPEG via `ImagePipeline.export` (image-core, so a Linux
   host renders the same bytes) and count it in `cropped`.
   **Except an edited keeper that has a RAW** — a sidecar crop that is not
   full-frame, a non-zero tilt, or a non-zero rotation. This is the archive rule,
   independent of `dump`/`cropMode` (those decide the dump copy only). The archive
   then gets the *edited* JPEG under the original JPG's name, and the **uncropped
   original JPG goes to the trash**: the RAW keeps those pixels, so the owner asked for one
   keeper, not the original twice. The edit is the same `ImagePipeline.export`
   render (image-core q95, byte-identical on macOS and Linux), written into Finalize's own
   staging folder inside the claims directory and then exclusive-renamed into the archive
   (never replacing a destination; its JPG and RAW share the existing `_2` suffix
   on a collision). It carries the original's EXIF (Orientation reset to 1,
   ImageWidth/ImageLength/PixelXDimension/PixelYDimension set to the render's, thumbnail
   dropped), its source ICC profile, and its file modification time, while the access time
   is left alone. It counts in `archived` and `archivedEdits`; its original counts in `trashed`.
   A render that cannot be produced, cannot preserve EXIF (`requireMetadata: true`:
   if the source carried EXIF that image-core had to drop whole, fail rather than
   replacing the original with a metadata-less re-encode), or has no usable stored
   render when `FinalizeHooks.archiveEdit` is supplied keeps the original JPG, counts
   in `editFallbacks`, and never fails the run — including the jobs after it: only a
   failed **dump** export stops admitting new exports, an edit failure is one photo's fallback.
   **A JPG-only edited keeper is archived unchanged**: nothing would back up a
   replacement.
   The recovery record's per-source plan says `plannedEditedJPEG` /
   `plannedOriginalAfterArchive: "Trash"` when this run means to archive the
   render; it is a plan, so a fallback shows up in the journal (a plain `archive`
   action) rather than in the record.
4. Orphan RAWs → archive, whatever their decision. (A host may opt in to sending a
   RAW-only stem decided `reject` to its trash seam instead; the Mac never does.)
5. `FinalizeHooks.allMoved` runs once every move succeeded, before the cleanup below;
   a host writes its finalized marker there.
6. After successful processing and recovery/claims cleanup, enumerate the inbox date
   folder through the directory descriptor pinned with `O_NOFOLLOW`. Remove an empty
   folder, or unlink `.photocull.json` first if it is the sole entry, matches the sidecar
   Finalize read, and is a regular file with `nlink == 1`. Remove the directory with
   `unlinkat(AT_REMOVEDIR)` through its verified parent. Any other content or cleanup
   failure leaves the folder in `retainedFolders` without failing Finalize. A late arrival
   can prevent directory removal even after the sidecar has been unlinked. Cleanup uses
   the cooperative session lock, not exclusion of external writers.
7. Name collisions in archive/dump get a `_2`, `_3`… suffix.

`trash`: use `FileManager.trashItem(at:resultingItemURL:)`; fall back to moving into
`~/.Trash` with a `_<timestamp>` suffix on collision.

`FinalizeHooks` are the only per-invocation seams, and `photocull-serve` uses them to
run a **different policy** on the same machinery (undecided and still-arriving photos
refused under the lock, destination collisions refused instead of `_2` in the trash as
well as in the archive, rejected orphan RAWs trashed, a durable finalized marker
written between the last move and the cleanup, and `archiveEdit` supplying a stored
render instead of rendering one; `ServerFinalize.swift`, `docs/REMOTE-CULL.md` §8).
Do not "simplify" that wrapper back to the Mac's behaviour: the defaults above are
what the Mac needs and the hook-free path must keep them exactly.

`runMulti`: single dump folder named by `dumpFolderName(dates:)` =
sorted first date for one date, else `"<first> to <last>"`.

## 8. Image pipeline (`ImagePipeline.swift`)

The file has two halves. The portable half (`export`, `coverScale`) compiles and runs
on every host and calls image-core (`PhotoCullImage`, docs/IMAGE-PIPELINE.md §4); the
rest is ImageIO/CoreGraphics display machinery, behind `#if canImport(ImageIO)` and
macOS-only.

- `export(src:crop:to:tilt:quarterTurns:requireMetadata:)`: nil or full-frame crop and a
  zero tilt and rotation → byte copy (`FileManager.copyItem`). Otherwise read the source
  bytes, hand them with the edit to `ImageCore.render`, and write the returned JPEG to `dst`.
  Order: quarter turns → tilt → crop. Quality and the metadata policy are the core's,
  not Swift's: exports are q95 4:2:0, EXIF is carried with Orientation reset to 1 and
  ImageWidth/ImageLength/PixelXDimension/PixelYDimension rewritten to the output size
  (a thumbnail is dropped, and an EXIF that cannot be made truthful is dropped whole),
  and the source ICC profile is copied verbatim. With `requireMetadata: true` — Finalize's
  archive copy, §7 — a source JPEG that carried EXIF whose EXIF was dropped whole fails
  instead of replacing the original with a metadata-less re-encode; dump and Immich
  exports leave it off. Byte-identical on macOS and Linux, and shared by Finalize's
  archive edits, `.applyCrop` dumps and `ImmichEdits.render`.
- `coverScale(width:height:degrees:)`: the core's `ImageCore.coverScale`. The GPU live
  tilt (`ImagePane.liveTiltImage`), the crop overlay and the exporter share it.
- `load(url:maxPixel:)`: `CGImageSourceCreateThumbnailAtIndex` with
  `kCGImageSourceCreateThumbnailFromImageAlways: true`,
  `kCGImageSourceThumbnailMaxPixelSize: maxPixel`,
  `kCGImageSourceCreateThumbnailWithTransform: true` (this applies EXIF orientation),
  `kCGImageSourceShouldCacheImmediately: true`.
- `thumbnail`: same but allow `kCGImageSourceCreateThumbnailFromImageIfAbsent`.
- `embeddedThumbnail`: only the embedded EXIF thumbnail, never a synthesized one.
- `orientedPixelSize`: EXIF PixelWidth/PixelHeight swapped when orientation is 5...8.
- `crop`: rect is normalized in oriented space with **origin top-left**; convert to
  CGImage pixel space (which is top-left origin for CGImage cropping with
  `cropping(to:)`) and guard against zero/out-of-range sizes. Full-frame → return input.
  The display-resolution crop; the export uses the core's identical integer math.
- `applyOrientation`: the 8 EXIF cases (1 none, 2 flip H, 3 rotate 180, 4 flip V,
  5 transpose, 6 rotate 90 CW, 7 transverse, 8 rotate 90 CCW).
- `rotateQuarter`, `rotateToFill`: the CPU display helpers over those primitives
  (`EditRenderer` renders through the core instead).
- `writeJPEG`: `CGImageDestination`; used by the synthetic checks (`PreviewStore`
  and `ImagePipeline.export` both encode through `image-core`).
- `ImageCache`: LRU, capacity-bounded, `NSLock`-protected.

## Test expectations

Every suite must assert real behaviour against temp directories, and must exercise the
bundled fixture JPEGs when present via `fixtureURL("20240503-DSCF2771.jpeg")` (skip
gracefully when nil). No network, no writes outside temp dirs.
