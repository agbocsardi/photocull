# Remote culling — architecture and contracts

Goal: cull from a phone (PWA) while the Mac app keeps working as a fast,
single-machine app. One HTTP API, two possible hosts:

```
PWA ──HTTPS (tailscale serve)──▶ photocull API (binds 127.0.0.1 only)
                                   ├─ embedded in the Mac app   (single-machine mode)
                                   └─ photocull-serve on a home server (later)
```

Single-machine mode needs no server: everything below is opt-in.

## 1. Truth

- **Photo bytes** are immutable after ingest. The Mac is their source until a
  server holds a hash-verified copy (later phase).
- **Decisions and edits** live in the session sidecar `.photocull.json`. Every
  writer (Mac UI, embedded API, future server) does read → merge → write under
  the session-folder lock, so concurrent writers never clobber each other. Two
  writers that collide for the few milliseconds a merge takes are absorbed by a
  short retry (~250 ms) inside the sidecar store, so a 409 from the API means a
  long owner such as Finalize, not a lost race with the Mac's own save.
- Session folders must keep containing **only photos and the sidecar**.
  Finalize's cleanup refuses folders with anything else. Previews and other
  derived data live outside the inbox.

## 2. Sidecar sync stamps (additive key, Go app ignores it)

```json
{
  "version": 1,
  "decisions": {"DSCF0001": "keep"},
  "last_index": 3,
  "stamps": {"DSCF0001": {"decision": 1763650000000, "rotation": 1763650001234}}
}
```

- `stamps[STEM][field]` = Unix milliseconds of the last change to that field.
  Fields: `decision`, `crop`, `tilt`, `rotation`. Missing stamp = 0.
- Merge, per (stem, field): the larger stamp wins. An equal stamp keeps the
  value already on disk. Clearing a value **keeps its stamp**, so a clear can
  win over an older set. A cleared crop, tilt or rotation removes its entry
  from the map; a cleared *decision* is written back as `undecided` on purpose
  — the Mac's toggle-to-clear stores the value, and a session must not count as
  complete just because its decisions were cleared.
- `last_index` is a per-device cursor: it is not merged; the writer's own
  value is written.
- `stamps` is written only when non-empty, sorted keys, same formatting as the
  other maps. Old sidecars without `stamps` load fine.

## 3. HTTP API v1

Base path `/api`. JSON, UTF-8. Every `/api` route requires
`Authorization: Bearer <token>`; static PWA files under `/` do not.
The token is a random 32-byte base64url string the host generates. Pairing
hands it to the phone in the URL fragment: `https://<host>:8443/#token=<token>`.
The PWA stores it and removes the fragment from the address bar.

The server binds `127.0.0.1` only. Remote access goes through
`tailscale serve`, which adds HTTPS on tailnet port 8443 (never 443: this Mac
may already serve another app there).

Errors: `{"error": "<message>"}` with 400 (bad input), 401 (bad or missing
token), 404 (unknown session or stem), 409 (session locked, e.g. Finalize is
running: retry later; or the request conflicts with the session's state, §8),
500. One 409 — §7's "this date was finalized on the server" — adds
`"finalized": true` to that body. The field is optional and absent everywhere
else, so a client that does not know it keeps seeing an ordinary 409.

`date` must exactly equal a session folder name returned by `GET /api/sessions`.
`stem` must exactly equal a stem in that session (uppercased). Anything else
is a 404; never build file paths from unvalidated input.

### GET /api/health
`{"ok": true, "api": 1, "name": "<host display name>", "mode": "dev", "upload": false}`. Used to check a token. `mode` is `dev`, `real` or `fixture`; `upload` advertises §7.

A host with the Immich hand-off configured (§9) adds
`"immich": {"pending": N, "failed": M}` — dates still queued and dates dropped
for good. The field is absent everywhere else, so a client that ignores it sees
the same body as before.

A host that registers §8's `POST /api/sessions/{date}/finalize`
(`photocull-serve`) adds `"finalize": true`. The Mac's embedded API omits the
field, so a client shows a Finalize action only where the field is `true`.

### GET /api/sessions
```json
{"sessions": [{"date": "2026-11-20", "total": 120, "keep": 30, "reject": 12,
               "undecided": 78, "status": "in progress"}]}
```
Newest first. `status` is one of `empty`, `unstarted`, `in progress`, `complete`.

### GET /api/sessions/{date}
```json
{"date": "2026-11-20", "rev": "<opaque>", "last_index": 3,
 "photos": [{"stem": "DSCF0001", "hasRaw": true, "decision": "keep",
             "rotation": 1, "tilt": 0, "crop": null,
             "preview": "/api/sessions/2026-11-20/photos/DSCF0001/preview?v=<etag>"}]}
```
Photos in the same order the Mac app shows them (ascending stem).
`rev` changes whenever the sidecar, sync manifest, or preview availability
changes, so clients can poll cheaply and pick up previews that arrive later.
When a host cannot serve a preview yet (e.g. a Linux server before the source
has arrived, or a RAW with no embedded JPEG), `preview` carries a `-pending`
suffix on `?v=`; once the preview arrives it switches to `?v=<etag>`, matching
the preview's `ETag`.
`decision` is always present (`undecided` when unset). `rotation` is quarter
turns 0–3, `tilt` degrees (−45…45, 0 when none) and `crop` is
`{"x","y","w","h"}` in the turned-and-tilted frame or null. `stamps` is
additive: `{"decision": <unix ms>, "rotation": <unix ms>, "crop": <unix ms>,
"tilt": <unix ms>}` carries the sidecar's own per-field stamps (§2), so another
writer can tell which side last changed a field of the shared session (§7). A
field without a stamp is omitted, and the key is absent when none of them has
one; a client that does not use it ignores it.

### GET /api/sessions/{date}/photos/{stem}/preview
`image/jpeg`, long edge ≤ 2048 px, EXIF orientation already applied, no crop,
tilt or rotation applied (the client applies `rotation`). Sends `ETag`;
honours `If-None-Match` with 304. `Cache-Control: private, max-age=31536000,
immutable` (the URL carries `?v=<etag>`).

### POST /api/sessions/{date}/changes
```json
{"changes": [{"stem": "DSCF0001", "field": "decision", "value": "keep",
              "at": 1763650000000}]}
```
- `field`: one of the four shared fields (§2).
  - `decision`: value `keep` | `reject` | `undecided`.
  - `rotation`: value integer quarter turns 0–3 (0 clears).
  - `crop`: value `{"x","y","w","h"}` of four **finite** numbers, each in
    0…1 with `w` and `h` above 0, or `null` to clear. The server applies the
    Mac's own rule to it (`AppState.commitCrop`): clamp with
    `CropRect.clamped(minSize: 0.02)`, and a rect that is full-frame within
    the sidecar's 0.005 tolerance clears the crop instead of storing it.
  - `tilt`: value degrees as a number, finite and |tilt| ≤ 45. It is rounded
    to the Mac's 0.25° grid, and |tilt| < 0.05 clears the tilt, exactly as the
    Mac's slider and `AppState.commitCrop` do — the sidecar stores what the Mac
    would store.
  Anything else — a missing field, another field name, a non-finite or
  out-of-range number, a rect with a non-positive side, a string where a number
  belongs — is a 400 with a message naming the field.
- `at`: client Unix ms. The server clamps `at` to at most its own now + 60 s.
- One stamp per field, as §2: a batch may carry `decision`, `rotation`, `crop`
  and `tilt` changes for the same stem in any order; they merge independently.
- Applied with the merge rule above, so replaying a queue is idempotent —
  approximately: when a client's `at` is ahead of the server clock, the clamp
  stores `now + 60 s`, so a later replay of the same request can stamp the
  field again, a little further on. The value is the same either way; only the
  stamp moves.
- Response: the full session body, as `GET /api/sessions/{date}`.

## 4. Previews

Generated with the portable image core (`image-core` via `ImageCore.preview`)
from the JPG, or — for a RAW-only stem — from the JPEG the RAW embeds, and
cached at `<parent of inbox>/.photocull-previews/<date>/<STEM>.jpg`. Every host
renders the same bytes for the same source: the Mac app and the Linux server
share one pipeline, so where a preview came from stops mattering. Cached:
long edge ≤ 2048 px, EXIF orientation applied, sRGB. Regenerated when the
source's size or modification time changes (recorded beside it); the stamp and
ETag also spell the core's render version, so a rebuilt core regenerates them.
Lazily on request, plus a background warm-up after ingest (the Mac app only).
A date's cache is dropped when that session is finalized (the photos are gone).
Previews are disposable.

A RAW that embeds no usable JPEG (CR3, ORF) has no preview: its listing carries
`-pending` and the preview route answers 404, with no error logged. That is a
property of the source, not of the host. The Mac still uploads previews ahead of
originals as described in §7; that is an optimisation for the first minutes of a
sync, not the only way a server-side preview can exist.

## 5. Mac "Cull from phone"

Off by default. When on, the app:
- starts the embedded API on `127.0.0.1:<port>` (default 8723) for the current
  library (LibraryMode applies unchanged: dev builds serve the dev library);
- serves the PWA from the app bundle's `Contents/Resources/pwa`. Development
  runs (any non-REAL mode) fall back to the repository's `pwa/` folder, so a
  checkout can be served without rebuilding the app; an installed build with no
  bundled PWA serves the API only;
- shows the pairing URL as a QR code;
- detects Tailscale and shows or runs `tailscale serve --bg --https=8443 http://127.0.0.1:<port>`,
  using the Mac's MagicDNS name for the URL (`https://<magicdns>:8443/`). HTTPS
  uses the dedicated tailnet port 8443, never 443 (other apps may already serve
  there). It refuses to run when 8443 already carries something else, and
  reports "HTTPS ready" when the handler already points at this port;
- holds a "prevent idle sleep" power assertion while serving, and says so only
  when the assertion was actually taken.

## 6. Home server (`photocull-serve`)

Deployment (Docker + `tailscale serve`): [HOME-SERVER.md](HOME-SERVER.md).

A headless host for a library on a Linux home server (it builds on macOS too).
It runs the same `CullServer` + `CoreCullBackend` as the app's embedded API and
the same PWA — there is no second HTTP implementation — but it owns its data
root instead of reading the app's config.

```
photocull-serve [--real --data-root PATH] [--port N] --token-file PATH [--pwa DIR]
                [--trash-retention-days N]
                [--immich-url URL --immich-key-file PATH]
```

- **DEV is the default.** Without `--real` the host serves the throwaway dev
  library under `~/Library/Caches/PhotoCull-Dev/`, exactly like a dev build of
  the app. DEV never takes an arbitrary folder: `--data-root` without `--real`
  is a usage error.
- **REAL needs both `--real` and `--data-root PATH`.** PATH must be absolute,
  an existing real directory (not a symlink), and hold a regular file named
  `.photocull-serve-root` that the owner creates once; the server never creates
  it. The canonical PATH is refused if it equals, contains, or sits inside the
  dev root, `~/Pictures/PhotoCull/` or `~/.config/photocull/`. REAL uses
  `PATH/inbox`, `PATH/archive` and `PATH/dump` with the default file extensions
  and finalize settings, and never reads `~/.config/photocull`. The folders are
  not created: a missing inbox is logged and serves an empty session list.
  Any of them that exists must be a real directory, not a symlink. The checks
  run once at startup, so keep PATH and its parent writable only by the
  service user.
- `--port` defaults to 8723. The host always binds the API's loopback address
  `127.0.0.1`; remote access stays `tailscale serve`'s job. There is no host flag.
- `--token-file` is required: a regular file (not a symlink), not readable or
  writable by group or others (`chmod 600`), holding the bearer token
  (whitespace-trimmed, at least 32 characters). The token is never logged.
- `--pwa DIR` serves that folder; otherwise `PWAStaticRoot.resolve(mode:)`, the
  same resolution the app uses — a REAL host with no bundled PWA serves the API
  only.
- `--trash-retention-days N` (default 30, `0` = keep forever) is how long
  `trash/<date>/` folders from §8 Finalize survive. Checked once at startup,
  never by a timer.
- `--immich-url URL` and `--immich-key-file PATH` are the opt-in §9 Immich
  hand-off, and must be given together or not at all. URL is an http(s) origin
  without credentials, query, fragment or path (a trailing `/api` is accepted,
  as in §9). The key file is validated exactly like `--token-file`: a regular
  file (not a symlink), not accessible by group or others (`chmod 600`), at
  least 32 characters after trimming. Neither the key nor the key file's
  contents are ever logged; startup prints only the Immich origin. DEV may only
  reach a loopback Immich (`127.0.0.1`, `::1`, `localhost`), so a development
  run cannot push the owner's test photos into a real Immich; REAL has no host
  restriction. Without the two flags nothing changes — no queue, no health
  field, no upload.
- Startup prints the mode, data root, `127.0.0.1:<port>` and the PWA folder (or
  "API only") to stderr, plus the Immich origin and queue depth when §9 is
  configured. SIGINT/SIGTERM stop the listener cleanly.
- Exit codes: 2 for a usage error (unknown flag, missing value, bad `--port`,
  `--pwa` not a directory, `--data-root` without `--real`, only one of the
  Immich flags), 1 for a refused data root, a refused Immich queue folder (a
  symlinked `.photocull-immich/`, `pending/`, `failed/` or `tmp/`), an
  unacceptable token or key file, an invalid `--immich-url`, or a non-loopback
  Immich in DEV.

## 7. Mac → server upload

Opt in under Settings → Server sync with the HTTPS origin (no path) and the
server token. The token is stored in the Mac Keychain separately for DEV and
REAL; DEV also permits HTTP on loopback. The app checks `/api/health` before
sending library data: `upload` must be `true` and `mode` must match (`dev` or
`real`). Fixtures never upload. Automatic sync runs after ingest and retries
while the app is open; “Sync now” requests an immediate pass.

Only `photocull-serve` registers these routes. They use the same bearer token
as the culling API. Below, `S` is `/api/sync/sessions/{date}`. A date is
`YYYY-MM-DD` (folder-name shape) or `undated`. Stems and filenames are validated
on UTF-8 bytes as plain single path components (no `/`, `\`, NUL, ASCII control
bytes, or leading `.`), and file extensions must match the host's JPG/RAW
settings. The server is designed for one source library per data root.

- **PUT S/manifest** — `application/json`, at most 8 MiB / 20,000 photos:
  ```json
  {"photos":[{"stem":"IMG1","jpg":{"name":"IMG1.JPG","size":4200,
    "sha256":"<64 lowercase hex digits>","mtime_ns":1763650000000000000}}]}
  ```
  Each photo declares `jpg`, `raw`, or both (`raw` has the same fields as
  `jpg`; RAW-only photos omit `jpg`). Files are immutable: resubmitting a
  manifest is safe, and additional stems or a previously undeclared `jpg`/`raw`
  may be added. Changing a declared file is a 409. Omitting a previously
  declared photo never deletes anything on the server. If a server-side
  Finalize (§8) already moved this date, the manifest, preview and file PUTs are
  all a 409 with `"finalized": true`: the session is gone on purpose and must
  not be recreated. A manifest PUT is written under the session-folder lock as
  well, so a stem cannot be added between a server-side Finalize's in-lock check
  and its first move (§8).
- **GET S** — status of the stored manifest. Both routes return 200 with
  `{"date":"…","previews":["IMG1"],"edits":["IMG2"],"files":[{"name":"IMG1.JPG","state":"partial","received":42}]}`.
  File states: `missing` (offset 0), `partial` (resume at `received`),
  `complete` (the declared SHA-256 was verified and no colliding same-stem file
  exists), and `present` (a same-name file exists, but has not been verified
  against this manifest or is shadowed by a same-stem collision; offset 0).
  `edits` is additive (§7 "Edited keepers travel through the server"): a host
  with no renders sends an empty list, and a client that ignores the key sees
  the old body.
- **PUT S/previews/{stem}** — a Mac-rendered `image/jpeg` (at most 16 MiB),
  structurally checked for SOI, EOI, a SOF marker with width and height in
  1…2048 px, and a framed SOS segment with scan data before EOI, as in §4.
  Returns 204. A declared stem is listed before its originals exist. Once its
  preview arrives it is served with a content-hashed ETag bound to the declared
  preview source's stamp (`jpg`, or `raw` for RAW-only stems) until the original
  arrives (and re-uploading new preview bytes changes the ETag and `rev`), and
  `GET /api/sessions/{date}` updates `rev` and drops `-pending` from the
  preview URL so open phone sessions pick it up automatically.
  Decisions already work via the usual sidecar API. Listing and detail show the
  union of the manifest and the files on disk (including RAW-only stems);
  `hasRaw` also reflects a declared but unreceived RAW.
- **PUT S/edits/{stem}** — a Mac-rendered edited keeper of a manifest photo,
  `image/jpeg`, at most 64 MiB and structurally checked like a preview but with
  dimensions up to 65535 px (it is the full-resolution export, not a preview).
  The stem must be a photo the manifest declares a `jpg` for; anything else is a
  404. A stem longer than 245 UTF-8 bytes is a 400: `<STEM>-edit.json` (the
  render's fingerprint, stored beside `<STEM>-edit.jpg`) would not fit a
  255-byte file-name component, so that photo can store only originals (the Mac
  skips its edit; §7). Returns 204, is refused with 409
  `"finalized": true` once the date was finalized, and replaces this stem's
  previous render atomically. Stored at
  `<data root>/.photocull-edits/<date>/<STEM>-edit.jpg`, outside the inbox. The
  write takes the session-folder lock like a manifest PUT (§7), so a render
  cannot land after a server-side Finalize's in-lock check; another writer
  holding that lock is the existing 409 `locked`.
  This upload is compatibility-only: a server that renders its own edits at
  Finalize (§8) renders from its authoritative sidecar and drops renders it does
  not reproduce, so a Mac-uploaded render never overrides a newer edit or clear.
  Keep sending it — an older server that does not render still needs it.
  **Render fingerprint.** `X-Photocull-Edit-Rotation: 0…3` is the quarter-turn
  count the Mac rendered the photo with; anything else is a 400. It is stored
  beside the JPEG, after it, as `<STEM>-edit.json` (`{"rotation":n}`), and
  replaces an older fingerprint atomically; a PUT without the header drops any
  existing fingerprint rather than let it describe a newer render. Older servers
  that cannot render themselves check it against the session rotation before
  archiving a stored render.
- **DELETE S/edits/{stem}** — withdraws that render: the photo's edit returned
  to the identity, or it was decided `reject`. Returns 204, also when nothing
  was stored — including a stem longer than 245 bytes, whose render name could
  never exist; 409 `"finalized": true` once the date was finalized like every
  other write here, and 409 `locked` while another writer holds the session
  folder lock, which it takes like the PUT.
- **PUT S/files/{name}?offset=N** — raw `application/octet-stream` bytes from
  byte offset `N` (default 0); a request may send just a prefix of the remaining
  bytes. A file is limited to 1 GiB and cannot exceed its declared size. The
  response is one file status (200). When all bytes are staged, the server
  verifies SHA-256, applies the original mtime and atomically moves the file
  into the inbox without replacing another file. For `present`, send an empty
  body to verify the existing file; matching content is already done.
  **Same-stem collision policy:** within a session, at most one JPG and at most
  one RAW may share a stem (case-insensitive). Uploading or committing a file
  when a different file with the same stem and kind (JPG or RAW) already exists
  in the session fails with 409, and status never reports a file `complete`
  while another same-stem file of the same kind is present.

Errors use the §3 JSON format: 400 invalid input, 401 bad token, 404 unknown
session/photo/file (or unsupported route), 409 stale offset, concurrent upload,
or same-stem/same-name collision (re-read status before retrying), 413 size
limit, 422 SHA-256 mismatch (partial is discarded; retry from zero), and 500
storage or symlink-safety failure. After interruption, GET status (or repeat
the manifest PUT) and continue from the reported offset.

A date the server answers with `"finalized": true` is skipped for the rest of
that pass and is not a sync error: every other date still syncs and the pass
still succeeds. §8 already moved the photos it knew about, and the skip also
covers photos ingested into that date on the Mac afterwards — they are not
uploaded either, so re-import them under a new date.

`GET /api/sessions/{date}` for a finalized date is a plain 404 (§8), not one of
these 409s, so a Finalize that lands in the middle of a pass can fail that one
pass; the next pass skips the date.

For each date the Mac sends all previews, then all JPGs, then RAWs (including
unpaired RAW-only stems). For RAW-only photos, the Mac renders and uploads a
preview from the RAW's embedded JPEG (via the same image core the server uses);
if that RAW has no usable embedded JPEG, no preview is uploaded and the RAW
original is still synced (its preview route answers 404). Sending them first
means a phone can cull the date while the originals are still uploading; the
server can also render a preview itself once a source file has arrived, from
the same core, byte for byte the same. Before RAWs it re-reads the reject set
and skips RAWs rejected on either device (including rejected RAW-only stems),
and checks again on subsequent passes. It also reconciles decisions and
rotations with the server on every pass (next subsection). Unrejecting a photo
makes its RAW eligible again; rejecting one never deletes an already-uploaded
RAW. A RAW skipped this
way stays declared and never arrives, so the server's Finalize does not wait for
the RAW of a photo its own sidecar has decided `reject` (§8). Sessions with
same-stem same-kind duplicates fail the pass rather than reporting "Up to
date"; entries that are not syncable photos never fail it, they block that
session's wipe claim (below) and are counted in the status line.

### Decisions travel both ways

`decision`, `rotation`, `crop` and `tilt` are shared state, not upload
bookkeeping: the phone culls and edits against the server's sidecar, the Mac
against its own, and each pass reconciles the two. There is no queue on either
side. Per date, after the manifest `PUT` (so the server session exists) and
**before** any RAW is sent:

1. **Pull** — `GET /api/sessions/{date}` names a stamp for every field (§3).
   Every field whose server stamp is newer than the Mac's is written into the
   Mac sidecar through the same locked read→merge→write the embedded API uses
   (the `SessionStore` merge), so an open session reloads through its sidecar
   watch and a closed one through the sidebar. A crop arrives as the rect the
   phone stored (already clamped by the server, §3) and a tilt as the stored
   degrees, so both sides hold byte-identical values.
2. **Push** — every field whose Mac stamp is newer goes out as
   `POST /api/sessions/{date}/changes` with `at` set to that stamp, at most
   1,000 changes per request (fields and stems counted together).

Because the whole state is compared every pass and both stores merge by stamp,
the "offline queue" needs nothing special: edits made while the server was
unreachable are simply newer local stamps, and the first reachable pass pushes
them. Repeating a pass is free — nothing is written on either side when the two
agree, so no Mac sidecar rewrite and no server `rev` change.

The host clamps `at` to its own now + 60 s (§3), so a Mac clock running ahead
would otherwise keep a higher stamp than the server and re-send the same field
forever — and every replay re-stamps it near a minute into the future, where a
phone's own writes cannot win until real time catches up. After a push the Mac
therefore adopts the host's stamp for each field the host reports back with the
value it sent (the `stamps` in the response body). The adoption applies to the
sidecar **and** to the session the app has open: if only the file were lowered,
the open session's next save would write its pre-clamp stamp back and the field
would be pushed again. A field the owner edited between the push and the
adoption keeps its newer local stamp — adoption only replaces the stamp that
was actually pushed, never a later one — and the next pass sends it. A field
that comes back with a *different* value was overruled by a newer write on the
other side; that stamp wins and is pulled like any other. Interleaved edits
therefore converge on both hosts by the §2 rule alone.

This assumes the two clocks agree within that 60 s window, in the direction the
clamp covers: a Mac up to a minute ahead of the host still gets its stamps to
stick. If the Mac's clock is **behind** by more than the window, a host stamp
can sit further in the future than any later local edit can reach, so that edit
would lose the next merge and look undone. A host stamp more than 65 s ahead of
the Mac's clock is therefore never pulled: the date fails that pass with a
clock-skew message naming it, nothing is written, and fixing the clock and
syncing again applies the same pull.

The pull happens before the RAW pass and before the wipe claim is computed, so
a reject made on the phone is already in the Mac sidecar when this same pass
decides which RAWs it still has to upload and whether the session is safe to
wipe. It also means a phone-side crop or tilt is in the Mac sidecar before the
server's Finalize can render it (§8). Stems the Mac does not have locally are
ignored, never created, and `last_index` is never sent or applied in this
direction. Fields stamped 0 on both sides — values written before this contract had stamps, for example by the
Go app — are never "newer", so they do not converge on their own; decide the
photo once on either side to stamp it. The same holds for an identical stamp
carrying different values: the §2 merge keeps the value already on disk and
neither side is newer, so that field does not converge either — re-decide the
photo on either side to stamp it again. A date the host refuses (a server-side
Finalize moved it, §8, for example) is skipped for that pass and is not a sync
error: every other date still syncs and the pass still succeeds, and every
later pass skips it the same way until the Mac's own copy of the date is
finalized or removed. Whichever write reaches the refusal first — the manifest
`PUT` before this reconcile or the `POST …/changes` inside it — ends that
date's pass the same way. Against an older server that accepts only `decision`
and `rotation` (400 on `crop`/`tilt`), the Mac falls back for that pass to
pushing `decision` and `rotation` alone so those fields still converge until
the server is upgraded.

### Per-file state and “safe to wipe”

A pass is the only source of truth about the server, and only for the moment
the server answered. For each date the Mac uses a fresh server answer from that
same pass: the manifest `PUT` response, or — when anything was uploaded — a
`GET S` after the uploads, since the Mac's own bookkeeping proves nothing about
the server's disk. Nothing about that answer is persisted; the neighbouring
`<date>.json` holds only the source stamps and SHA-256 values used to resume
uploads and to skip re-hashing.

A session is **safe to wipe** — the card may be reused — when every file the
sync would upload for it is server-verified, i.e. two copies exist: the Mac
original (immutable after ingest) and the server's verified copy, **and** the
session folder holds nothing the sync cannot upload. In detail:

- Required: every JPG, plus every RAW except the RAW of a photo decided reject.
  The reject set is read fresh in the same pass from both sides — the Mac
  sidecar and `GET /api/sessions/{date}` — so un-rejecting on either device
  makes the RAW required again immediately, even if this pass already decided
  to skip it. Undecided photos count in full; a file the Mac has not declared
  yet is unverified; a session with nothing to upload never claims it.
- Blocking: anything `missing`, `partial`, `present` or absent from the
  server's answer, and any entry the uploader would not send at all — a
  non-dot file that is not one of the session's JPG/RAW photos (e.g. a copied-in
  `CLIP.MOV` or `.XMP`), or a non-dot subfolder. Dot-prefixed entries (the
  sidecar, `.DS_Store`) never count. The Settings list names the reason
  (“1 file sync can’t upload”). The uploader's own scope is unchanged: it still
  sends only the configured JPG/RAW extensions.

The badge is shown only while that answer is **fresh** (2 minutes): a pass
older than that is treated as unknown, never as safe. The uploader passes
every 30 s, so a running uploader is always well inside the bound; the bound is
the backstop for a pass that stalled, a machine that slept, or a change nobody
could observe yet. Statuses are withheld — the shield disappears — whenever the
premise of the last pass changes:

- any decision or edit write in the Mac app (mark, clear, crop, tilt, rotation,
  undo, redo);
- a phone-side write the app merges into the open session;
- ingest, RAW pair repair, Finalize and empty-session cleanup (they change what
  the session folders hold);
- a failed or cancelled pass, a new or removed connection, and Disconnect.

A file copied into a session folder outside Ingest is not seen until a pass
runs — and a pass reads the folder again as it finishes, so a copy that lands
while it runs is counted and blocks instead of being invisible to the claim.
A decision changed on the server (a phone talking to a home-server host) is
pulled into the Mac sidecar at the start of the pass (see above), and the pass
re-reads the reject set on both sides at its end even when no RAW is pending.
What lands after the badge is shown waits for the next pass,
and the freshness bound limits how long that answer can stand.

The session list marks safe-to-wipe sessions with a shield, and Settings →
Server sync lists each session's verified / required file count plus when it
was checked (“checked 12 s ago”). Both come from the most recent successful
pass and clear when a pass fails, because the server's state is then unknown.

**No eviction.** Nothing on the Mac deletes or moves an original. Freeing space
by removing server-verified originals is deferred to server-side Finalize
(Wave 4), which will move them to the macOS Trash once the server holds its own
verified copy.

### Edited keepers travel through the server

A home-server owner finalizes on the server, which renders edited keepers
itself from its own sidecar at Finalize time (§8) using the portable image core
(`image-core`). Crop, tilt and rotation reach it through the same
`POST …/changes` reconcile above (§3), so the sidecar the server finalizes is
the authoritative edit set — a phone edit made after the last Mac pass is
rendered too. In the archive, a RAW-backed edited keeper's JPG is replaced by
that render and its uncropped original goes to `trash/<date>/` (§8), while a
JPG-only keeper keeps its original in the archive because nothing backs up a
replacement. In Immich (§9), the edited JPEG goes up in place of that photo's
JPG under the original JPG's name, so the photo is exactly two assets (edited
JPG + RAW) and never a second JPG.

The Mac's own render pass is **compatibility only** now: an older server that
does not render stores the Mac's upload and uses it, so the pass keeps working
for one release. A server that renders its own edits renders from its
authoritative sidecar at Finalize (§8) and supersedes whatever the Mac uploaded;
the Mac does not have to stop sending them. The pass also does not need the
server to hold the same crop: when the two agree on stamps the server already
has it, and when the phone edited a keeper the Mac pulled that edit before this
pass (§7 "Decisions travel both ways").

So a cropped, tilted or rotated keeper is still rendered on the Mac during the
same sync pass and uploaded to the server for compatibility with older servers:

- **What the Mac renders.** For every photo the manifest declares with a JPG,
  whose local sidecar decision is not `reject` and whose edit is not the
  identity (non-full-frame crop, non-zero tilt, non-zero rotation), the pass
  renders `<parent of inbox>/.photocull-immich-renders/<date>/<STEM>-edit.jpg`
  through `ImmichEdits`/`ImagePipeline.export` — image-core's q95 export, the
  same bytes the server would write and the same render §10 uploads directly. A
  RAW-only stem has no decodable source and is skipped, a render for a photo
  that is not a keeper is never made, and a stem longer than 245 UTF-8 bytes is
  skipped because `<STEM>-edit.json` would exceed the host's 255-byte file-name
  limit (§3) — that photo syncs only its originals.
- **Re-render only on a change.** The pass keeps a cheap fingerprint per date in
  `<parent of inbox>/.photocull-sync/<digest>/<date>.edits.json`: the crop
  values, tilt and quarter turns plus the source JPG's size and modification
  time and image-core's `renderVersion` (a version bump re-renders every pending
  edit once, so a stored render never survives a pipeline change). A stem whose
  fingerprint is unchanged and that the host's `edits` list
  still names is neither re-rendered nor re-sent, so a pass with nothing new
  only scans the folder and sidecar (`ImmichEdits.plan`), stats the planned
  sources and sweeps leftover temporary files (`ImmichEdits.prepare`) — no
  render and no upload. Any other change (an edit, or a source file that changed) makes a
  new render, which replaces the stored one atomically. A render whose stem is
  no longer wanted is never uploaded; the date's render folder goes once it has
  no edits left, and the next pass that needs one renders it again.
- **Withdrawal.** A stem the host holds an edit for that the Mac no longer wants
  — the edit returned to the identity, the photo was decided `reject` on either
  device, or the photo left the manifest — is `DELETE`d. Rejecting after an
  upload therefore always removes the render before the next Finalize, and a
  `reject` can never reach Immich as an edited keeper. A source JPG the Mac
  cannot stat this pass is “cannot tell”, not “no longer an edit”: its stem is
  neither uploaded nor withdrawn, so a transiently unreadable original cannot
  delete a good render.
- **Derived data.** Edits are a render of the originals, exactly like previews:
  a failed render or upload is reported in the pass's progress text, retried by
  the next pass, and never fails the pass or withholds the safe-to-wipe badge.
  The badge's required files are still the session's JPGs and RAWs only. The
  server's Finalize archives a RAW-backed edited keeper's render under the
  original JPG's name (§8); the fingerprint stored with it is what lets that
  Finalize tell a current render from a stale one.

The server stores manifests, per-file lock files, partials and verification
records under `<parent of inbox>/.photocull-incoming/<date>/` on the same
filesystem as the inbox. Only verified originals reach `inbox/<date>/`,
alongside the regular sidecar. Previews use `.photocull-previews/` as before,
and rendered edits use `.photocull-edits/<date>/<STEM>-edit.jpg` (§7 above).
Both reads and writes refuse symlinked `.photocull-incoming/`,
`.photocull-previews/` or `.photocull-edits/` directories (and their date
subfolders or files).
Interrupted or abandoned partials (`.part`) under `.photocull-incoming/` persist
until a server-side Finalize (§8) empties that date's staging folder; they are
safe to delete manually when no upload is running. Per-file `.lock` files are
never unlinked (a retry must contend on the same inode), so a synced date keeps
an otherwise empty staging folder holding only those locks — inert, because the
date's finalized marker outlives it.
Mac checksum bookkeeping lives in `<parent of inbox>/.photocull-sync/`, outside
all session folders, and is not a substitute for checking the server's status.

`<parent of inbox>/.photocull-finalized/<date>` is the durable record that a
server-side Finalize moved that date (§8). It is one small JSON file, written as
soon as the last photo has moved — before the session folder, its sidecar and
the staging folder go — and it is what makes the 409 above outlive both the
session folder and a restart. Its folder is flushed after the write, so the
record survives a power cut with the move. Deleting it puts the date back on the
uploader's list; recreate it only if you know the archived copy can take another
pass. If `archive/<date>/` exists but `.photocull-finalized/<date>` does not (a
crash between the last move and the marker), recreate the marker by hand before
the Mac syncs again.

## 8. Server-side Finalize

Mac Finalize (`Finalize.swift`) uses the macOS Trash and Apple's image library.
A `photocull-serve` host runs the plain-file part itself, so a session can be
finalized next to the photos and their decisions: keepers into the archive,
rejects into a trash folder of its own.

### POST /api/sessions/{date}/finalize
Only hosts that register it have it — `photocull-serve`, like §7 — so on the
Mac's embedded API the path is an ordinary 404. Those hosts say so in
`GET /api/health` with `"finalize": true` (§3).

The PWA offers it as **Finalize…** in a session's culling view, only when health
says `finalize: true`. Before it sends `{"confirm": true}` it flushes its offline
change queue for that date and refuses, client-side, while any change is still
pending; its confirm sheet shows the keep / reject / undecided counts and what
moves where, and a refusal shows the body's `error` text. This is the PWA's only
destructive request; it never finalizes on the Mac.

Body optional: `{"confirm": true}`, or no body at all; anything else – any other
field, any other value, invalid JSON – is a 400. The field records the client's
confirmation, it carries no data.

Every refusal is checked under the session lock and before a destination exists
— in the archive *and* in the host's trash — so a refused finalize moves
nothing:

- 404: not a session folder of this host (including one that vanished while the
  request was in flight).
- 409 `still arriving`: the date has a §7 manifest and at least one declared
  file is not `complete` yet (still missing, partial, or unverified). The body
  names the count. Finalizing now would move a subset and delete the sidecar's
  decisions for the rest, so finish the upload pass first. One declaration is
  exempt: the RAW of a photo the session's own sidecar has decided `reject` at
  finalize time, read from the same in-lock snapshot the moves are planned
  from. §7 never uploads that RAW — the Mac keeps the original — so waiting for
  it would refuse the date forever. The exemption covers the RAW only: a
  declared JPG of a rejected photo must still be `complete` (it goes to
  `trash/<date>/`), as must the RAW of a keep or undecided photo. A partially
  staged RAW of a rejected photo is not required either; the leftover partial
  leaves with the rest of that date's staging folder after the move.
- 409 `undecided`: at least one photo in the session is still **undecided**; the
  body names the count. The photo set is the one every other route serves: the
  files on disk (orphan RAWs included) unioned with the manifest's declarations,
  so a RAW-only stem counts like any other. This is stricter than the Mac, which
  treats undecided as keep: a phone-driven Finalize must not archive photos the
  owner never looked at.
- 409 `collision`: a destination name is already taken in `archive/<date>/`, or
  a name this run would put in `trash/<date>/` is already there — rejects, and
  the original JPG of a keeper whose stored render this run verified. The Mac
  suffixes `_2` while the owner watches; a host has nobody to ask, so it refuses
  — silently renaming an archived photo would be worse.
- 409 `locked`: another Finalize owns the session lock. Retry later.
- 500: the move failed, or `trash/` or `trash/<date>/` is not a real directory
  (a symlink is never followed). The §3 error body carries the safety message; a
  failed run leaves the recovery record and claims folder Finalize documents, and
  is never retried automatically.

The checks run under the lock, so the plan cannot change between them and the
first move. A name that appears in a destination *after* that point (another
process writing into `archive/<date>/`, or into `trash/<date>/`) makes the move
fail safely with a 500 and its recovery record: the exclusive rename never
replaces a file, and nothing is ever renamed around it.

The response is the summary (`GET /api/sessions` shape) of what Finalize moved —
the whole session, because a date with a manifest only finalizes once every
declared file it still requires has arrived: `keep` + `reject` = `total`,
`undecided` 0, `status` `complete`.
The counts come from the photo set the other routes serve, so a rejected photo
counts once even when nothing but its declaration is left — a rejected RAW-only
stem whose RAW never arrived has no file to move and is still a `reject`, exactly
as `GET /api/sessions` lists it.
Then the date is recorded as finalized (§7's
`.photocull-finalized/<date>` marker, written as soon as the last photo has moved
and before the session folder, its sidecar and the staging folder go; a crash in
that window leaves `archive/<date>/` without a marker, and §7 says how to
recreate it), so later uploads for it are a 409 with `"finalized": true` instead
of recreating the session. The session folder is normally gone afterwards, so the
date no longer appears in `GET /api/sessions`.

A session folder kept for foreign files (step below) is the exception: it still
exists, holds none of the finalized photos, and is therefore listed again — as
`empty` with `total` 0 when nothing else is in it, or with a higher `total` when
a foreign file or a same-stem duplicate photo stayed behind. That row is not a
resumable session; the date stays finalized for uploads either way.

What moves, where, and with what guarantees:

- Keepers — whole JPG+RAW pairs, and kept orphan RAWs — →
  `<data root>/archive/<date>/`, byte for byte, except the JPG of an edited
  keeper with a RAW (next bullet). Rejects, their RAWs and rejected
  orphan RAWs → `<data root>/trash/<date>/`; Linux has no Trash, so the server
  owns one, and `--trash-retention-days` (§6) decides how long it lives. The two
  policies differ on RAW-only stems: the Mac archives an orphan RAW whatever its
  decision (`CORE-SPEC.md` §7), while the server sends a RAW-only stem decided
  `reject` to its trash like any other reject. A rejects-only date therefore
  leaves an empty `archive/<date>/` behind. `<data root>` is the inbox's parent,
  exactly like `.photocull-incoming/` and `.photocull-previews/`, so DEV writes
  under the dev root.
- **An edited keeper's JPG (with a RAW)** is rendered by the server's Finalize
  itself from the authoritative sidecar (crop, tilt and rotation shared through
  §3/§7) using the portable image core (`ImagePipeline.export`, `requireMetadata:
  true`, byte-identical to the Mac — `CORE-SPEC.md` §7/§8). The render is staged
  inside Finalize's claims folder, exclusive-renamed into `archive/<date>/`
  under the original JPG's name with the original's EXIF (Orientation 1, updated
  dimensions) and file modification time, and the uncropped original JPG joins
  this run's trash moves (`trash/<date>/`, pre-checked for collisions before
  anything moves). A render that fails or cannot preserve EXIF leaves the
  original JPG in the archive, logs the reason and fallback count, and never
  fails the Finalize — a hosted archive always has a JPG. JPG-only edited
  keepers keep their original JPG in `archive/<date>/` exactly as they do on the
  Mac, because no RAW backs up those pixels.
- The moves are the Mac's: the same session lock (`flock`), claims directory,
  per-file identity checks, exclusive renames that never replace a destination,
  recovery record and progress journal, plus one destination inventory per run.
  A session left with anything besides its sidecar is retained, not deleted.
- The emptied session folder and its sidecar are removed the way the Mac does
  it, so nothing but the photos is archived.
- `<parent of inbox>/.photocull-incoming/<date>/` — manifest, partials,
  receipts — is emptied once the move succeeded, which is where §7's leftover
  partials go; its per-file `.lock` files stay, as §7 explains.
  `.photocull-previews/<date>/` is dropped too: previews are disposable. Both
  cleanups are best effort; a leftover folder is inert and safe to delete
  manually. `.photocull-edits/<date>/` is kept only while the §9 hand-off still
  has to upload it: the hand-off removes it after every asset of the date was
  confirmed or the date was dropped, and a host with no hand-off deletes it here.
  It is derived data either way — losing it costs the edited copy, never a photo.
- **Edited keepers for Immich.** A host with the §9 hand-off configured renders
  edited keepers into `<data root>/.photocull-edits/<date>/<STEM>-edit.jpg`
  under the session lock, after every refusal check has passed and before any
  photo moves — from the exact locked sidecar and inbox JPG — through
  `ImagePipeline.export` (image-core's q95 export, byte-identical on every host,
  §8 of `CORE-SPEC.md`). After the moves it prunes renders (and any Mac
  fingerprints) for stems that no longer carry an edit and re-keys the surviving
  ones to the archive names Finalize reported (`ImmichEdits.rekey`), so a `_2`
  collision suffix cannot attach an edit to another photo: the server's own
  render supersedes whatever the Mac uploaded for the same stem, and a keeper
  that no longer has an edit leaves none behind. A render that fails — an
  unreadable JPG keeper, a stem longer than 246 UTF-8 bytes, a folder it cannot
  write — is logged and skipped as derived data: if a Mac-uploaded render for
  that stem is already there it is kept; otherwise the archived JPG uploads
  without an edit, and the finalize always goes on. A date whose finalize is
  refused never renders and never touches `.photocull-edits/<date>/`. Without a
  hand-off nothing is rendered into `.photocull-edits/`.
- No `dump`/exports are written. Nothing deletes or evicts Mac files here, and
  nothing deletes `archive/<date>/` either: those keepers are the durable second
  copy, and §9 only reads them.

## 9. Immich upload (library and server hand-off)

The server's Finalize hands a finalized date's keepers to the owner's own
Immich instance. `PhotoCullImmich` is the piece both hosts share: a library that
talks to Immich's upload API and nothing else. It targets Immich v3's OpenAPI
spec (`open-api/immich-openapi-specs.json`, v3.4.2):

- `ImmichClient(baseURL:apiKey:)` takes the server origin (`http://<host>:2283`;
a trailing `/api` is accepted). The key is always a parameter — never read from
a file, an environment variable or a config — and travels in `x-api-key`.
- `ping()` is `GET /api/server/ping`: `true` when Immich answers `pong`. Ping
needs no credentials in Immich, so it proves reachability, not the key; a wrong
key surfaces as a 401 from an upload.
- `upload(fileAt:deviceAssetId:fileCreatedAt:fileModifiedAt:)` is one
`POST /api/assets` multipart upload with `assetData`, `filename`,
`fileCreatedAt` and `fileModifiedAt`. The body is written to a private
folder (1 MiB reads) and streamed from disk by `URLSession`, so the client
never holds a RAW in memory; at most two uploads run at once **per client** (a
second client has its own two). The folder is created in the client's spool
directory — the system temp directory unless the caller passes one, which the
server hand-off does (§9 "Server hand-off") — so a host whose `TMPDIR` is
RAM-backed never spools a RAW into RAM.

Dedupe is Immich's, not a second index of our own: the client sends
`x-immich-checksum`, the base64 SHA-1 of the file (streamed while the body is
spooled), and Immich answers `duplicate` (HTTP 200) without storing anything
when the user already has those bytes. `created` (201) and `duplicate` are both
success, so repeating an upload is safe. The client does no decoding and no
metadata edits.

Uploads arrive as **separate assets**: a capture's JPG and RAW go up with the
same capture timestamps, but Immich v3 has no automatic RAW+JPG stacking — only
the manual `/api/stacks` CRUD. An edited keeper's JPG asset is its render, not
the archived original (§9, §10). Grouping a capture is a documented follow-up,
deliberately not in the client (and not in the server hand-off below, which has
no asset ids to group by).

An upload follows its caller's task. Cancelling it aborts the HTTP transfer,
deletes the spool file and frees its slot at once, and throws
`CancellationError`; a queued upload leaves the queue the same way instead of
waiting for a slot. Nothing keeps uploading after the caller is gone, and no
cancelled upload reports success.

`deviceAssetId` is PhotoCull's stable id for the photo (the session stem). It is
accepted for the agreed signature and not sent — Immich v3 has no such field
(v3.0 removed `deviceId`/`deviceAssetId`; dedupe is by checksum) — so the
parameter stays for the Finalize pass's retry bookkeeping.

### Server hand-off (`photocull-serve`)

Opt in with `--immich-url` and `--immich-key-file` (§6). After a successful
`POST /api/sessions/{date}/finalize` the date is queued and a single background
worker uploads that date's archived originals through one shared client. The
finalize response does not wait: it returns as soon as the queue record is
written (one small file under the data root). Rejects in `trash/` are never
read, and nothing is deleted — the archive copy stays as the second copy.

**What is sent.** Top-level JPGs and RAWs in `<data root>/archive/<date>/`, each
as a separate asset, sorted by stem with a capture's JPG before its RAW, then by
name; dotfiles, subfolders and symlinks are skipped, and every entry is
`lstat`ed through the pinned archive folder, so a symlink planted there is never
followed or uploaded. `fileCreatedAt` and
`fileModifiedAt` are both the file's modification time: this host has no EXIF
reader on Linux, and Immich re-reads the original's metadata anyway.
`deviceAssetId` is the uppercased stem.

A keeper the owner cropped, tilted or rotated (on the Mac or on the phone)
carries a rendered edit, and that render is uploaded **in the place of the
keeper's JPG** (§7/§8):
`<data root>/.photocull-edits/<date>/<STEM>-edit.jpg` — rendered and named by
the server's Finalize from its authoritative sidecar, superseding any Mac upload
— goes up under the archived JPG's own name (`IMG_0001.JPG`), with the photo's
stem as `deviceAssetId`, its `fileCreatedAt` from the archived JPG's
modification time and its `fileModifiedAt` from the render's. This host has no
EXIF reader, so the JPG's own time is the photo's date — the edited frame sorts
with its RAW instead of to the day it was rendered — and the render's time says
when PhotoCull made it, where §10 has the capture date. The RAW follows as
today, so an edited keeper is exactly two assets — the edited JPG and the RAW —
and never a second JPG beside its own. What the archive keeps under that name
differs: a keeper with a RAW is already archived as the render (§8 above), so
the archived JPG and the render are the same bytes; a JPG-only edited keeper's
archive keeps its original, PhotoCull's only full copy, and Immich takes the
render from the edits folder instead. A render is used
only when `<archive>/<date>/` holds exactly one JPG with its stem — the keeper
it was made for. A stem with no archived JPG (rejected),
or with more than one, is skipped and logged instead of being attached to
another photo: a server Finalize refuses a taken destination rather than
renaming, so a name match is the same photo. A render that can never be read
(gone, a symlink loop, not a regular file), or that Immich refuses for good, is
replaced by that archived JPG instead — one line per substituted photo — so the
photo never reaches Immich without a JPG. A render that merely cannot be opened
*now* (`EMFILE`, `EIO`, `EACCES`…) keeps the date pending instead: derived data,
expected to be readable on the next pass, never a reason to substitute a frame
the owner edited away. The edit folder is never read for rejects, and `trash/` is
never read at all. An empty archive folder (a rejects-only date) has nothing to
send, completes at once and drops that date's edits.

**Rendered-edit cleanup.** Edits are derived data (§7): a date's
`.photocull-edits/<date>/` is removed once every asset of the session was
confirmed (`created` or `duplicate`), and when a date is dropped as terminal —
nothing will retry it. A photo whose render was replaced by its archived JPG has
that render deleted as soon as the JPG is confirmed `created` or `duplicate`,
not only at the end of the date: the JPG slot is filled, and a later pass (the
date can still be pending on another file) would otherwise upload the edited
frame as a second JPG asset for the same photo, because Immich dedupes by
checksum, not by name. The rest of the date's renders stay while it is pending,
because the retry still has to upload them. The archive copy is never touched.

**Durable queue.** Pending dates are records under
`<data root>/.photocull-immich/pending/<date>` (a tiny JSON with the queue
time), written atomically and refusing a symlinked folder, like
`.photocull-finalized/`. A record is removed when every file of that date was
confirmed `created` or `duplicate`. Pending dates are resumed once at startup,
so a restart or a container stop never loses a date.

The queue's own folders are opened at startup through the same real-directory
check as the data root, so a symlinked `.photocull-immich/`, `pending/`,
`failed/` or `tmp/` is a startup refusal (exit 1) — never a host that runs and
silently does nothing.

The one gap is a hard kill in the milliseconds between a successful Finalize
and the queue write: the date is finalized on disk but has no record, so it is
never uploaded. Re-queue it by hand — create an empty regular
`<data root>/.photocull-immich/pending/<date>` (`touch` is enough; the record's
contents are not read) and restart the host, or finalize another date to wake
the worker. Only dates that are already finalized belong there.

**Failure classification**, the same rule as the Mac hand-off (§10): a source
that can never be read (gone, a symlink loop, not under a directory, not a
regular file), a missing archive folder, and a permanent rejection — any 4xx
except 401, 403, 408 and 429 — can never succeed by retrying. The date's record
moves to `<data root>/.photocull-immich/failed/<date>` with the reason, that
outcome is logged, and the pass continues with the next date. Transport errors,
5xx, 401, 403, 408, 429 and a source that merely cannot be opened now (`EMFILE`,
`EIO`, `EACCES`) keep the date pending: the pass stops at that date — a server
that is down or a key that was rejected is not worth hammering — and retries
after a backoff that starts at 1 minute and doubles to 30 minutes. There is no
per-file ledger and no byte-offset resume: Immich's checksum dedupe makes
re-sending a finished file a cheap `duplicate`, so a date is retried whole. The
backoff is an in-process timer and lives only while the server runs; a restart
retries at once.

A render never makes a date terminal: an unreadable `.photocull-edits/<date>/`
is logged and the date uploads its archive originals without edits; a render
that can never be read, or that fails in a way that can never succeed (a
permanent rejection), is logged and replaced by that photo's archived JPG, while
the rest of the date continues. A transient render failure (transport, 5xx, 401,
403, 408, 429, or a spool that cannot be written) keeps the date pending like an
original's, so the render gets another pass; only a terminal *original* moves
the date to `failed/`. Every log line and failed reason names its folder —
`archive/<date>/…` for an original, `.photocull-edits/<date>/…` for a render —
so one is never mistaken for the other; a failed *substituted original* names
`archive/<date>/…`, the file actually sent.

The client reports both an archive copy it cannot read and a spool it cannot
write (a full disk, a missing `tmp/`) as one local-file failure, so the hand-off
tells them apart in two places. Before each upload it re-opens the source with
`O_NOFOLLOW`: a source that can never be read — `ENOENT`, `ELOOP`, `ENOTDIR`, or
an entry that is not a regular file — is terminal, and on a render it means the
archived JPG goes instead; a source that fails to open for any other reason
(`EMFILE`, `EIO`, `EACCES`…) keeps the date pending, because the next pass may
read it. After a failed upload it re-checks the source
again, so a local-file failure on a source that is still readable is a spool
problem and keeps the date pending, and only an archive original that can never
be read is terminal. A render's local-file failure is replaced by the archived
JPG only when the render itself can never be read; otherwise the date stays
pending — the render is derived data, the photo's JPG is not.

Every occurrence of the API key is scrubbed from what is logged and from a
record's reason (`••••`), so an Immich error body that echoes the rejected key
back never reaches stderr or `failed/<date>`.

**Retrying a failed date.** Put the record back: delete
`<data root>/.photocull-immich/failed/<date>` and create
`<data root>/.photocull-immich/pending/<date>` (empty is fine; keep the old
pending file if it is still there — a failed record wins over it). Then restart
the host, which resumes pending dates at startup, or finalize another date so
its enqueue wakes the worker. Nothing scans for a hand-made record on a timer,
so while the worker is idle a new `pending/<date>` alone is not noticed. Records
are `lstat`ed, so move a real file in rather than symlinking one.

**Spool.** The worker gives the client its own spool directory,
`<data root>/.photocull-immich/tmp/` (mode 700, on the data disk), so the
multipart body never lands in a RAM-backed `TMPDIR`. Stale
`photocull-immich-*` folders left by a killed process are swept once at startup.

**Visibility.** `GET /api/health` carries `"immich": {"pending": N,
"failed": M}` while the hand-off is configured (§3), and each date's outcome is
logged with its counts.

Still missing, by design: deleting PhotoCull's archived copy after Immich
confirmed the asset (that destroys data, so it is a later, owner-approved,
opt-in step; the archive stays the durable second copy), and creating RAW+JPG
stacks — Immich v3 has no automatic stacking and the client returns no asset
ids, so a capture goes up as two assets.

## 10. Immich from the Mac app (single-machine)

Owners without a home server finalize on the Mac. When they configure an
Immich server, each successful Mac Finalize sends that session's keepers to it:
the archived originals, with a keeper the owner cropped, tilted or rotated going
up as its edited JPEG in its JPG's place — under that JPG's own name, beside the
RAW, so the photo is exactly two assets. A keeper with a RAW is archived as its
render, so its archived JPG is the edit and its uncropped original is in the
Trash (`CORE-SPEC.md` §7); a JPG-only keeper's archive keeps the original JPG,
and the render is the only copy of its edit. Everything else stays as before:
the upload itself moves and trashes nothing, and no route or phone flow exposes
it.

**Settings.** Settings ▸ Finalize ▸ Immich holds the server address and API
key. The address is stored in the mode-scoped preferences (`AppDefaults`), the
key in the mode-scoped login Keychain — never in `config.toml`, never logged.
The section is off until both are saved. "Test Connection" runs `ping()`
against the address in the field: it proves the server answers, not that the
key is valid (a wrong key surfaces as a 401 on upload). Fixture runs show the
section as unavailable and persist nothing.

**What is sent.** The finalized session's originals in `<archive>/<date>/` —
each JPG and each RAW as a separate asset — and, for every keeper whose sidecar
edit is not the identity, the rendered JPEG in place of that keeper's JPG (see
the next section). The order is stem, a capture's JPG or its edited replacement
before its RAW. Finalize's dump/export copies are not read. For an original,
`fileCreatedAt` is EXIF `DateTimeOriginal` when the file has one, otherwise the
file's modification date; `fileModifiedAt` is the modification date. The upload
runs in the background, off the main actor, through one shared `ImmichClient`,
whose own cap keeps at most two transfers in flight. Sessions are uploaded one
at a time.

**Edited keepers: rendered before Finalize.** A crop, tilt or rotation lives
only in the inbox sidecar, and Finalize deletes the sidecar with the session, so
the Mac renders those keepers first, while the sidecar still exists — and only
when the Immich hand-off is configured, passes its safety gate and is not owned
by Server sync. `ImmichEdits` (Core) reads the session and makes a job for each
photo that will be archived (the Mac rule archives keep and undecided; only
rejects are excluded) and whose crop is not full-frame, tilt is non-zero or
rotation is non-zero. Only JPG pairs can be rendered: a RAW-only stem has no
decodable source, so its original uploads without an edit. Each job goes through
the same `ImagePipeline.export` Finalize uses for `.applyCrop` dump output: the
same core call (order: rotate, tilt, crop), the same q95 encode and the same
EXIF policy, so the render is that export rather than a second interpretation of
it — into

    <parent of inbox>/.photocull-immich-renders/<date>/<STEM>-edit.jpg

That dot-folder is beside `.photocull-previews/` and `.photocull-incoming/`,
never inside the inbox, archive or dump, and derives from the already
mode-scoped config, so a DEV run can only write inside the dev library. There is
no config key. Rendering runs off the main actor, between the confirmation and
Finalize itself, and it is not a silent wait: the main window's Finalize toast
shows "Rendering edits for Immich 3/40…" as it goes and names a render that
failed, the section's status line carries the same text, and the final toast
says how many edits were rendered and how many could not be. A failed render is
only reported and skipped: the original still uploads, and Finalize never fails
because of a render.

**Edited keepers are keyed on the archive name.** Finalize suffixes a name that
collides with an older archived file (`IMG_0001.JPG` → `IMG_0001_2.JPG`), so a
render named for the inbox stem could be matched to the older photo that still
has that stem — wrong capture date, wrong `deviceAssetId`, and the edit grouped
with the wrong originals. Finalize therefore reports, per date, the archive name
every keeper was given (`FinalizeResult.archivedNames`), and right after the run
the Mac renames each render from `<INBOX STEM>-edit.jpg` to
`<ARCHIVE STEM>-edit.jpg`. A render whose source was not archived is removed: an
edit is never attached to another photo's group, and never uploaded alone.

On upload the render takes its stem's JPG place: it is sent under the original
JPG's filename (`IMG_0001.JPG`, not `IMG_0001-edit.jpg`) and the photo's stem as
`deviceAssetId` (no `-EDIT`), so Immich shows one JPG beside `IMG_0001.RAW`
rather than a second copy. Its `fileCreatedAt` is the capture's — the original
JPG's EXIF date, else its modification date — and its `fileModifiedAt` is the
render file's own modification time, i.e. when PhotoCull made it. A render that
can never be read (gone, a symlink loop, not a regular file), or that Immich
refuses for good (a 4xx that is not worth retrying), falls back to the archived
JPG: the photo still reaches Immich with a JPG, and the section's status line
reports each substitution in one line at the end of the pass. That render is
then deleted, so a later pass for the same date cannot upload the edited frame
beside the archive's JPG — Immich dedupes by checksum, not by name, so a second
upload would stay as a second JPG asset for the same photo. A failure
that may clear — a transport error, a 5xx, a spool that cannot be written —
keeps the date queued instead of substituting, and an `EMFILE`, `EIO` or
`EACCES` on the render is not treated as "the render is gone". A retried date
whose renders are gone simply uploads what the archive holds: for a keeper with
a RAW that JPG is the render itself, for a JPG-only keeper the original frame.

**Rendered-copy cleanup.** Renders are PhotoCull's own derived data. A date's
render folder is removed only after every asset of that session was confirmed
(`created` or `duplicate`), and when a date is dropped as terminal — nothing will
retry it, so its renders would otherwise stay forever. A stem whose render fell
back to the archived JPG loses that one render as soon as the JPG is confirmed,
while the rest of a still-queued date's renders stay for its retry.
Disconnecting removes the whole render cache. Archive, dump, inbox and trash are
never touched.

A date that is still queued for a retry keeps its renders through the next
render pass, because they belong to the session waiting to upload and its retry
can run at any moment: the pass only adds or replaces the stems it renders now
(each render replaces its own file in one `renameat`), never wipes the folder.
A date that is *not* queued is a fresh run: its older renders are dropped first,
so a re-finalized session never uploads a stale stem, and a run with no edits
left drops the folder. A cancelled or failed Finalize never queues a date, so
renders it made are replaced by the next run for that date and otherwise stay
until disconnect; because no result exists, those renders keep their inbox
stems and are re-keyed by the next successful run.

**Edited keepers on older uploads.** An Immich asset uploaded before this
change sits beside the photo as a separate `<STEM>-edit.jpg` copy. Nothing
deletes or re-uploads it: future passes describe only the archive and the
current render cache, and the owner can remove an old copy in Immich if they
want the photo's JPG to be the edited frame alone.

**Safety gate (DEV and fixture builds).** A development build may only upload
to an Immich whose URL host is loopback — `127.0.0.1`, `::1` or `localhost` —
i.e. a fake/dev server on the same Mac; any other address is refused with a
message, at save time and again before the first file. Fixture runs never
upload at all. The installed app (REAL mode) has no host restriction, so the
owner's Immich may live anywhere on the network. The rule exists so a dev run
can never push the owner's test photos into a real Immich.

**Retry, no ledger.** Immich's checksum dedupe makes re-sending a finished file
a cheap `duplicate`, so the app keeps only a mode-scoped list of session dates
whose upload did not finish. Those dates are retried on the next launch, after
the next Finalize, and from the section's "Retry" button; a completed session
leaves the list. There is no per-file ledger and no resume at a byte offset.
A failed pass stops at the first failed file and leaves the session queued
rather than hammering a server that is down or a key that was rejected.

A session that cannot succeed by retrying is dropped from the list instead, so
one broken date can never block every later one: its archive folder or a file
in it is missing or unreadable, or Immich rejected a file for good — any 4xx
except 401, 403, 408 and 429, which mean a wrong key, a forbidden key, or a
server that is busy or timing out, and so are worth retrying. The section keeps
a short note naming the date and the reason (until the app quits or Immich is
disconnected), the pass moves on to the next date, and the archive copy is not
touched.

**Home-server owners.** Once Server sync is configured, the server's Finalize is
the single owner of the Finalize → Immich hand-off (§9), so the Mac section is
disabled with a one-line explanation and the upload path refuses — including for
a pass that is already running, which stops before its next file. Configure the
hand-off on the server (§6) and the Mac's section stays off. Edited keepers
still reach Immich on that setup: the Server sync pass renders them on the Mac,
uploads them to the server, and the server's Finalize hands them on with the
originals (§7 "Edited keepers travel through the server"). The Mac's own render
cache is used either way; only the uploader differs.

**Follow-up: stacks.** Immich v3 has no automatic RAW+JPG stacking, and the
client does not return asset ids, so the Mac hand-off uploads a capture's JPG
and RAW as separate assets. Creating one stack per capture through
`/api/stacks` is a deliberate follow-up, not part of this pass.
