# PhotoCull on a home server

`photocull-serve` (contract: [REMOTE-CULL.md §6](REMOTE-CULL.md#6-home-server-photocull-serve),
with the session-id API and the v2 upload routes in
[ARCHITECTURE.md §3](ARCHITECTURE.md#3-http-api-v2-unified-client-protocol)) in
Docker behind `tailscale serve`. The server binds `127.0.0.1` only and the
container uses the host network, so the API is on the host's loopback where
Tailscale picks it up — never on the LAN, never on `0.0.0.0`.

Files: `deploy/Dockerfile` (multi-stage — `swift:6.2-noble` builds a statically
linked release binary, `ubuntu:noble` runs it as a non-root user) and
`deploy/compose.yaml`. Build context is the repository root; `.dockerignore`
keeps the checkout out of it.

## 1. Build the image

```bash
docker build -f deploy/Dockerfile -t photocull-serve:dev .
```

Dependencies come from `Package.resolved` only; a toolchain that would
re-resolve them fails the build instead of shipping other versions. The image
also compiles the portable image core (`image-core/`, Rust + `cmake`/`nasm`) in a
pinned Rust stage, so the first build downloads more and takes longer, but the
running container is unchanged: one statically linked `photocull-serve` binary.

`scripts/e2e-serve.sh` builds this same Dockerfile with podman and checks the
whole API against a throwaway DEV library in a container volume: health and the
bearer token, a resumable upload, sessions/preview/original, the SSE stream, the
still-arriving refusal, Finalize and its archive/trash moves, and the Immich
hand-off against a loopback stub. It creates and then removes its own containers,
volume and image tag.

## 2. Settings

Set these once in the shell; the steps below use them:

```bash
export PHOTOCULL_DATA=/srv/photocull
export PHOTOCULL_TOKEN="$HOME/.config/photocull-serve/token"
export PHOTOCULL_IMMICH_KEY="$HOME/.config/photocull-serve/immich-key"   # optional (§10)
export PHOTOCULL_UID=$(id -u) PHOTOCULL_GID=$(id -g)   # defaults: 1000:1000
export PORT=8723                                       # default
```

The Immich hand-off is opt-in and off until both `--immich-url` and
`--immich-key-file` are in the container's command (§10).

## 3. Data root

A folder of its own, **not** inside another app's data (e.g. Immich's upload
library — its stack must never see foreign folders). For example `/srv/photocull`:

```bash
mkdir -p "$PHOTOCULL_DATA/inbox"
touch "$PHOTOCULL_DATA/.photocull-serve-root"            # the marker that opts a folder in
chown -R "$PHOTOCULL_UID:$PHOTOCULL_GID" "$PHOTOCULL_DATA"
```

The server never creates the root, the marker or the inbox. Everything else it
creates lives beside them:

```text
$PHOTOCULL_DATA/
  inbox/<session-folder>/                  # the photos of an open session
  archive/<session-folder>/                # a finalized session's keepers
  trash/<session-folder>/                  # its rejects
  dump/                                    # Mac-only, stays empty here
  .photocull/
    state.db                               # sessions, photos, decisions, Immich queue
    staging/                               # bytes of an upload still arriving
    immich-tmp/                            # Immich render/multipart spool, wiped at start
    immich.lock                            # flock: one uploader per library root
  .photocull-previews/<session-folder>/    # 2048 px preview cache
  .photocull-incoming/<session-folder>/    # staging for the legacy /api/sync routes (§7)
  .photocull-finalized/<session-folder>    # one record per finalized folder
```

A session is addressed by an opaque id its client chooses when it declares the
upload (§7), and that id is also the `inbox/`, `archive/` and `trash/` folder
name — so two shoots on the same calendar day never collide, and a finalized
session's id is never reused. The session's `date` (`YYYY-MM-DD` or `undated`)
is display only.

`state.db` is the library: sessions and their monotonic `rev`, the declared and
on-disk files with their hashes, the per-field decisions, and the Immich queue.
Deleting it loses decisions and queue state, never a photo — the files stay
ordinary JPGs and RAWs in normal folders. The server does not write
`.photocull.json` any more: it imports an existing one once (decisions, crops,
tilts, quarter turns) and, at Finalize, writes the merged sidecar into the folder
only for the file moves, which then remove it with the folder. The retired file
queue `.photocull-immich/` and the old `.photocull-edits/` are neither read nor
created. A `.part` file left under `.photocull/staging/` by an abandoned upload
is safe to delete when no upload is running.

A DEV host (`photocull-serve` without `--real`) never uses this folder: it serves
its own throwaway library under the container user's home
(`~/Library/Caches/PhotoCull-Dev`), exactly like a dev build of the Mac app.
That path follows the passwd home directory (`/home/ubuntu` in this image), not
`$HOME`. A DEV host also refuses an Immich origin that is not loopback (§10).

## 4. Token and Immich key files

```bash
mkdir -p "$(dirname "$PHOTOCULL_TOKEN")"
(umask 077; openssl rand -base64 32 | tr '+/' '-_' | tr -d '=' > "$PHOTOCULL_TOKEN")
chmod 600 "$PHOTOCULL_TOKEN"
chown "$PHOTOCULL_UID:$PHOTOCULL_GID" "$PHOTOCULL_TOKEN"
```

`photocull-serve` reads a regular file (no symlink), refuses one that group or
others can access, and needs at least 32 characters. The file is bind-mounted
read-only, so the host's owner and mode are exactly what the server checks: mode
`600` and owned by the container's user.

The Immich API key file (§10) is checked exactly the same way. Create the key in
Immich (Account Settings → API Keys) with the `asset.upload` permission and
nothing else, then write it the same way:

```bash
(umask 077; printf '%s' '<paste the key>' > "$PHOTOCULL_IMMICH_KEY")
chmod 600 "$PHOTOCULL_IMMICH_KEY"
chown "$PHOTOCULL_UID:$PHOTOCULL_GID" "$PHOTOCULL_IMMICH_KEY"
```

Never commit the key, paste it into `deploy/compose.yaml`, or leave it in a
shell history you share: the compose file only mounts the file read-only.

## 5. Start

Check §6 first: on a box where a `tailscale serve` handler already points at
`127.0.0.1:$PORT`, the server is reachable on the tailnet the moment it starts.

```bash
docker compose -f deploy/compose.yaml up -d
docker compose -f deploy/compose.yaml logs -f
```

Compose refuses to start when `PHOTOCULL_DATA` or `PHOTOCULL_TOKEN` is unset
instead of guessing a path. The service runs as `PHOTOCULL_UID:GID` — the owner
of the data root and the token file — with a read-only root filesystem, `init`,
`restart: unless-stopped`, and only the data root writable. Startup logs the
mode (`REAL`), the data root, the inbox, `127.0.0.1:<port>` and the PWA folder,
plus the Immich origin and queue depth when the hand-off is on (never the key).
Before it starts listening it settles a Finalize a crash interrupted (a session
left `recovering`, §8), resumes queued Immich files (§10) and runs the trash
retention sweep (§8).

Sanity check from the server itself:

```bash
curl -s -H "Authorization: Bearer $(cat "$PHOTOCULL_TOKEN")" "http://127.0.0.1:$PORT/api/health"
```

## 6. HTTPS on the tailnet

The contract reserves tailnet port 8443. Never replace another app's handler —
read the current ones first:

```bash
tailscale serve status
```

- If a handler already proxies `http://127.0.0.1:$PORT`, either reuse it
  deliberately (skip the next command and pair on its port) or pick another `PORT`.
- If 8443 already carries something else, use the next free tailnet port
  (`--https=8444`, …) and that number in the pairing URL.

```bash
tailscale serve --bg --https=8443 "http://127.0.0.1:$PORT"
```

Pair once on the phone, with the MagicDNS name `tailscale status` reports:

```
https://<magicdns>:8443/#token=<token>
```

The PWA stores the token and removes the fragment from the address bar.

## 7. Clients: the phone PWA, and the Mac until Slice 4

The **phone PWA** the server serves at `/` is a full client: it lists sessions by
id, culls, and (on a host whose `/api/health` says `"finalize": true`) finalizes,
all over the routes below.

The **Mac app** is not on this API yet. Its Settings → Server sync still uses the
legacy date-addressed `/api/sync/sessions/{date}` routes (manifest, previews,
files) and it still reads and writes a session's `.photocull.json`; the server
keeps registering those routes for it, and a date Finalize recorded in
`.photocull-finalized/<session-folder>` makes the Mac's later upload passes skip
it. `/api/health` now reports `"api": 2`; the legacy client accepts any
generation ≥ 1, because the routes it calls are still there and `"upload"` is
what really says whether they are. Moving the Mac onto the session-id API is
Slice 4 of [ARCHITECTURE.md](ARCHITECTURE.md).

### 7.1 Upload a session (the v2 routes)

A client chooses the session id and declares exactly what it will send, so the
server never guesses which photos belong together:

| Route | What it does |
|---|---|
| `POST /api/uploads/sessions` | Declare `{id, date, photos:[{stem, jpg?, raw?}]}`, each file with `name`, `size`, `sha256`, `mtime_ns`. Idempotent; re-declaring a file with different bytes is a `409`. |
| `GET /api/uploads/sessions/{id}` | Per file `missing` / `partial` + `received` / `complete`, plus the stems whose preview is cached. |
| `PUT /api/uploads/sessions/{id}/previews/{stem}` | A client-rendered 2048 px preview, which may arrive before its original so culling can start. |
| `PUT /api/uploads/sessions/{id}/files/{name}?offset=N` | Resumable bytes into `.photocull/staging/`. The final byte verifies the SHA-256, applies the declared mtime, renames into `inbox/<session-folder>/` without ever overwriting a name, and records the file `complete` with a `rev` bump. |

`offset` must equal the bytes already staged, so an interrupted upload resumes
exactly where it stopped; nothing in the inbox is ever unlinked, so a request
that died between its rename and its commit is adopted by a retry. A
`finalizing` or `recovering` session refuses these writes with `409`, and a
finalized session's upload status is `410`.

### 7.2 Cull and follow along

| Route | What it does |
|---|---|
| `GET /api/sessions` | Open (and `recovering`) sessions, newest first, with `id`, `date`, `status`, `rev`, the `total`/`keep`/`reject`/`undecided` counts, and upload progress (`verified` of `required` declared files; a rejected photo's RAW is not required). |
| `GET /api/sessions/{id}` | The session's photos (stem, `hasRaw`, `jpgState`/`rawState`, decision, rotation, tilt, crop, per-field stamps, and the cached `exif` summary once a preview has been served) and a `preview` URL plus an `original` URL for every complete JPG. `410` once finalized. |
| `GET /api/sessions/{id}/photos/{stem}/preview` | 2048 px sRGB JPEG; the server renders it from the JPG (or a RAW's embedded JPEG) when a client has not uploaded one. `ETag`, `If-None-Match` → `304`. |
| `GET /api/sessions/{id}/photos/{stem}/original` | The verified full-res JPG, for a client's 1:1 zoom. Same `ETag`/`304` semantics. |
| `POST /api/sessions/{id}/changes` | `{"changes":[{stem, field, value, at}]}` for `decision`, `rotation`, `crop` and `tilt`. The server clamps `at` to its own clock + 60 s, merges per field (newest stamp wins), bumps `rev` and returns the authoritative session. |
| `GET /api/events` | Server-sent events: `session_updated {id, rev}`, `session_finalized {id}`, `upload_progress {id, verified, required}`, `immich_updated {pending, failed}`, plus a comment heartbeat. There is no replay — a client that reconnects resynchronises from `rev`. |

## 8. Finalize on the server

A decided session can be finalized where its photos live — from the phone with
**Finalize…** in the session's culling view (shown because this host's
`/api/health` carries `"finalize": true`), or by hand:

```bash
curl -s -X POST -H "Authorization: Bearer $(cat "$PHOTOCULL_TOKEN")" \
  -H 'Content-Type: application/json' -d '{"confirm": true}' \
  "http://127.0.0.1:$PORT/api/sessions/<session-id>/finalize"
```

Keepers move to `archive/<session-folder>/`, rejects and their RAWs (a rejected
RAW-only stem included) to `trash/<session-folder>/`, and the emptied session
folder with its `.photocull.json` goes away along with that session's preview
cache. The response is the
session's summary (`status: finalized`, the `keep`/`reject` counts) and the
session leaves every list; its detail route then answers `410`. The folder is
recorded in `.photocull-finalized/` as soon as the last photo has moved, so the
legacy Mac upload passes skip it instead of recreating the session it just
emptied.

An **edited keeper with a RAW** (cropped, tilted or rotated in the session's
authoritative state — from the Mac or the phone) is rendered by the server
itself with the portable image core (byte for byte identical to the Mac) and
archived under the original JPG's name, while its uncropped original JPG goes to
`trash/<session-folder>/` with the rejects — the RAW is the untouched copy. A
render that fails or cannot preserve EXIF leaves the original JPG in the archive,
logs the reason and how many keepers kept their original, and never fails the
finalize. A JPG-only edited keeper always keeps its original in
`archive/<session-folder>/`.

The route is a `409` while any photo is still undecided, while a declared file
is still arriving (every file the session declared for a non-rejected photo must
be `complete`; the RAW of a photo rejected on the server is excused, since a
client never sends it), while the session is `finalizing` or `recovering`, or
when a destination name is taken in `archive/<session-folder>/` or in
`trash/<session-folder>/`. A refusal that moved nothing reopens the session; a
failure that may have moved files leaves it `recovering` with a `409` naming the
recovery record (`.photocull-recovery.json`) and the `.photocull-claims-*`
folder inside the session folder, for the owner to repair before finalizing
again. Keepers are then handed to Immich if §10 is configured; without it
nothing changes.

Rejects are kept, not deleted: `--trash-retention-days N` (default `30`, `0` =
keep forever) removes whole trash folders older than that. Two kinds are swept,
and nothing else: the legacy `trash/<YYYY-MM-DD>/` folders, and
`trash/<folder_name>/` for a **finalized** session in `.photocull/state.db` (an
upload-declared session's folder is named by its id, not by a date). An open
session's folder, an unknown name, `undated`, or any other entry is never
touched. The sweep runs once at startup, before the API starts listening, so a
long upload or a request never races it; it only removes real directories (a
symlinked trash root or a symlinked entry is refused), and it reads the store
without creating one — a library with no `state.db` still expires its date
folders. To change the retention, add the flag to the `command:` list in
`deploy/compose.yaml`:

```yaml
      - --trash-retention-days
      - "90"
```

## 9. Stop, update, and what does not work yet

```bash
docker compose -f deploy/compose.yaml down        # stop and remove the container
git pull && docker compose -f deploy/compose.yaml build \
  && docker compose -f deploy/compose.yaml up -d  # update
```

A startup refusal (missing marker, bad token file) is permanent, so with
`restart: unless-stopped` the container restarts in a loop; `logs` shows why.

Still pending (later phases of [ARCHITECTURE.md](ARCHITECTURE.md)):

- The Mac app is still a legacy date-addressed `/api/sync` client (§7); only the
  phone PWA speaks the session-id API.
- Previews and the legacy upload staging still live in `.photocull-previews/`
  and `.photocull-incoming/` beside the inbox rather than under `.photocull/`
  ([§2.1](ARCHITECTURE.md#21-on-disk-layout)); consolidating them is a migration
  scheduled with the deletion of the legacy routes in Slice 5.
- Mac cache eviction (sessions the server has verified are marked “safe to
  wipe”; the Mac keeps every original until eviction ships), RAW+JPG stacking in
  Immich, and deleting PhotoCull's archived copy once Immich confirmed it.

## 10. Immich hand-off

A successful server-side Finalize queues that session's archived keepers — with
the edited JPEG the server rendered at Finalize for a keeper the owner cropped,
tilted or rotated going up in place of that keeper's JPG, under the JPG's own
name and capture date — to Immich
([REMOTE-CULL.md §9](REMOTE-CULL.md#9-immich-upload-library-and-server-hand-off)).
So a photo reaches Immich as exactly one JPG, the edited frame. A render that
cannot be read, or that Immich refuses for good, is replaced by the archived JPG
so the photo still arrives. What the archive keeps under that name differs: a
keeper with a RAW is already archived as the render (§8), so the archived JPG
and the render are the same bytes; a JPG-only edited keeper's archive keeps its
original, and the uploader renders that keeper's edit on demand instead.

The hand-off is opt-in and off by default: add the two flags to the `command:`
list in `deploy/compose.yaml`, or neither.

```yaml
    volumes:
      - "${PHOTOCULL_DATA:?set PHOTOCULL_DATA to the server's data root}:/data"
      - "${PHOTOCULL_TOKEN:?set PHOTOCULL_TOKEN to the token file}:/run/photocull/token:ro"
      - "${PHOTOCULL_IMMICH_KEY:?set PHOTOCULL_IMMICH_KEY to the Immich key file}:/run/photocull/immich-key:ro"
    command:
      # … everything already there, then:
      - --immich-url
      - "${IMMICH_URL:?set IMMICH_URL to Immich's origin}"
      - --immich-key-file
      - /run/photocull/immich-key
```

Set `IMMICH_URL` to Immich's origin **as the server's host sees it**, with no
path: because the container uses the host network, that is Immich's own
published port on the host, e.g. `http://127.0.0.1:2283`. A trailing `/api` is
accepted. Store the API key in `$PHOTOCULL_IMMICH_KEY` as §4 shows — read-only
in the container, mode `600` on the host — and never in the compose file or the
repository. Both flags must be present or neither; a DEV host additionally
refuses any Immich origin that is not loopback, so a development run can never
push test photos into a real Immich.

What it does: the queue is the `immich_queue` table in `.photocull/state.db`,
one row per archived file (a JPG and its RAW are two rows, and a JPG-only edited
keeper's row carries the edit to render). Finalize **stages** the rows under its
own session lock, from exactly the sidecar and the files it is about to move, and
the transaction that marks the session finalized flips them to `pending`; a
`staged` row is never uploaded and never counted, so nothing describing a file
still in transit can reach Immich. The finalize response does not wait for the
upload. Rejects in `trash/` are never sent. The archive copy is not deleted: it
stays as the second copy (deleting it after Immich confirms the asset is a later,
opt-in step).

One uploader runs per library root and holds a `flock` on
`.photocull/immich.lock` for its lifetime, so a second one — in any process —
refuses to start instead of racing the first. It uploads each row's file to
Immich's `/api/assets` (JPG before its RAW, with the file's mtime as the capture
time), records `immich_asset_id` on success and wipes/recreates
`.photocull/immich-tmp/` at every start; that spool is on the data disk, never in
the container's RAM-backed `/tmp`. A row's status is `pending`, `done` or
`failed`:

- Transport errors, 5xx, 401, 403, 408 and 429 keep the row pending and retry
  with a 1-to-30-minute backoff. The worker polls its queue (at most a minute
  apart while it is idle), so a fresh finalize's rows go up within a minute
  without a restart.
- A file that can never be read (gone, a symlink, not a regular file) or a
  permanent Immich rejection (any other 4xx) marks only that row `failed` with
  the reason; the other photos and sessions continue.
- A render that fails is a normal retry with backoff, so the edit is not thrown
  away. Only after three failed renders does the archived JPG go up instead,
  with a log line saying so.

The queue's depth is in `GET /api/health` (`"immich": {"pending": N, "failed":
M}`), and the failed rows and their reasons are readable without SSHing in:

```bash
curl -s -H "Authorization: Bearer $(cat "$PHOTOCULL_TOKEN")" \
  "http://127.0.0.1:$PORT/api/immich/status"        # pending/done/failed + the failed rows
curl -s -X POST -H "Authorization: Bearer $(cat "$PHOTOCULL_TOKEN")" \
  "http://127.0.0.1:$PORT/api/immich/retry"         # requeue every failed row
```

A wrong key shows up in `docker compose logs` as HTTP 401 and the rows stay
pending; fix the key file and restart the service to retry at once (or wait for
the backoff). Immich error text that echoes the key is scrubbed before it is
stored or served.

The retired file queue (`<data root>/.photocull-immich/`, one record per date) is
never imported automatically: its old worker uploaded **every** original under
`archive/<date>/`, which can include a session that already reached Immich, so a
blind import could duplicate a whole shoot. With the hand-off configured,
startup instead logs one warning per leftover date record, naming
`.photocull-immich/pending/<date>` (or `failed/<date>`) and the exact repair.
That repair is an explicit, idempotent one-shot that enqueues the date's
archived JPGs/RAWs as ordinary pending rows and exits (no token, no listener):

```bash
photocull-serve --real --data-root /data --immich-requeue-archive-date YYYY-MM-DD
```

Each file is queued with its uppercased stem as the Immich `deviceAssetId` and
its modification time as the capture time, exactly as the old worker sent it,
under the synthetic session id `legacy-<date>`. Re-running it queues nothing
new, and an existing row (pending, done or failed) is left as it is. Immich's
checksum dedupe still makes a re-upload of a file that already arrived cheap;
review a date's archive before re-queueing it if you are unsure.

Immich keeps owning its upload library: PhotoCull sends bytes over HTTP and
never writes into it (§3). RAW+JPG stacking is not done: Immich v3 has no
automatic stacker and the client returns no asset ids.
