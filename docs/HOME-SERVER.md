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
re-resolve them fails the build instead of shipping other versions.

## 2. Settings

Set these once in the shell; the steps below use them:

```bash
export PHOTOCULL_DATA=/srv/photocull
export PHOTOCULL_TOKEN="$HOME/.config/photocull-serve/token"
export PHOTOCULL_UID=$(id -u) PHOTOCULL_GID=$(id -g)   # defaults: 1000:1000
export PORT=8723                                       # default
```

The later Immich upload phase adds `IMMICH_URL` and `IMMICH_API_KEY` (§9); no
code reads them yet.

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
`.photocull-previews/` (uploaded previews) and `.photocull-incoming/` (upload
manifests and staging) live beside `inbox/` inside `$PHOTOCULL_DATA`, so no
extra volume mounts are needed. `archive/` and `dump/` appear under the root
when Finalize runs (a later phase).

## 4. Token file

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
mode (`REAL`), the data root, `127.0.0.1:<port>` and the PWA folder.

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
(keep/reject/rotation) writes the session sidecar. Photos placed in
`inbox/<YYYY-MM-DD>/` by hand still work, though Linux cannot decode previews
on its own. Abandoned `.part` files under `.photocull-incoming/` are safe to
delete when no upload is running.

## 8. Stop, update, and what does not work yet

```bash
docker compose -f deploy/compose.yaml down        # stop and remove the container
git pull && docker compose -f deploy/compose.yaml build \
  && docker compose -f deploy/compose.yaml up -d  # update
```

A startup refusal (missing marker, bad token file) is permanent, so with
`restart: unless-stopped` the container restarts in a loop; `logs` shows why.

Still pending (later phases): two-way decision sync back to the Mac, Mac cache
eviction (sessions the server has verified are marked “safe to wipe”; the Mac
keeps every original until eviction ships), Finalize on the server, and the
Immich upload flow (the client library exists — §9).

## 9. Immich upload (later phase)

Server-side Finalize will upload keepers to Immich through `PhotoCullImmich`
([REMOTE-CULL.md §8](REMOTE-CULL.md#8-immich-upload-library-only)). Nothing
reads these settings yet; when the upload phase lands they join the
container's environment and come from the git-ignored `.env` or the shell,
never from the committed `deploy/compose.yaml`:

```bash
export IMMICH_URL=http://127.0.0.1:2283   # Immich's origin on the host
export IMMICH_API_KEY=...                 # from Immich, never committed
```

Create the API key in Immich (Account Settings → API Keys) with the
`asset.upload` permission and nothing else. Because the container uses the host
network, Immich's own published port on the host's loopback is the origin to
use. Immich keeps owning its upload library: PhotoCull sends bytes over HTTP
and never writes into it (§3).

The client spools each upload body to the system temporary directory, which is
`tmpfs` in this container. Before the upload phase ships, give it a disk-backed
`TMPDIR` (e.g. a folder under the data root) so a large RAW is not written
into RAM.

A process killed mid-upload (SIGKILL, container stop, power loss) leaves its
`photocull-immich-*` folder behind. That is harmless while nothing is uploading
— every folder belongs to one upload that never finished — so delete stale ones
by hand, or let the upload phase sweep them at startup. This matters more once
`TMPDIR` is disk-backed: leftovers then survive a reboot instead of vanishing
with `tmpfs`.
