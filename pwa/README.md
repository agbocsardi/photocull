# Picnick remote (PWA)

The phone side of **Cull from phone**. Plain HTML/CSS/ES modules: no build step,
no npm, no CDN, works offline once installed. The Mac host serves this directory
at `/` next to the `/api` routes described in
[`docs/REMOTE-CULL.md`](../docs/REMOTE-CULL.md). It never deletes or moves a
file itself; its one destructive request is asking a home server to run its own
Finalize (below). On the Mac's embedded host it never finalizes anything.

## Files

| file | role |
| --- | --- |
| `index.html` | app shell: pairing, session list, culling views, crop/tilt editor |
| `app.js` | router, local session state, gestures, keyboard, polling, crop/tilt editor |
| `crop.js` | pure crop/tilt geometry: cover scale, normalization, crop handles, frame layout |
| `api.js` | `/api` client (Bearer token, `ApiError` with the HTTP status, the raw `/api/events` stream request) |
| `events.js` | live updates: reads `GET /api/events` with `fetch` (SSE frames), backs off, pauses while hidden |
| `store.js` | IndexedDB: the token (`meta`) and the change outbox (`outbox`) |
| `sync.js` | outbox flusher: batches, 409/network backoff, returned body |
| `sw.js` | app shell (cache-first), `/api` JSON (network-only), previews (cache-first, 400 entries) |
| `manifest.webmanifest`, `icons/` | installability |
| `styles.css` | paper and spruce in the library, neutral surrounds during review |

## Checking the aperture

On the pairing and sessions screens, activate the aperture with a tap, Enter or Space. The bird should appear by the bilberry and tuck away on the next activation. With reduced motion the same two states appear immediately. Check that the pairing field and filters keep their values and that the review stage never shows either drawing. The native welcome screen also supports Option-Command-B.

## Pairing

Open the link Picnick shows on the Mac (`https://<host>/#token=<token>`). On
first load the token is read from the fragment, stored in IndexedDB and stripped
from the address bar with `history.replaceState`. A 401 anywhere clears it and
returns to the pairing screen.

The token is also handed to the service worker (`postMessage`), which needs it
because `<img>` cannot send an `Authorization` header: the worker re-issues
preview requests with the header and caches the result. That is only the fast
path: when the page is not controlled by a worker yet (hard reload, slow first
claim, workers disabled) the page fetches the same bytes with `fetch()` and
shows them from an object URL, retrying once on error.

## Culling behaviour

- `z` / Keep button = keep, `x` / Reject button = reject, the same action again
  = back to undecided (as on the Mac).
- Swipe right = keep, swipe left = reject, swipe up/down = browse. Arrow keys
  (and `j`/`k`) browse, `r` rotates a quarter turn clockwise, `c` opens the crop
  and tilt editor, `f` toggles the all/undecided filter, `Esc` leaves the session.
- After keep/reject the next photo opens automatically. Undecided counts as a
  keeper, so the only "safe" default is to leave photos alone.
- All / Undecided filter; the filtered list keeps its own `n/total`. If the
  photo on screen is decided on the Mac while the undecided filter is on, the
  cursor moves to the next undecided photo at the same position.
- A session whose status is `recovering` (an interrupted Finalize the host must
  repair) is listed and readable but read-only: a notice says why and Keep /
  Reject / Rotate / Crop / Finalize stay disabled, so nothing is queued into a
  `409` the host would refuse forever. A live `status` change is adopted by the
  poll, not just a new `rev`.
- Next 3 and previous 1 previews are preloaded via `Image`/`decode()`.
- The foot of the stage carries the current photo's EXIF summary
  (`FUJIFILM X-T5 · 23mm · f/1.4 · 1/250s · ISO 640`), built from the optional
  `exif` the host derives per photo and leaving out whatever it lacks. It is a
  single dim line outside the layout, hidden while cropping, so it never takes
  screen from the photo.
- A session row whose files are still arriving shows `↑ verified/required` next
  to its status, because a session is cullable before its uploads finish.

## Live updates

The culling view polls `GET /api/sessions/{id}` every 5 s. On top of that the
page subscribes to `GET /api/events` so a decision made on the Mac shows up in
about a second: native `EventSource` cannot send the bearer header, so
`events.js` opens the stream with `fetch()` and reads the SSE frames itself.
Each `session_updated` / `upload_progress` / `session_finalized` refetches what
is on screen, coalesced into one refresh per 150 ms; a finalize of the open
session closes it at once. The bus has no replay, so the stream may drop
without loss: the poll keeps running as the fallback, the stream backs off from
2 s to 30 s while it is disconnected, catches up with one refresh when it
returns, and closes while the tab is hidden (`visibilitychange` refreshes and
reconnects).

## Crop and tilt

The phone edits the same `crop`/`tilt` fields the Mac does (REMOTE-CULL §2/§3),
with the same rules: tilt lands on the Mac's 0.25° grid clamped to ±45° and
clears below 0.05°, a crop is clamped into the frame with a 0.02 minimum side
and clears when it is full-frame within 0.5%.

- **Crop button** (in the navigation row, `c`): opens the editor on a photo whose
  preview has loaded. The button carries an amber accent when the photo already
  has a crop or a tilt, and the editor shows the full turned-and-tilted frame.
- **Gestures are off while cropping**: swipes never keep, reject or browse, so a
  drag always means "move the crop". The eight handles (four corners, four
  edges) have a ≥ 24 px touch radius; dragging inside the region moves it.
- **Aspect ratio**: Free, Orig, 1:1, 4:3, 3:2, 16:9. Presets are geometric (as
  seen on screen) and are applied around the crop's centre; a handle drag keeps
  the preset locked.
- **Tilt slider**: −45…+45 in 0.25° steps with a live `+0.00°` readout and a `0°`
  reset. The preview uses the same cover scale as the Mac's live tilt
  (`ImageCore.coverScale`), so the framed area never shows an empty corner.
- **Reset** (full frame, 0°), **Cancel** (`Esc`, throws the draft away) and
  **Apply** (`Enter`) . Apply normalizes first and commits *only the fields that
  changed*, each through the outbox with its own stamp: straightening a photo
  does not stamp its crop, and cropping does not stamp its tilt.
- Browsing shows what Finalize will render: quarter turns, then tilt
  (rotate-to-fill), then the crop, clipped to the saved region.
- Keyboard while cropping: `Esc` cancel, `Enter` apply, `c` toggle, `r` reset,
  `t`/`0` zero the tilt.

`crop.js` holds the geometry in one place so the editor overlay, the display
transform and the outbox comparisons can never drift apart; it matches
`image-core`'s `cover_scale`/`crop_rect` and the Mac's `CropOverlay`/
`AppState.commitCrop` rules.

## Server Finalize (home server only)

`photocull-serve` answers `GET /api/health` with `"finalize": true`; the Mac's
embedded API does not, and there the button never appears. On a home server the
culling view's filter row carries **Finalize…** (amber). It opens a sheet with
the session's keep / reject / undecided counts as this device shows them and
what will happen: keepers to the server's archive, rejects to its trash folder
(emptied after `--trash-retention-days`), the session leaves the inbox, and it
cannot be undone from the app. With undecided photos the confirm button stays
disabled (the server would refuse with 409 anyway).

Tapping **Finalize** first flushes the offline queue (`Sync.settle`) and refuses
if any change for that date is still pending. Then it re-reads the session from
the server and compares its keep / reject / undecided counts with the ones the
sheet showed: if another device changed a decision, or the server refused one of
this device's changes while it flushed, the sheet shows the new counts, says they
changed, and needs a fresh tap. Only then does it POST `{"confirm": true}` to
`/api/sessions/{id}/finalize` (REMOTE-CULL §8). So the server finalizes what
the sheet showed *as the server holds it*; decisions the Mac has made but not yet
uploaded are invisible to the phone and the server alike. The buttons are
disabled while it runs (no double submit) and the culling view behind the sheet
is `inert`, so keys and taps cannot reach Keep / Reject. `Esc` cancels; focus
starts on Cancel, and `Enter` / `Space` only press the focused sheet button.
Success shows the server's summary and closes the session. A refusal (409
undecided / still arriving / collision / locked, 404, 400) shows the server's
`error` text, and a 409 re-reads the session so the counts match the server.
A 500 reads "Finalize failed on the server" and keeps Finalize disabled: a move
may have failed halfway and left a recovery record (see `docs/DEVELOPMENT.md`),
so check the server log first. With no answer at all the outcome is unknown —
reopen the session to check (if it went through, it is gone).

## Offline-first

Every change is applied locally first, then written to the outbox as
`{date, stem, field, value, at}` (coalesced per stem+field, `at` strictly
increasing so a clear can beat an older set; `date` holds the session **id**,
which the flusher migrates a legacy date-keyed record onto). The flusher POSTs
per-session batches to `/api/sessions/{id}/changes`, adopts the returned session
body and drops the sent entries; 409 and network failures back off and retry,
and the queue survives a reload. The pill reads `synced`, `N pending`, `locked`,
`offline`.

`GET /api/sessions/{id}` is polled every 5 s while the tab is visible; a new
`rev` (or a changed `status`) merges the server state, except for any
stem+field that still has a pending outbox entry. A poll never closes or
overwrites an open crop draft: the draft lives beside the stored values until
Apply or Cancel. Outbox values are compared structurally (`crop` is an object),
so a sent crop really leaves the queue.

## Dev

Serve this directory and a mock of `/api` from one origin, for example with a
small script answering the contract from fake data. Because the service worker
caches the shell cache-first, clear the site caches (or bump `SHELL_CACHE` in
`sw.js`) when you change `app.js` and friends. Do not point a dev run at the
real library.

## Known limits

- No offline session list or offline photo browsing: the app shell and previews
  are cached, session JSON is not (it must stay live).
- Display of a saved crop/tilt is a CSS approximation of the render (same
  geometry, browser resampling), not the exported pixels.
- Icons are `purpose: any`; there is no separate maskable icon.
- Pinch-zoom on the photo is not implemented.
