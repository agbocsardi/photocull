#!/usr/bin/env bash
# scripts/e2e-serve.sh — end-to-end DEV check of photocull-serve in its container
# (docs/HOME-SERVER.md, docs/ARCHITECTURE.md §3). Builds deploy/Dockerfile with
# podman, runs the image as a DEV host with a throwaway data root in a podman
# volume, and drives the HTTP API with curl: health and auth, a resumable v2
# upload, sessions/detail/preview/original, the SSE stream, the still-arriving
# refusal, Finalize and its archive/trash moves, and — in a second container —
# the Immich hand-off against a loopback stub.
#
# Everything is idempotent and self-cleaning: the containers, the volumes, the
# image tag it created, the SSH tunnel and the temporary folder are removed on
# exit (also on failure). No host path is mounted, and nothing under
# ~/Pictures or ~/.config is ever touched: the container's DEV root lives in a
# podman volume, so a run can never reach a real library. Podman keeps the
# build's intermediate stage as its build cache, so the second run does not
# compile Swift and Rust again; both image listings print IDs so that cache
# entry is recognisable rather than a surprise.
#
# The container uses host networking (like deploy/compose.yaml) because the
# server binds only 127.0.0.1 and a published port cannot reach it. On macOS
# that loopback is the podman machine's, so the script opens an SSH port-forward
# from the host's 127.0.0.1 to the same port in the machine — nothing is exposed
# on the LAN. On native Linux podman there is no machine and curl talks to
# loopback directly. The Immich stub runs inside the serve container's network
# namespace for the same reason: a DEV host only accepts a loopback Immich
# origin.
#
# Usage: scripts/e2e-serve.sh
# Environment:
#   E2E_IMAGE=REF        reuse an existing image and skip the build (default:
#                        build a fresh tag and remove it afterwards)
#   E2E_PORT=N           API port inside the container/machine (default 18723)
#   E2E_IMMICH_PORT=N    Immich stub port (default 18724)
#   E2E_BUILD_TIMEOUT=S  seconds allowed for the build (default 2700)
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
FIXTURES="$ROOT/scripts/fixtures"
PORT=${E2E_PORT:-18723}
IMMICH_PORT=${E2E_IMMICH_PORT:-18724}
BUILD_TIMEOUT=${E2E_BUILD_TIMEOUT:-2700}
BASE="http://127.0.0.1:$PORT"
DATE=$(date +%F)
DATE2=$(date +%F)
RUN=$(date +%Y%m%d%H%M%S)-$$
SID="e2e-serve-$RUN"
SID2="e2e-immich-$RUN"
CONTAINER="photocull-e2e-$RUN"
CONTAINER2="photocull-e2e-immich-$RUN"
VOLUME="photocull-e2e-$RUN"
VOLUME2="photocull-e2e-immich-$RUN"
DEVROOT="/home/ubuntu/Library/Caches/PhotoCull-Dev"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/photocull-e2e.XXXXXX")
FAILURES=0
CHECKS=0
TUNNEL_PID=""
SSE_PID=""
STARTED_MACHINE=0
BUILT_IMAGE_ID=""

if [[ -n ${E2E_IMAGE:-} ]]; then
    IMAGE=$E2E_IMAGE
    KEEP_IMAGE=1
else
    IMAGE="photocull-serve:e2e-$RUN"
    KEEP_IMAGE=0
fi

step() { printf '\n== %s\n' "$*"; }
ok() {
    CHECKS=$((CHECKS + 1))
    printf '   ok    %s\n' "$*"
}
bad() {
    CHECKS=$((CHECKS + 1))
    FAILURES=$((FAILURES + 1))
    printf '   FAIL  %s\n' "$*"
}
note() { printf '   note  %s\n' "$*"; }
die() {
    printf '\nphotocull e2e: %s\n' "$*" >&2
    exit 1
}
alarm() { # seconds command...
    local seconds=$1
    shift
    perl -e 'alarm shift; exec @ARGV or die "exec: $!\n"' "$seconds" "$@"
}

cleanup() {
    set +e
    trap - EXIT INT TERM
    if [[ -n $SSE_PID ]]; then
        kill "$SSE_PID" 2>/dev/null
        wait "$SSE_PID" 2>/dev/null
    fi
    if [[ -n $TUNNEL_PID ]]; then
        kill "$TUNNEL_PID" 2>/dev/null
        wait "$TUNNEL_PID" 2>/dev/null
    fi
    step "cleanup"
    for name in "$CONTAINER2" "$CONTAINER"; do
        if podman container exists "$name" >/dev/null 2>&1; then
            podman rm -f "$name" >/dev/null 2>&1 && printf '   removed container %s\n' "$name"
        fi
    done
    for name in "$VOLUME2" "$VOLUME"; do
        if podman volume exists "$name" >/dev/null 2>&1; then
            podman volume rm -f "$name" >/dev/null 2>&1 && printf '   removed volume %s\n' "$name"
        fi
    done
    if [[ $KEEP_IMAGE -eq 0 ]]; then
        if podman image exists "$IMAGE" >/dev/null 2>&1; then
            podman rmi -f "$IMAGE" >/dev/null 2>&1 && printf '   removed image tag %s\n' "$IMAGE"
        fi
        # A build can leave its result untagged as well; remove it by id.
        if [[ -n $BUILT_IMAGE_ID ]] && podman image exists "$BUILT_IMAGE_ID" >/dev/null 2>&1; then
            podman rmi -f "$BUILT_IMAGE_ID" >/dev/null 2>&1 && printf '   removed image %s\n' "$BUILT_IMAGE_ID"
        fi        # Untagged images this run's build left (its build stage), by id.
        if [[ -f $WORK/images-before ]]; then
            podman images -q --no-trunc --filter dangling=true | sort -u \
                | comm -13 "$WORK/images-before" - | while read -r id; do
                    podman rmi "$id" >/dev/null 2>&1 && printf '   removed build-stage image %s\n' "${id:7:12}"
                done
        fi
    fi
    if [[ $STARTED_MACHINE -eq 1 ]]; then
        printf '   stopping the podman machine this run started\n'
        alarm 180 podman machine stop >/dev/null 2>&1
    fi
    rm -rf "$WORK"
    printf '\n   containers after: %s\n' "$(podman ps -a --format '{{.Names}}' 2>/dev/null | tr '\n' ' ')"
    printf '   volumes after:    %s\n' "$(podman volume ls --format '{{.Name}}' 2>/dev/null | tr '\n' ' ')"
    printf '   images after:\n'
    podman images --format '     {{.Repository}}:{{.Tag}} {{.ID}}' 2>/dev/null
}
trap cleanup EXIT INT TERM

# MARK: - HTTP helpers

_curl() {
    local out
    out=$(curl -sS --max-time 30 -D "$WORK/headers" -o "$WORK/body" \
        -w '%{http_code} %{size_download}' "$@" 2> "$WORK/curl.err" || true)
    LAST_CODE=${out%% *}
    LAST_SIZE=${out##* }
    if [[ -z $LAST_CODE ]]; then
        LAST_CODE=000
        LAST_SIZE=0
    fi
}
api_get() { _curl -H "Authorization: Bearer $TOKEN" "$BASE$1"; }
api_get_if_none_match() { _curl -H "Authorization: Bearer $TOKEN" -H "If-None-Match: $2" "$BASE$1"; }
api_json() { # method path json-file
    _curl -X "$1" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
        --data-binary "@$3" "$BASE$2"
}
api_put() { # path file offset
    _curl -X PUT -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/octet-stream' \
        --data-binary "@$2" "$BASE$1?offset=$3"
}
jqr() { jq -r "$1" "$WORK/body" 2>/dev/null || true; }
header() {
    tr -d '\r' < "$WORK/headers" | awk -v want="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" \
        'tolower($1) == want":" { $1 = ""; sub(/^ /, ""); print; exit }'
}
expect_code() { # want description
    if [[ $LAST_CODE == "$1" ]]; then
        ok "$2 -> HTTP $1"
    else
        bad "$2 -> expected HTTP $1, got $LAST_CODE: $(head -c 300 "$WORK/body")"
    fi
}
expect_jq() { # filter description
    if jq -e "$1" "$WORK/body" >/dev/null 2>&1; then
        ok "$2"
    else
        bad "$2: $(head -c 400 "$WORK/body")"
    fi
}
expect_equal() { # got want description
    if [[ $1 == "$2" ]]; then
        ok "$3 = $2"
    else
        bad "$3: expected $2, got $1"
    fi
}
show_devroot() { # container
    podman exec "$1" sh -c "cd $DEVROOT && find . -maxdepth 3 -type f | sort" \
        2>/dev/null | sed 's/^/   file  /' || true
}

wait_for() { # seconds file pattern description
    local seconds=$1 file=$2 pattern=$3 what=$4 i=0
    while [[ $i -lt $((seconds * 5)) ]]; do
        if grep -q -- "$pattern" "$file" 2>/dev/null; then
            ok "$what"
            return 0
        fi
        sleep 0.2
        i=$((i + 1))
    done
    bad "$what: '$pattern' did not appear in $(basename "$file") within ${seconds}s"
    return 1
}

sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
size() { wc -c < "$1" | tr -d ' '; }

start_host() { # container volume token [immich-origin key]
    local container=$1 volume=$2 token=$3 origin=${4:-} key=${5:-}
    local args=(
        run -d --name "$container" --network host --user 1000:1000
        -v "$volume:/home/ubuntu" -e "PC_TOKEN=$token" -e "PC_PORT=$PORT"
    )
    if [[ -n $origin ]]; then
        args+=(-e "PC_IMMICH_ORIGIN=$origin" -e "PC_IMMICH_KEY=$key")
    fi
    podman "${args[@]}" --entrypoint /bin/sh "$IMAGE" -c '
        umask 077
        printf %s "$PC_TOKEN" > /home/ubuntu/.photocull-token
        if [ -n "${PC_IMMICH_ORIGIN:-}" ]; then
            printf %s "$PC_IMMICH_KEY" > /home/ubuntu/.immich-key
            exec photocull-serve --token-file /home/ubuntu/.photocull-token --pwa /app/pwa \
                --port "$PC_PORT" --immich-url "$PC_IMMICH_ORIGIN" \
                --immich-key-file /home/ubuntu/.immich-key
        fi
        exec photocull-serve --token-file /home/ubuntu/.photocull-token --pwa /app/pwa \
            --port "$PC_PORT"'
}

wait_health() { # seconds
    local i=0
    while [[ $i -lt $(($1 * 2)) ]]; do
        api_get /api/health
        if [[ $LAST_CODE == 200 ]]; then return 0; fi
        sleep 0.5
        i=$((i + 1))
    done
    return 1
}

# MARK: - Preflight

step "preflight"
command -v podman >/dev/null || die "podman is required"
command -v curl >/dev/null || die "curl is required"
command -v jq >/dev/null || die "jq is required"
for file in e2e-a.jpg e2e-b.jpg e2e.raf; do
    [[ -f "$FIXTURES/$file" ]] || die "missing fixture scripts/fixtures/$file"
done
printf '   podman %s, image %s, port %s\n' "$(podman --version | cut -d' ' -f3)" "$IMAGE" "$PORT"
printf '   containers before: %s\n' "$(podman ps -a --format '{{.Names}}' | tr '\n' ' ')"
printf '   volumes before:    %s\n' "$(podman volume ls --format '{{.Name}}' | tr '\n' ' ')"
printf '   images before:\n'
podman images --format '     {{.Repository}}:{{.Tag}} {{.ID}}'

MACHINE_JSON=$(podman machine list --format json 2>/dev/null || echo '[]')
SSH_PORT=""
if [[ $(printf '%s' "$MACHINE_JSON" | jq 'length') -gt 0 ]]; then
    if ! printf '%s' "$MACHINE_JSON" | jq -e '.[] | select(.Running == true)' >/dev/null 2>&1; then
        note "starting the podman machine (it was not running); the script stops it again"
        alarm 300 podman machine start >/dev/null
        STARTED_MACHINE=1
        MACHINE_JSON=$(podman machine list --format json)
    fi
    SSH_PORT=$(printf '%s' "$MACHINE_JSON" | jq -r '[.[] | select(.Running == true)][0].Port // empty')
    SSH_USER=$(printf '%s' "$MACHINE_JSON" | jq -r '[.[] | select(.Running == true)][0].RemoteUsername // empty')
    SSH_KEY=$(printf '%s' "$MACHINE_JSON" | jq -r '[.[] | select(.Running == true)][0].IdentityPath // empty')
    [[ -n $SSH_PORT ]] || die "cannot read the podman machine's SSH port"
fi

# MARK: - Build

step "build $IMAGE from deploy/Dockerfile"
if [[ $KEEP_IMAGE -eq 1 ]]; then
    podman image exists "$IMAGE" || die "E2E_IMAGE=$IMAGE does not exist"
    note "reusing $IMAGE (E2E_IMAGE set: no build, no removal)"
else
    # The multi-stage build leaves its ~6 GB build stage as an untagged image;
    # record which images existed so cleanup removes only what this run made.
    podman images -q --no-trunc | sort -u > "$WORK/images-before"
    if ! alarm "$BUILD_TIMEOUT" podman build -f "$ROOT/deploy/Dockerfile" -t "$IMAGE" "$ROOT" \
            > "$WORK/build.log" 2>&1; then
        tail -40 "$WORK/build.log" >&2
        die "podman build failed"
    fi
    ok "podman build finished"
    BUILT_IMAGE_ID=$(podman image inspect --format '{{.Id}}' "$IMAGE")
fi

# MARK: - Loopback access

step "reach the host's loopback"
if [[ -n $SSH_PORT ]]; then
    ssh -N -i "$SSH_KEY" -p "$SSH_PORT" \
        -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$WORK/known_hosts" \
        -o BatchMode=yes -o ExitOnForwardFailure=yes -o ConnectTimeout=15 \
        -L "127.0.0.1:$PORT:127.0.0.1:$PORT" "$SSH_USER@127.0.0.1" 2> "$WORK/ssh.log" &
    TUNNEL_PID=$!
    sleep 1
    if ! kill -0 "$TUNNEL_PID" 2>/dev/null; then
        tail -3 "$WORK/ssh.log" >&2 || true
        die "the SSH tunnel to the podman machine exited"
    fi
    if command -v nc >/dev/null; then
        # The tunnel's own listener accepts before the container binds the port;
        # the container's readiness is what `wait_health` checks below.
        up=0
        for _ in $(seq 1 20); do
            if nc -z -w 1 127.0.0.1 "$PORT" 2>/dev/null; then
                up=1
                break
            fi
            sleep 0.5
        done
        [[ $up -eq 1 ]] || die "the SSH tunnel never accepted on 127.0.0.1:$PORT"
    fi
    ok "127.0.0.1:$PORT forwards to the machine's 127.0.0.1:$PORT (ssh port $SSH_PORT)"
else
    note "native podman: no machine, curl talks to loopback directly"
fi

TOKEN=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')
IMMICH_KEY=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')
SIZE_A=$(size "$FIXTURES/e2e-a.jpg")
SIZE_B=$(size "$FIXTURES/e2e-b.jpg")
SIZE_R=$(size "$FIXTURES/e2e.raf")
SHA_A=$(sha256 "$FIXTURES/e2e-a.jpg")
SHA_B=$(sha256 "$FIXTURES/e2e-b.jpg")
SHA_R=$(sha256 "$FIXTURES/e2e.raf")
MT_NS=$(($(date +%s) * 1000000000 + 123456789))

# MARK: - Run the DEV host

podman volume create "$VOLUME" >/dev/null
step "run the DEV host (container $CONTAINER, volume $VOLUME)"
start_host "$CONTAINER" "$VOLUME" "$TOKEN"
if ! wait_health 60; then
    podman logs --tail 30 "$CONTAINER" >&2 || true
    die "the container never answered /api/health"
fi
ok "the container answers /api/health"
podman logs "$CONTAINER" 2>&1 | tail -8 | sed 's/^/   log   /'

# MARK: - Health and auth

step "GET /api/health"
_curl "$BASE/api/health"
expect_code 401 "health without a token"
api_get /api/health
expect_code 200 "health with the token"
expect_jq '(.ok == true) and (.api == 2) and (.upload == true) and (.mode == "dev") and (.finalize == true)' \
    "ok, api 2, upload and finalize are advertised, mode is dev"
expect_jq 'has("immich") | not' "no immich field without the hand-off"

# MARK: - v2 upload

step "POST /api/uploads/sessions (3 photos declared, 2 sent)"
cat > "$WORK/manifest.json" <<EOF
{"id":"$SID","date":"$DATE","photos":[
 {"stem":"DSCF0001",
  "jpg":{"name":"DSCF0001.JPG","size":$SIZE_A,"sha256":"$SHA_A","mtime_ns":$MT_NS},
  "raw":{"name":"DSCF0001.RAF","size":$SIZE_R,"sha256":"$SHA_R","mtime_ns":$MT_NS}},
 {"stem":"DSCF0002",
  "jpg":{"name":"DSCF0002.JPG","size":$SIZE_B,"sha256":"$SHA_B","mtime_ns":$MT_NS},
  "raw":{"name":"DSCF0002.RAF","size":$SIZE_R,"sha256":"$SHA_R","mtime_ns":$MT_NS}},
 {"stem":"DSCF0003",
  "jpg":{"name":"DSCF0003.JPG","size":$SIZE_B,"sha256":"$SHA_B","mtime_ns":$MT_NS}}]}
EOF
api_json POST /api/uploads/sessions "$WORK/manifest.json"
expect_code 200 "declare $SID"
expect_jq ".id == \"$SID\" and .status == \"open\" and (.photos | length == 3)" \
    "the declared session is open with 3 photos"

step "PUT one JPG in two chunks, the rest in one go"
HALF=$((SIZE_A / 2))
head -c "$HALF" "$FIXTURES/e2e-a.jpg" > "$WORK/chunk1"
tail -c +$((HALF + 1)) "$FIXTURES/e2e-a.jpg" > "$WORK/chunk2"
api_put "/api/uploads/sessions/$SID/files/DSCF0001.JPG" "$WORK/chunk1" 0
expect_code 200 "first half of DSCF0001.JPG"
expect_jq ".state == \"partial\" and .received == $HALF" \
    "the first chunk is staged (partial, $HALF of $SIZE_A bytes)"
api_put "/api/uploads/sessions/$SID/files/DSCF0001.JPG" "$WORK/chunk2" "$HALF"
expect_code 200 "second half of DSCF0001.JPG at ?offset=$HALF"
expect_jq '.state == "complete"' "the resumed JPG is complete"
api_put "/api/uploads/sessions/$SID/files/DSCF0001.RAF" "$FIXTURES/e2e.raf" 0
expect_code 200 "DSCF0001.RAF in one go"
api_put "/api/uploads/sessions/$SID/files/DSCF0002.JPG" "$FIXTURES/e2e-b.jpg" 0
expect_code 200 "DSCF0002.JPG in one go"
api_put "/api/uploads/sessions/$SID/files/DSCF0002.RAF" "$FIXTURES/e2e.raf" 0
expect_code 200 "DSCF0002.RAF in one go"

step "GET /api/uploads/sessions/{id}"
api_get "/api/uploads/sessions/$SID"
expect_code 200 "upload status"
expect_jq '.photos[0].jpg.state == "complete" and .photos[0].raw.state == "complete" and
          .photos[1].jpg.state == "complete" and .photos[1].raw.state == "complete" and
          .photos[2].jpg.state == "missing"' \
    "four files are complete, the declared DSCF0003.JPG is still missing"

# MARK: - Sessions, detail, preview, original

step "GET /api/sessions and /api/sessions/{id}"
api_get /api/sessions
expect_code 200 "session list"
expect_jq "[.sessions[] | select(.id == \"$SID\")] | length == 1" "the session is listed"
expect_jq "[.sessions[] | select(.id == \"$SID\")][0] | .verified == 4 and .required == 5" \
    "the list reports 4 of 5 declared files verified (§3.1)"
LIST_TOTAL=$(jqr ".sessions[] | select(.id == \"$SID\") | .total")
expect_equal "$LIST_TOTAL" "3" "the listed session has 3 photos"
api_get "/api/sessions/$SID"
expect_code 200 "session detail"
expect_jq ".id == \"$SID\" and .date == \"$DATE\" and .status == \"open\" and (.photos | length == 3)" \
    "detail is the declared session"
expect_jq '([.photos[] | select(.stem == "DSCF0001")][0] | .hasRaw == true and (.original != null)) and
          ([.photos[] | select(.stem == "DSCF0002")][0] | .hasRaw == true and (.original != null)) and
          ([.photos[] | select(.stem == "DSCF0003")][0] | .hasRaw == false and (.original == null))' \
    "the two complete JPGs have an original URL; the missing one has none"
expect_jq '([.photos[] | select(.stem == "DSCF0001")][0] | .jpgState == "complete" and .rawState == "complete") and
          ([.photos[] | select(.stem == "DSCF0003")][0] | .jpgState == "missing" and (has("rawState") | not))' \
    "each declared slot reports its upload state (§3.1)"

step "GET .../photos/{stem}/preview with ETag and 304"
api_get "/api/sessions/$SID/photos/DSCF0001/preview"
expect_code 200 "preview of DSCF0001"
expect_equal "$(header Content-Type)" "image/jpeg" "preview content type"
PREVIEW_ETAG=$(header ETag)
if [[ -n $PREVIEW_ETAG ]]; then
    ok "preview sends an ETag ($PREVIEW_ETAG)"
else
    bad "preview sends no ETag"
fi
expect_equal "$(od -An -tx1 -N2 "$WORK/body" | tr -d ' \n')" "ffd8" "preview body starts like a JPEG"
if [[ -n $PREVIEW_ETAG ]]; then
    api_get_if_none_match "/api/sessions/$SID/photos/DSCF0001/preview" "$PREVIEW_ETAG"
    expect_code 304 "preview with If-None-Match"
    expect_equal "$LAST_SIZE" "0" "the 304 downloaded no body"
fi
api_get "/api/uploads/sessions/$SID"
if jq -e '.previews | index("DSCF0001") != null' "$WORK/body" >/dev/null 2>&1; then
    ok "the rendered preview is reported as cached by the upload status"
else
    bad "the upload status does not report the rendered preview: $(head -c 300 "$WORK/body")"
fi

step "GET .../photos/{stem}/original"
api_get "/api/sessions/$SID/photos/DSCF0001/original"
expect_code 200 "original of DSCF0001"
if cmp -s "$WORK/body" "$FIXTURES/e2e-a.jpg"; then
    ok "the original is byte-for-byte the uploaded JPG"
else
    bad "the original does not match the uploaded bytes"
fi
if [[ -n $(header ETag) ]]; then ok "the original sends an ETag"; else bad "the original has no ETag"; fi

step "the data root after the upload"
show_devroot "$CONTAINER"

# MARK: - SSE and changes

step "GET /api/events (SSE) while POST .../changes keeps one and rejects one"
curl -sS -N --max-time 40 -H "Authorization: Bearer $TOKEN" "$BASE/api/events" \
    > "$WORK/sse.txt" 2>/dev/null &
SSE_PID=$!
sleep 1
NOW_MS=$(($(date +%s) * 1000))
cat > "$WORK/changes.json" <<EOF
{"changes":[{"stem":"DSCF0001","field":"decision","value":"keep","at":$NOW_MS},
            {"stem":"DSCF0002","field":"decision","value":"reject","at":$NOW_MS},
            {"stem":"DSCF0003","field":"decision","value":"keep","at":$NOW_MS}]}
EOF
api_json POST "/api/sessions/$SID/changes" "$WORK/changes.json"
expect_code 200 "apply the three decisions"
expect_jq '([.photos[] | select(.stem == "DSCF0001")][0].decision == "keep") and
          ([.photos[] | select(.stem == "DSCF0002")][0].decision == "reject") and
          ([.photos[] | select(.stem == "DSCF0003")][0].decision == "keep")' \
    "the response carries the authoritative decisions"
wait_for 10 "$WORK/sse.txt" "event: session_updated" "SSE delivered session_updated"
wait_for 10 "$WORK/sse.txt" "$SID" "the SSE event names the session"
api_get /api/sessions
expect_jq "[.sessions[] | select(.id == \"$SID\")][0] | .verified == 4 and .required == 4" \
    "a rejected photo's RAW is not required (4 of the 4 required files verified)"

# MARK: - Finalize while a file is still missing

step "POST .../finalize while DSCF0003.JPG is still missing"
printf '{"confirm": true}' > "$WORK/finalize.json"
api_json POST "/api/sessions/$SID/finalize" "$WORK/finalize.json"
expect_code 409 "finalize with a declared file still arriving"
if jq -r .error "$WORK/body" 2>/dev/null | grep -qi 'still arriving'; then
    ok "the 409 says a file is still arriving"
else
    bad "the 409 does not mention the arriving file: $(head -c 200 "$WORK/body")"
fi
api_get "/api/uploads/sessions/$SID"
expect_jq '.status == "open"' "the refusal reopened the session (still open, writes accepted)"

step "send the last file, then finalize"
api_put "/api/uploads/sessions/$SID/files/DSCF0003.JPG" "$FIXTURES/e2e-b.jpg" 0
expect_code 200 "DSCF0003.JPG in one go"
api_json POST "/api/sessions/$SID/finalize" "$WORK/finalize.json"
expect_code 200 "finalize"
expect_jq ".id == \"$SID\" and .status == \"finalized\" and .keep == 2 and .reject == 1" \
    "the summary is finalized with 2 keepers and 1 reject"
wait_for 10 "$WORK/sse.txt" "event: session_finalized" "SSE delivered session_finalized"
kill "$SSE_PID" 2>/dev/null || true
wait "$SSE_PID" 2>/dev/null || true
SSE_PID=""

step "the finalized session is gone from the API"
api_get /api/sessions
expect_code 200 "session list after finalize"
expect_jq "[.sessions[] | select(.id == \"$SID\")] | length == 0" "the session left the list"
api_get "/api/sessions/$SID"
expect_code 410 "session detail after finalize"
api_get "/api/uploads/sessions/$SID"
expect_code 410 "upload status after finalize"

# MARK: - What landed on disk

step "archive/ and trash/ inside the container"
show_devroot "$CONTAINER"
for path in "archive/$SID/DSCF0001.JPG" "archive/$SID/DSCF0001.RAF" "archive/$SID/DSCF0003.JPG" \
    "trash/$SID/DSCF0002.JPG" "trash/$SID/DSCF0002.RAF" ".photocull/state.db"; do
    if podman exec "$CONTAINER" test -f "$DEVROOT/$path"; then
        ok "inside the container: $path"
    else
        bad "inside the container: $path is missing"
    fi
done
if podman exec "$CONTAINER" sh -c "test ! -e $DEVROOT/inbox/$SID"; then
    ok "the inbox folder is gone"
else
    bad "the inbox folder still exists"
fi

podman rm -f "$CONTAINER" >/dev/null 2>&1 || true
podman volume rm -f "$VOLUME" >/dev/null 2>&1 || true

# MARK: - Immich hand-off

step "second container: Immich hand-off against a loopback stub"
TOKEN2=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')
KEY2=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')
podman volume create "$VOLUME2" >/dev/null
start_host "$CONTAINER2" "$VOLUME2" "$TOKEN2" "http://127.0.0.1:$IMMICH_PORT" "$KEY2"
TOKEN=$TOKEN2
if ! wait_health 60; then
    podman logs --tail 30 "$CONTAINER2" >&2 || true
    die "the Immich container never answered /api/health"
fi
ok "the Immich container answers /api/health"

podman exec -i "$CONTAINER2" sh -c 'cat > /tmp/immich-stub.pl' <<'PERL'
use strict;
use warnings;
use IO::Socket::INET;

my $port = shift @ARGV;
my $logfile = shift @ARGV;
open(my $log, '>>', $logfile) or die "log: $!";
$log->autoflush(1);
my $server = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => $port,
                                   Proto => 'tcp', Listen => 16, ReuseAddr => 1)
    or die "listen on $port: $!";
print $log "listening on 127.0.0.1:$port\n";
while (my $client = $server->accept) {
    $client->autoflush(1);
    my ($method, $path, $length, $key) = ('', '', 0, 'no');
    while (my $line = <$client>) {
        last if $line =~ /^\r?\n$/;
        if ($line =~ /^([A-Z]+) (\S+) /) { ($method, $path) = ($1, $2); }
        if ($line =~ /^content-length:\s*(\d+)/i) { $length = $1; }
        if ($line =~ /^x-api-key:\s*\S/i) { $key = 'yes'; }
    }
    my $read = 0;
    while ($read < $length) {
        my $got = read($client, my $chunk, $length - $read);
        last unless defined $got && $got > 0;
        $read += $got;
    }
    print $log "$method $path bytes=$read key=$key\n" if $method ne '';
    # Slow enough for the API to be seen showing `pending` before `done`.
    select(undef, undef, undef, 1.0);
    my $body = '{"status":"created","id":"e2e-asset"}';
    print $client "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
        . 'Content-Length: ' . length($body) . "\r\nConnection: close\r\n\r\n" . $body;
    close $client;
}
PERL
podman exec -d "$CONTAINER2" perl /tmp/immich-stub.pl "$IMMICH_PORT" /tmp/immich-stub.log \
    || die "could not start the Immich stub in the container"
stub_up=0
for _ in $(seq 1 50); do
    if podman exec "$CONTAINER2" perl -MIO::Socket::INET -e \
        'exit(IO::Socket::INET->new(PeerAddr => "127.0.0.1", PeerPort => $ARGV[0], Proto => "tcp") ? 0 : 1)' \
        "$IMMICH_PORT" 2>/dev/null; then
        stub_up=1
        break
    fi
    sleep 0.2
done
if [[ $stub_up -eq 1 ]]; then
    ok "the Immich stub answers on the container's 127.0.0.1:$IMMICH_PORT"
else
    die "the Immich stub never came up"
fi

api_get /api/health
expect_jq '(.immich.pending == 0) and (.immich.failed == 0)' "health reports an empty Immich queue"

cat > "$WORK/manifest2.json" <<EOF
{"id":"$SID2","date":"$DATE2","photos":[
 {"stem":"DSCF0001",
  "jpg":{"name":"DSCF0001.JPG","size":$SIZE_A,"sha256":"$SHA_A","mtime_ns":$MT_NS},
  "raw":{"name":"DSCF0001.RAF","size":$SIZE_R,"sha256":"$SHA_R","mtime_ns":$MT_NS}}]}
EOF
api_json POST /api/uploads/sessions "$WORK/manifest2.json"
expect_code 200 "declare $SID2"
api_put "/api/uploads/sessions/$SID2/files/DSCF0001.JPG" "$FIXTURES/e2e-a.jpg" 0
expect_code 200 "upload the keeper's JPG"
api_put "/api/uploads/sessions/$SID2/files/DSCF0001.RAF" "$FIXTURES/e2e.raf" 0
expect_code 200 "upload the keeper's RAW"
NOW_MS=$(($(date +%s) * 1000))
printf '{"changes":[{"stem":"DSCF0001","field":"decision","value":"keep","at":%s}]}' "$NOW_MS" \
    > "$WORK/changes2.json"
api_json POST "/api/sessions/$SID2/changes" "$WORK/changes2.json"
expect_code 200 "keep the photo"
api_json POST "/api/sessions/$SID2/finalize" "$WORK/finalize.json"
expect_code 200 "finalize with the hand-off configured"
expect_jq '.status == "finalized" and .keep == 1' "the summary is finalized with 1 keeper"

api_get /api/immich/status
expect_code 200 "Immich queue status"
expect_jq '.pending + .done == 2' "both archived files are in the queue ($(jqr '.pending') pending, $(jqr '.done') done)"
# The Immich worker polls its queue, so fresh rows can wait up to a minute.
i=0
while [[ $i -lt 450 ]]; do
    api_get /api/immich/status
    if jq -e '(.done == 2) and (.pending == 0) and (.failed == 0)' "$WORK/body" >/dev/null 2>&1; then break; fi
    sleep 0.2
    i=$((i + 1))
done
expect_jq '(.done == 2) and (.pending == 0) and (.failed == 0) and (.items | length == 0)' \
    "the uploader drained both rows (done 2, nothing failed)"
api_json POST /api/immich/retry "$WORK/finalize.json"
expect_code 200 "immich retry with nothing failed"
expect_jq '.requeued == 0' "nothing was requeued"
api_get /api/health
expect_jq '(.immich.pending == 0) and (.immich.failed == 0)' "health reports the drained queue"

STUB_LOG=$(podman exec "$CONTAINER2" cat /tmp/immich-stub.log 2>/dev/null || true)
printf '%s\n' "$STUB_LOG" | sed 's/^/   stub  /'
UPLOADS=$(printf '%s\n' "$STUB_LOG" | grep -c '^POST /api/assets' || true)
expect_equal "$UPLOADS" "2" "the stub received both uploads"
KEYED=$(printf '%s\n' "$STUB_LOG" | grep -c '^POST /api/assets .* key=yes$' || true)
expect_equal "$KEYED" "2" "both uploads carried the x-api-key header"
if podman exec "$CONTAINER2" test -f "$DEVROOT/archive/$SID2/DSCF0001.JPG" &&
    podman exec "$CONTAINER2" test -f "$DEVROOT/archive/$SID2/DSCF0001.RAF"; then
    ok "the keeper is archived as its JPG and its RAW"
else
    bad "the archived keeper's files are missing"
fi

podman rm -f "$CONTAINER2" >/dev/null 2>&1 || true
podman volume rm -f "$VOLUME2" >/dev/null 2>&1 || true

# MARK: - Result

step "result"
if [[ $FAILURES -eq 0 ]]; then
    printf '   PASS: %d checks, no failures\n' "$CHECKS"
else
    printf '   FAILED: %d of %d checks failed\n' "$FAILURES" "$CHECKS"
    exit 1
fi
