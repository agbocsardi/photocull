# PhotoCull on a home server

`photocull-serve` (contract: [REMOTE-CULL.md §6](REMOTE-CULL.md#6-home-server-photocull-serve))
in Docker behind `tailscale serve`. The server binds `127.0.0.1` only and the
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

The server never creates the root, the marker or the inbox. Session folders are
`inbox/<YYYY-MM-DD>/`, holding photos plus the `.photocull.json` sidecar;
`.photocull-previews/` (previews, generated or uploaded), `.photocull-edits/`
(edited keepers rendered by the server's Finalize, see §10) and
`.photocull-incoming/` (upload
manifests and staging) live beside `inbox/` inside `$PHOTOCULL_DATA`, so no
extra volume mounts are needed. `archive/` and `trash/` appear beside them once
a session is finalized on the server (§8); `dump/` is Mac-only and stays empty.
With the Immich hand-off on, `.photocull-immich/` joins them: the pending and
failed date records, and the client's upload spool (§10).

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
mode (`REAL`), the data root, `127.0.0.1:<port>` and the PWA folder, plus the
Immich origin and queue depth when the hand-off is on (never the key).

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

## 7. Connect the Mac app

In PhotoCull on the Mac, open **Settings → Server sync** and enter:

- **Server URL**: the HTTPS origin from §6 (`https://<magicdns>:8443`, with no
  path or `#token=…` fragment)
- **Server token**: the bearer token stored in `$PHOTOCULL_TOKEN`

The Mac uploads previews first, then JPGs, then non-rejected RAWs (including
RAW-only photos) ([REMOTE-CULL.md §7](REMOTE-CULL.md#7-mac--server-upload)).
Sessions appear in the phone PWA as soon as previews arrive, and culling
(keep/reject/rotation) writes the session sidecar. The server can also render a
preview itself — same image core, same bytes — so photos placed in
`inbox/<YYYY-MM-DD>/` by hand get previews too, including a RAW-only file whose
RAW embeds a JPEG. Abandoned `.part` files under `.photocull-incoming/` are safe
to delete when no upload is running.

## 8. Finalize on the server

A decided session can be finalized where its photos live
([REMOTE-CULL.md §8](REMOTE-CULL.md#8-server-side-finalize)) — from the phone
with **Finalize…** in the session's culling view (shown because this host's
`/api/health` carries `"finalize": true`), or by hand:

```bash
curl -s -X POST -H "Authorization: Bearer $(cat "$PHOTOCULL_TOKEN")" \
  -H 'Content-Type: application/json' -d '{"confirm": true}' \
  "http://127.0.0.1:$PORT/api/sessions/2026-11-20/finalize"
```

Keepers move to `archive/<date>/`, rejects and their RAWs (a rejected RAW-only
stem included) to `trash/<date>/`, and the emptied session folder with its
`.photocull.json` goes away along with that date's `.photocull-incoming/` and
`.photocull-previews/` folders (`.photocull-edits/` is kept while the §10
hand-off uploads it, or dropped here when no hand-off is configured). An
**edited keeper with a RAW** (cropped, tilted or rotated in the server's
authoritative sidecar — from the Mac or the phone) is rendered by the server
itself with the portable image core (byte for byte identical to the Mac) and
archived under the original JPG's name, while its uncropped original JPG goes to
`trash/<date>/` with the rejects — the RAW is the untouched copy. A render that
fails or cannot preserve EXIF leaves the original JPG in the archive, logs the
reason and how many keepers kept their original, and never fails the finalize.
A JPG-only edited keeper always keeps its original in `archive/<date>/`. The
route is a 409
while any photo is still undecided, while the date is still syncing (§7: every
declared file it still requires must be `complete`; the RAW of a photo rejected
on the server is excused (see
[REMOTE-CULL.md §8](REMOTE-CULL.md#8-server-side-finalize)), or when a
destination name is taken, in `archive/<date>/` or in `trash/<date>/`. With the
Immich hand-off configured (§10) it also renders edited keepers from the
authoritative sidecar ([REMOTE-CULL.md §3](REMOTE-CULL.md#3-http-api-v1)) into
`.photocull-edits/` under the session lock before the moves and re-keys them to
the archived names, so the edited copy follows the right photo even when a name
collided. A render that fails is logged and skipped; it never fails the
finalize. Without the hand-off nothing is kept in `.photocull-edits/`. The date
is then recorded in `.photocull-finalized/` beside the inbox as soon as the last
photo has moved, so the Mac's later upload passes skip
it instead of recreating the session it just emptied. Keepers are then handed
to Immich if §10 is configured; without it nothing changes.

Rejects are kept, not deleted: `--trash-retention-days N` (default `30`, `0` =
keep forever) removes whole `trash/<date>/` folders older than that. The sweep
runs once at startup, before the API starts listening, so a long upload or a
request never races it; it only removes entries named `YYYY-MM-DD` that are real
directories (a symlinked trash root or a symlinked entry is refused, and
`undated` is never swept). To change it, add the flag to the `command:` list in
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

Still pending (later phases): Mac cache eviction (sessions the server has
verified are marked “safe to wipe”; the Mac keeps every original until eviction
ships), RAW+JPG stacking in Immich, and deleting PhotoCull's archived copy once
Immich confirmed it.

## 10. Immich hand-off

A successful server-side Finalize queues the date and a background worker
uploads that date's archived keepers — with the edited JPEG the server rendered
at Finalize for a keeper the owner cropped, tilted or rotated going up in place
of that keeper's JPG, under the JPG's own name and capture date — to Immich
([REMOTE-CULL.md §9](REMOTE-CULL.md#9-immich-upload-library-and-server-hand-off)).
So a photo reaches Immich as exactly one JPG, the edited frame. A render that
cannot be read, or that Immich refuses for good, is replaced by the archived JPG
so the photo still arrives. What the archive keeps under that name differs: a
keeper with a RAW is already archived as the render (§8 above), so the archived
JPG and the render are the same bytes; a JPG-only edited keeper's archive keeps
its original, and Immich gets the render from the edits folder.
It is opt-in and off by default: add the two flags to the `command:` list in
`deploy/compose.yaml`, or neither.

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
repository. Both flags must be present or neither; a DEV host
(`photocull-serve` without `--real`) additionally refuses any Immich origin that
is not loopback, so a development run can never push test photos into a real
Immich.

What it does: after a successful finalize the keepers are uploaded from
`archive/<date>/` — each JPG and RAW as a separate asset, JPG before its RAW,
both timestamps from the file's modification time. A keeper with a rendered edit
(see above) is uploaded as that edited JPG instead of its archived original,
under the original's file name, so the photo is two assets: the edited JPG and
the RAW. A render that can never be read, or that Immich refuses for good, falls
back to that archived JPG — under its own name and its own date, so the photo has
one JPG asset either way and never two; a transient render failure keeps the date
pending instead. The finalize response does
not wait for the upload. Rejects in `trash/` are never sent. The archive copy is
not deleted: it stays as the second copy (deleting it after Immich confirms the
asset is a later, opt-in step).

Pending dates live in `$PHOTOCULL_DATA/.photocull-immich/pending/<date>` and are
resumed after a restart. A missing archive folder, a file that can never be read
(gone, a symlink loop, not a regular file), or a permanent Immich rejection (any
4xx except 401, 403, 408 and 429) moves that date to
`.photocull-immich/failed/<date>` with the reason and the server moves on;
transport errors, 5xx, 401, 403, 408 and 429 keep the date pending and are
retried with a 1-to-30-minute backoff while the server runs. A full disk, a
missing spool folder, or a file that merely cannot be opened right now
(`EMFILE`, `EIO`, `EACCES`) keeps the date pending too: only a file that can
never be read is terminal. The key is never logged or written to a record — Immich error
text that echoes it is scrubbed. The upload body is spooled to
`$PHOTOCULL_DATA/.photocull-immich/tmp/` on the data disk, not to the container's
RAM-backed `/tmp`; stale `photocull-immich-*` folders are swept at startup. A
symlinked `.photocull-immich/`, `pending/`, `failed/` or `tmp/` refuses startup
(exit 1) instead of leaving the host running with a queue that never fills.
`GET /api/health` then carries
`"immich": {"pending": N, "failed": M}` for a monitoring check:

```bash
curl -s -H "Authorization: Bearer $(cat "$PHOTOCULL_TOKEN")" \
  "http://127.0.0.1:$PORT/api/health"
```

A wrong key shows up in `docker compose logs` as HTTP 401 and the date stays
queued; fix the key file and restart the service to retry at once (or wait for
the backoff). To retry a date that reached `failed/<date>`, remove that record
and put an empty regular file back as `pending/<date>` (keep the pending one if
it is still there), then restart the service — startup resumes pending dates.
Finalizing another date also wakes the worker, but nothing notices a hand-made
record on a timer. Immich keeps owning its upload library: PhotoCull sends bytes
over HTTP and never writes into it (§3). RAW+JPG stacking is not done: Immich v3
has no automatic stacker and the client returns no asset ids.
