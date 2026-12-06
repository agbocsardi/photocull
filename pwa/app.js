// PhotoCull remote — mobile culling. Contract: docs/REMOTE-CULL.md §3.
//
// Decisions are applied optimistically to local state and queued in IndexedDB
// (see store.js); sync.js flushes the queue and hands back the authoritative
// session body. The PWA never finalizes, deletes or moves anything.

import { Api, ApiError } from './api.js';
import {
  constrainCrop,
  hitHandle,
  layoutFrame,
  normalizeCrop,
  normalizeTilt,
  resizedCrop,
  sameCrop,
} from './crop.js';
import * as store from './store.js';
import { Sync } from './sync.js';

const POLL_MS = 5000;
const SWIPE_NAV = 64; // px of vertical travel to move to the next photo

const state = {
  token: null,
  api: null,
  sync: null,
  hostName: '',
  view: 'boot',
  serial: 0,
  fetchSeq: 0, // bumped at every session request start (poll, POST, open)
  appliedSeq: 0, // highest fetchSeq whose body was applied

  sessions: [],
  date: null,
  session: null, // { date, rev, photos: [{ stem, hasRaw, preview, decision, rotation }] }
  stem: null,
  filter: 'all',

  pending: new Map(), // "STEM|field" -> value, for the open session
  lastAt: new Map(), // store key -> highest `at` used (keeps stamps monotonic)
  syncStatus: { pending: 0, offline: false, limited: false },

  cropMode: false,
  draft: null, // { stem, crop, tilt, aspect } while crop mode is open
  layout: null, // crop.js layoutFrame of the photo on screen, in CSS px

  pollTimer: 0,
  polling: false,
  pushedCull: false,
  unreachable: false,
};

const el = {};
const views = {};
const preloads = new Map();
const cropDrag = { active: false, id: 0, handle: 'none', x0: 0, y0: 0, start: null };

// ---------------------------------------------------------------- bootstrap

init();

async function init() {
  cacheElements();
  wireEvents();

  // Strip the pairing fragment before the (possibly slow) worker registration,
  // so the token never lingers in the address bar.
  const fromHash = takeTokenFromHash();
  const token = fromHash || (await store.getToken());
  if (fromHash) await store.setToken(fromHash);

  await registerServiceWorker();

  if (token) {
    startWithToken(token);
  } else {
    showPairing();
    return;
  }

  render();
}

function cacheElements() {
  const ids = [
    'view-pair', 'view-sessions', 'view-cull',
    'pair-title', 'pair-body',
    'host-name', 'list-sync', 'refresh', 'session-scroll', 'session-list',
    'session-empty', 'list-error', 'list-error-text', 'list-error-retry', 'unpair',
    'back', 'cull-date', 'cull-pos', 'cull-stem', 'cull-raw', 'cull-badge', 'sync-pill',
    'stage', 'frame', 'viewport', 'canvas', 'stage-img', 'stage-msg', 'hint-left', 'hint-right',
    'crop-layer', 'crop-svg', 'crop-mask', 'crop-thirds', 'crop-border', 'crop-handles',
    'cull-controls', 'crop-controls', 'crop-reset', 'crop-cancel', 'crop-apply',
    'tilt-range', 'tilt-readout', 'tilt-zero',
    'btn-keep', 'btn-reject', 'btn-prev', 'btn-next', 'btn-rotate', 'btn-crop', 'toast',
  ];
  for (const id of ids) el[toCamel(id)] = document.getElementById(id);
  views.pair = el.viewPair;
  views.sessions = el.viewSessions;
  views.cull = el.viewCull;
}

function toCamel(id) {
  return id.replace(/-([a-z])/g, (_, c) => c.toUpperCase());
}

function wireEvents() {
  addEventListener('popstate', () => {
    state.pushedCull = false;
    render();
  });

  el.back.addEventListener('click', goBack);
  el.btnKeep.addEventListener('click', () => decide('keep'));
  el.btnReject.addEventListener('click', () => decide('reject'));
  el.btnPrev.addEventListener('click', () => step(-1));
  el.btnNext.addEventListener('click', () => step(1));
  el.btnRotate.addEventListener('click', () => rotate());
  el.btnCrop.addEventListener('click', () => toggleCropMode());

  el.cropReset.addEventListener('click', resetDraft);
  el.cropCancel.addEventListener('click', () => exitCropMode({ apply: false }));
  el.cropApply.addEventListener('click', () => exitCropMode({ apply: true }));
  el.tiltZero.addEventListener('click', () => setDraftTilt(0));
  el.tiltRange.addEventListener('input', () => setDraftTilt(Number(el.tiltRange.value)));

  for (const btn of document.querySelectorAll('.ratio-btn')) {
    btn.addEventListener('click', () => setDraftAspect(btn.dataset.ratio));
  }

  for (const btn of document.querySelectorAll('.filter-btn')) {
    btn.addEventListener('click', () => setFilter(btn.dataset.filter));
  }

  el.refresh.addEventListener('click', () => loadSessions());
  el.listErrorRetry.addEventListener('click', () => loadSessions());
  el.unpair.addEventListener('click', unpair);

  wireStageGestures();
  wireCropGestures();
  addEventListener('keydown', onKeyDown);
  addEventListener('resize', fitStage);
  addEventListener('orientationchange', () => setTimeout(fitStage, 120));
  if ('ResizeObserver' in window) new ResizeObserver(() => fitStage()).observe(el.stage);

  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible') {
      if (state.view === 'cull') {
        pollOnce();
        startPoll();
      } else if (state.view === 'sessions') {
        loadSessions({ silent: true });
      }
      state.sync?.kick();
    } else {
      stopPoll();
    }
  });
}

// ------------------------------------------------------------- pairing/token

function takeTokenFromHash() {
  const match = location.hash.match(/^#token=(.+)$/);
  if (!match) return null;
  let token = match[1];
  try {
    token = decodeURIComponent(token);
  } catch {
    /* keep raw */
  }
  const url = location.pathname + location.search;
  history.replaceState(null, '', url || '/');
  return token.trim() || null;
}

async function startWithToken(token) {
  state.token = token;
  state.api = new Api(token);
  state.sync = new Sync({
    api: state.api,
    seq: () => ++state.fetchSeq,
    onStatus: setSyncStatus,
    onSession: adoptFromSync,
    onAuthError: () => unpair({ revoked: true }),
    onDropped: (info) => {
      dropPendingKeys(info.removed);
      toast(`Couldn’t sync ${info.count} change${info.count === 1 ? '' : 's'} (${info.message})`);
      if (state.view === 'cull' && state.date === info.date) pollOnce();
    },
  });
  postTokenToWorker(token);
  await state.sync.refresh();

  try {
    const health = await state.api.health();
    state.hostName = (health && health.name) || '';
    el.hostName.textContent = state.hostName;
    el.hostName.title = state.hostName;
  } catch (err) {
    if (err instanceof ApiError && err.status === 401) return unpair({ revoked: true });
    /* unreachable host: the session list shows the error */
  }
}

async function unpair({ revoked = false } = {}) {
  stopPoll();
  closeCropEditor();
  state.token = null;
  state.api = null;
  state.session = null;
  state.stem = null;
  state.sessions = [];
  state.date = null;
  try {
    await store.clearToken();
  } catch {
    /* ignore */
  }
  postTokenToWorker(null);
  showPairing({ revoked });
}

function showPairing({ revoked = false } = {}) {
  state.view = 'pair';
  stopPoll();
  setView('pair');
  el.pairTitle.textContent = revoked ? 'Pairing expired' : 'Open the pairing link';
  el.pairBody.textContent = revoked
    ? 'This device is no longer paired. Open the pairing link from PhotoCull on your Mac again.'
    : 'On your Mac, turn on “Cull from phone” in PhotoCull and open the link it shows (or scan its QR code) on this device.';
}

function setView(name) {
  for (const [key, node] of Object.entries(views)) node.hidden = key !== name;
  if (name !== 'cull') {
    stopPoll();
    closeCropEditor();
  }
}

// ------------------------------------------------------------------ routing

function currentRoute() {
  const match = location.hash.match(/^#\/s\/(.+)$/);
  if (match) {
    let date = match[1];
    try {
      date = decodeURIComponent(date);
    } catch {
      /* keep raw */
    }
    return { view: 'cull', date };
  }
  return { view: 'sessions' };
}

function go(hash, view) {
  if (location.hash !== hash) history.pushState({ v: view }, '', hash);
  if (view === 'cull') state.pushedCull = true;
  return render();
}

function goBack() {
  if (state.pushedCull) {
    state.pushedCull = false;
    history.back();
    return;
  }
  go('#/', 'sessions');
}

async function render() {
  if (!state.token) {
    showPairing();
    return;
  }
  const route = currentRoute();
  if (route.view === 'cull') await openSession(route.date);
  else await showSessions();
}

// ------------------------------------------------------------ session list

async function showSessions() {
  state.view = 'sessions';
  state.session = null;
  stopPoll();
  setView('sessions');
  await loadSessions();
}

async function loadSessions({ silent = false } = {}) {
  if (!state.api) return;
  if (!silent) el.listError.hidden = true;
  try {
    const sessions = await state.api.sessions();
    state.sessions = sessions;
    el.listError.hidden = true;
    state.unreachable = false;
    renderSync();
    renderSessions();
  } catch (err) {
    if (err instanceof ApiError && err.status === 401) return unpair({ revoked: true });
    state.unreachable = err instanceof ApiError && err.status === 0;
    renderSync();
    if (silent && state.sessions.length) return;
    el.listError.hidden = false;
    el.listErrorText.textContent =
      err instanceof ApiError && err.status === 0
        ? 'Can’t reach your Mac. Make sure PhotoCull is running and Cull from phone is on.'
        : `Couldn’t load sessions: ${err.message}`;
    renderSessions();
  }
}

function renderSessions() {
  el.sessionList.textContent = '';
  const rows = document.createDocumentFragment();

  for (const session of state.sessions) {
    const total = num(session.total);
    const keep = num(session.keep);
    const reject = num(session.reject);
    const undecided = num(session.undecided);
    const status = typeof session.status === 'string' ? session.status : '';

    const row = document.createElement('button');
    row.type = 'button';
    row.className = 'session';

    const top = document.createElement('div');
    top.className = 's-top';
    const date = document.createElement('span');
    date.className = 's-date';
    date.textContent = session.date;
    const badge = document.createElement('span');
    badge.className = `s-status st-${status.replace(/\s+/g, '-')}`;
    badge.textContent = status || '—';
    top.append(date, badge);

    const bar = document.createElement('div');
    bar.className = 'bar';
    const keepBar = document.createElement('i');
    keepBar.className = 'bar-keep';
    keepBar.style.width = total ? `${(keep / total) * 100}%` : '0%';
    const rejectBar = document.createElement('i');
    rejectBar.className = 'bar-reject';
    rejectBar.style.width = total ? `${(reject / total) * 100}%` : '0%';
    bar.append(keepBar, rejectBar);

    const counts = document.createElement('div');
    counts.className = 's-counts';
    counts.append(
      countSpan('keep', keep),
      countSpan('reject', reject),
      countSpan('undecided', undecided),
    );
    const totalEl = document.createElement('span');
    totalEl.className = 'total mono dim';
    totalEl.textContent = `${undecided}/${total}`;
    counts.append(totalEl);

    row.append(top, bar, counts);
    row.addEventListener('click', () => go(`#/s/${encodeURIComponent(session.date)}`, 'cull'));
    rows.append(row);
  }

  el.sessionList.append(rows);
  el.sessionEmpty.hidden = state.sessions.length > 0;
}

function countSpan(kind, value) {
  const span = document.createElement('span');
  span.className = kind;
  const strong = document.createElement('b');
  strong.textContent = String(value);
  span.append(strong, ` ${kind}`);
  return span;
}

function num(value) {
  const n = Number(value);
  return Number.isFinite(n) ? n : 0;
}

// ------------------------------------------------------------- culling view

async function openSession(date) {
  if (!state.api) return;
  if (state.view === 'cull' && state.date === date && state.session) {
    setView('cull');
    startPoll();
    return;
  }

  const serial = ++state.serial;
  const seq = ++state.fetchSeq;
  state.view = 'cull';
  state.date = date;
  state.session = null;
  state.stem = null;
  state.filter = 'all';
  closeCropEditor();
  setView('cull');
  renderFilters();
  updateTopbar();
  setStageMessage('Loading…');
  el.stageImg.hidden = true;
  el.stageImg.removeAttribute('src');
  el.stageImg.dataset.src = '';
  el.viewport.hidden = true;
  state.layout = null;
  resetFrame();

  await loadPending(date);
  if (serial !== state.serial) return;

  try {
    const body = await state.api.session(date);
    if (serial !== state.serial) return;
    applySession(body, { initial: true, seq });
    startPoll();
  } catch (err) {
    if (serial !== state.serial) return;
    if (err instanceof ApiError && err.status === 401) return unpair({ revoked: true });
    setStageMessage(
      err instanceof ApiError && err.status === 0
        ? 'Can’t reach your Mac. Retrying…'
        : err.message,
    );
    updateTopbar();
    startPoll();
  }
}

async function loadPending(date) {
  const records = (await store.allPending()).filter((rec) => rec.date === date);
  state.pending.clear();
  for (const rec of records) {
    state.pending.set(`${rec.stem}|${rec.field}`, rec.value);
    const previous = state.lastAt.get(rec.key) || 0;
    if (rec.at > previous) state.lastAt.set(rec.key, rec.at);
  }
  state.sync?.refresh();
}

function applySession(body, { initial = false, seq = 0 } = {}) {
  // A body fetched before a newer one was applied must not regress the state.
  if (seq && seq < state.appliedSeq) return;
  if (seq) state.appliedSeq = seq;

  const previousStem = state.stem;
  const previousIndex = state.session
    ? state.session.photos.findIndex((photo) => photo.stem === previousStem)
    : -1;
  const photos = (Array.isArray(body.photos) ? body.photos : []).map((photo) => {
    const stem = photo.stem;
    const pendingDecision = state.pending.get(`${stem}|decision`);
    const pendingRotation = state.pending.get(`${stem}|rotation`);
    // `.has`, not `!== undefined`: a pending clear (crop `null`, tilt `0`) must
    // survive the next poll just like a pending set does.
    const crop = state.pending.has(`${stem}|crop`) ? state.pending.get(`${stem}|crop`) : photo.crop;
    const tilt = state.pending.has(`${stem}|tilt`) ? state.pending.get(`${stem}|tilt`) : photo.tilt;
    return {
      stem,
      hasRaw: !!photo.hasRaw,
      preview: photo.preview,
      decision: pendingDecision !== undefined ? pendingDecision : photo.decision || 'undecided',
      rotation:
        pendingRotation !== undefined
          ? pendingRotation
          : ((Number(photo.rotation) % 4) + 4) % 4 || 0,
      crop: normalizeCrop(crop),
      tilt: normalizeTilt(tilt),
    };
  });

  state.session = { date: body.date || state.date, rev: body.rev, photos };

  if (initial) {
    const last = Number(body.last_index);
    const index = Number.isFinite(last) ? Math.min(Math.max(0, Math.trunc(last)), photos.length - 1) : 0;
    state.stem = photos.length ? photos[index].stem : null;
  } else {
    // The photo may have been decided elsewhere and left the filtered list:
    // walk the cursor to the next one at the same position.
    retargetStem(previousIndex);
  }

  renderCull();
}

/** Keep the cursor on a photo the current filter shows. */
function retargetStem(fromIndex = -1) {
  const list = visiblePhotos();
  if (list.some((photo) => photo.stem === state.stem)) return;
  if (!list.length) {
    state.stem = null;
    return;
  }
  if (state.filter === 'undecided' && fromIndex >= 0) {
    const order = new Map(state.session.photos.map((photo, i) => [photo.stem, i]));
    const at = list.filter((photo) => order.get(photo.stem) < fromIndex).length;
    state.stem = list[Math.min(at, list.length - 1)].stem;
    return;
  }
  state.stem = list[0].stem;
}

function visiblePhotos() {
  const photos = state.session ? state.session.photos : [];
  return state.filter === 'undecided'
    ? photos.filter((photo) => photo.decision === 'undecided')
    : photos;
}

function currentPhoto() {
  const list = visiblePhotos();
  return list.find((photo) => photo.stem === state.stem) || null;
}

function renderCull() {
  retargetStem();
  // A poll may have replaced the session under an open draft (a stem gone, a
  // date swapped): the draft only lives for the photo it was opened on.
  if (state.cropMode && (!state.draft || state.draft.stem !== state.stem)) {
    exitCropMode({ apply: false });
  }
  updateTopbar();
  renderPhoto();
}

function updateTopbar() {
  const list = visiblePhotos();
  const index = list.findIndex((photo) => photo.stem === state.stem);
  const photo = index >= 0 ? list[index] : null;

  el.cullDate.textContent = state.date || '—';
  el.cullPos.textContent = `${photo ? index + 1 : 0}/${list.length}`;
  el.cullStem.textContent = photo ? photo.stem : state.session ? '—' : '';
  el.cullRaw.hidden = !(photo && photo.hasRaw);

  const decision = photo ? photo.decision : 'undecided';
  el.cullBadge.textContent = decision.toUpperCase();
  el.cullBadge.className = `badge ${decision}`;

  el.btnKeep.classList.toggle('active', decision === 'keep');
  el.btnReject.classList.toggle('active', decision === 'reject');
  const locked = state.cropMode; // the crop editor owns the photo until Apply/Cancel
  el.btnPrev.disabled = !photo || index <= 0 || locked;
  el.btnNext.disabled = !photo || index >= list.length - 1 || locked;
  el.btnRotate.disabled = !photo || locked;
  el.btnKeep.disabled = !photo || locked;
  el.btnReject.disabled = !photo || locked;
  el.btnCrop.disabled = !photo || !previewReady();
  el.btnCrop.classList.toggle('edited', Boolean(photo && (photo.crop || Math.abs(photo.tilt) > 0)));
  el.btnCrop.title = photo && (photo.crop || Math.abs(photo.tilt) > 0)
    ? 'Crop and tilt (edited)'
    : 'Crop and tilt';
}

function renderFilters() {
  for (const btn of document.querySelectorAll('.filter-btn')) {
    btn.setAttribute('aria-pressed', String(btn.dataset.filter === state.filter));
  }
}

function setFilter(filter) {
  if (filter === state.filter || state.cropMode) return;
  state.filter = filter === 'undecided' ? 'undecided' : 'all';
  renderFilters();
  const list = visiblePhotos();
  if (!list.some((photo) => photo.stem === state.stem) && list.length) {
    state.stem = list[0].stem;
  }
  renderCull();
}

function setStageMessage(text) {
  const hasText = Boolean(text);
  el.stageMsg.textContent = hasText ? text : '';
  el.stageMsg.classList.toggle('show', hasText);
}

function renderPhoto() {
  const photo = currentPhoto();

  if (!photo) {
    el.stageImg.hidden = true;
    el.stageImg.removeAttribute('src');
    el.stageImg.dataset.src = '';
    el.viewport.hidden = true;
    state.layout = null;
    if (!state.session) setStageMessage('Loading…');
    else if (!state.session.photos.length) setStageMessage('No photos in this session.');
    else setStageMessage('All decided — switch to “All” to review them.');
    return;
  }

  setStageMessage(null);
  const url = photo.preview || '';
  el.stageImg.hidden = false;
  if (el.stageImg.dataset.src !== url) {
    el.viewport.hidden = true;
    state.layout = null;
    el.stageImg.removeAttribute('src');
    el.stageImg.dataset.src = url;
    showPreview(url);
  }
  fitStage();
  preloadAround(visiblePhotos());
}

/**
 * <img> cannot carry the Authorization header, so the worker adds it. When the
 * page is not controlled (hard reload, slow first claim, no worker at all) the
 * same bytes are fetched here with the header and served from an object URL.
 */
function showPreview(url) {
  if (!url) {
    el.stageImg.removeAttribute('src');
    return;
  }
  const cached = cachedObjectUrl(url);
  if (cached) {
    el.stageImg.src = cached;
    return;
  }
  if (navigator.serviceWorker && navigator.serviceWorker.controller) {
    el.stageImg.src = url; // fast path: the worker authorises and caches it
    return;
  }
  fetchPreviewObjectUrl(url);
}

function cachedObjectUrl(url) {
  const entry = preloads.get(url);
  return entry && entry.objectUrl ? entry.objectUrl : null;
}

async function fetchPreviewObjectUrl(url, attempt = 0) {
  if (!state.token || !url) return;
  try {
    const response = await fetch(url, {
      headers: { Authorization: `Bearer ${state.token}` },
      credentials: 'same-origin',
    });
    if (response.status === 401) {
      unpair({ revoked: true });
      return;
    }
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const objectUrl = URL.createObjectURL(await response.blob());
    rememberObjectUrl(url, objectUrl);
    if (el.stageImg.dataset.src === url) el.stageImg.src = objectUrl;
  } catch {
    if (attempt < 1) return fetchPreviewObjectUrl(url, attempt + 1);
    if (el.stageImg.dataset.src === url) setStageMessage('Preview unavailable.');
  }
}

function rememberObjectUrl(url, objectUrl) {
  const entry = preloads.get(url) || {};
  if (entry.objectUrl) URL.revokeObjectURL(entry.objectUrl);
  preloads.set(url, { ...entry, objectUrl });
  trimPreloads();
}

/** The preload map is the cap for both preloaded images and page-fetched blobs. */
function trimPreloads() {
  while (preloads.size > 12) {
    const url = preloads.keys().next().value;
    const entry = preloads.get(url);
    if (url === el.stageImg.dataset.src && preloads.size > 1) {
      // Never revoke the photo on screen; drop the next oldest instead.
      preloads.delete(url);
      preloads.set(url, entry);
      continue;
    }
    preloads.delete(url);
    if (entry.objectUrl) URL.revokeObjectURL(entry.objectUrl);
  }
}

/**
 * Fit the photo into the stage: quarter turns, then tilt (rotate-to-fill), then
 * the saved crop — the same order image-core renders (docs/IMAGE-PIPELINE §4).
 * In crop mode the whole frame is fitted with padding so the handles are
 * reachable, and the draft is what gets drawn.
 */
function fitStage() {
  const img = el.stageImg;
  const photo = currentPhoto();
  if (!img || !photo || img.hidden || !img.naturalWidth || !img.naturalHeight) {
    state.layout = null;
    return;
  }
  const W = el.stage.clientWidth;
  const H = el.stage.clientHeight;
  if (!W || !H) {
    state.layout = null;
    return;
  }

  const draft = state.cropMode ? state.draft : null;
  const pad = draft ? cropPadding(W, H) : 0;
  const layout = layoutFrame({
    naturalWidth: img.naturalWidth,
    naturalHeight: img.naturalHeight,
    rotation: Number(photo.rotation) || 0,
    tilt: draft ? draft.tilt : photo.tilt || 0,
    crop: draft ? null : photo.crop || null,
    availWidth: Math.max(1, W - pad * 2),
    availHeight: Math.max(1, H - pad * 2),
  });
  state.layout = layout;

  el.viewport.hidden = false;
  el.viewport.style.width = `${layout.viewWidth}px`;
  el.viewport.style.height = `${layout.viewHeight}px`;
  el.canvas.style.width = `${layout.canvasWidth}px`;
  el.canvas.style.height = `${layout.canvasHeight}px`;
  el.canvas.style.left = `${layout.offsetX}px`;
  el.canvas.style.top = `${layout.offsetY}px`;
  img.style.width = `${layout.imageWidth}px`;
  img.style.height = `${layout.imageHeight}px`;
  // Position explicitly instead of `inset:0; margin:auto`: for odd quarter turns
  // of landscape sources the unturned box is wider than the turned canvas, and
  // CSS over-constrained auto margins pin the left edge instead of centring.
  img.style.left = `${(layout.canvasWidth - layout.imageWidth) / 2}px`;
  img.style.top = `${(layout.canvasHeight - layout.imageHeight) / 2}px`;
  // Quarter turn and tilt add up, and the uniform cover scale commutes with
  // both, so one rotate() around the frame centre is the whole transform.
  img.style.transform = `rotate(${layout.angle}deg) scale(${layout.cover})`;

  renderCropLayer();
}

/** Breathing room around the frame in crop mode, so edge handles are grabbable. */
function cropPadding(width, height) {
  return Math.max(16, Math.min(36, Math.round(Math.min(width, height) * 0.06)));
}

// -------------------------------------------------------------- crop mode

function previewReady() {
  const img = el.stageImg;
  const photo = currentPhoto();
  if (!img || !photo || img.hidden || !img.naturalWidth || !img.naturalHeight) return false;
  // The bytes on screen must be this photo's, not the previous one's.
  return img.dataset.src === (photo.preview || '');
}

function toggleCropMode() {
  if (state.cropMode) exitCropMode({ apply: false });
  else enterCropMode();
}

function enterCropMode() {
  const photo = currentPhoto();
  if (!photo || state.cropMode || !previewReady()) return;
  state.cropMode = true;
  state.draft = {
    stem: photo.stem,
    crop: photo.crop ? { ...photo.crop } : { x: 0, y: 0, w: 1, h: 1 },
    tilt: photo.tilt || 0,
    aspect: 'free',
  };
  el.cullControls.hidden = true;
  el.cropControls.hidden = false;
  el.cropLayer.hidden = false;
  el.tiltRange.value = String(state.draft.tilt);
  renderTiltReadout();
  renderRatios();
  updateTopbar();
  // The toolbar swap changes the stage's height; refit once it has laid out.
  fitStage();
  requestAnimationFrame(() => fitStage());
}

/**
 * Leave crop mode. `apply` commits only the fields that really changed, each
 * with its own stamp, so straightening a photo never stamps its crop (or the
 * other way round).
 */
function exitCropMode({ apply = false } = {}) {
  if (!state.cropMode) return;
  const draft = state.draft;
  const photo = currentPhoto();
  closeCropEditor();

  if (apply && draft && photo && draft.stem === photo.stem) {
    const crop = normalizeCrop(draft.crop);
    const tilt = normalizeTilt(draft.tilt);
    const cropChanged = !sameCrop(crop, photo.crop);
    const tiltChanged = Math.abs(tilt - (photo.tilt || 0)) > 1e-9;
    photo.crop = crop;
    photo.tilt = tilt;
    if (cropChanged) commit(photo.stem, 'crop', crop);
    if (tiltChanged) commit(photo.stem, 'tilt', tilt);
  }

  renderCull();
}

/** Close the editor and drop the draft: session change, unpair, navigation. */
function closeCropEditor() {
  state.cropMode = false;
  state.draft = null;
  cropDrag.active = false;
  cropDrag.handle = 'none';
  cropDrag.start = null;
  if (el.cullControls) el.cullControls.hidden = false;
  if (el.cropControls) el.cropControls.hidden = true;
  if (el.cropLayer) el.cropLayer.hidden = true;
}

/** Reset the draft to the full frame at 0° (Cancel throws the draft away). */
function resetDraft() {
  if (!state.draft) return;
  state.draft.crop = { x: 0, y: 0, w: 1, h: 1 };
  state.draft.tilt = 0;
  state.draft.aspect = 'free';
  el.tiltRange.value = '0';
  renderTiltReadout();
  renderRatios();
  fitStage();
}

function setDraftTilt(value) {
  if (!state.draft) return;
  const tilt = normalizeTilt(value);
  state.draft.tilt = tilt;
  el.tiltRange.value = String(tilt);
  renderTiltReadout();
  // Only the cover scale and the angle change: the frame's fitted size does not.
  fitStage();
}

function renderTiltReadout() {
  const tilt = state.draft ? state.draft.tilt : 0;
  el.tiltReadout.textContent = `${tilt < 0 ? '-' : '+'}${Math.abs(tilt).toFixed(2)}°`;
}

function setDraftAspect(value) {
  if (!state.draft) return;
  state.draft.aspect = value;
  const ratio = draftAspectRatio();
  const layout = state.layout;
  if (ratio && layout) {
    state.draft.crop = constrainCrop(state.draft.crop, ratio, layout.canvasWidth / layout.canvasHeight);
  }
  renderRatios();
  renderCropLayer();
}

/** The draft's geometric aspect ratio (w/h on screen), or null for free. */
function draftAspectRatio() {
  const aspect = state.draft ? state.draft.aspect : 'free';
  if (aspect === 'free') return null;
  if (aspect === 'original') {
    const layout = state.layout;
    return layout && layout.canvasHeight ? layout.canvasWidth / layout.canvasHeight : null;
  }
  const ratio = Number(aspect);
  return Number.isFinite(ratio) && ratio > 0 ? ratio : null;
}

function renderRatios() {
  for (const btn of document.querySelectorAll('.ratio-btn')) {
    const aspect = state.draft ? state.draft.aspect : 'free';
    btn.setAttribute('aria-pressed', String(btn.dataset.ratio === aspect));
  }
}

/** The draft crop as a box in canvas px, which is what the overlay draws. */
function draftScreenRect() {
  const layout = state.layout;
  const crop = state.draft ? state.draft.crop : null;
  if (!layout || !crop) return null;
  return {
    x: crop.x * layout.canvasWidth,
    y: crop.y * layout.canvasHeight,
    w: crop.w * layout.canvasWidth,
    h: crop.h * layout.canvasHeight,
  };
}

/** Scrim, border, thirds and handles, in the canvas's own pixel space. */
function renderCropLayer() {
  const layout = state.layout;
  const rect = state.cropMode ? draftScreenRect() : null;
  if (!layout || !rect) {
    el.cropLayer.hidden = true;
    return;
  }

  const cw = layout.canvasWidth;
  const ch = layout.canvasHeight;
  const x = rect.x;
  const y = rect.y;
  const w = rect.w;
  const h = rect.h;

  el.cropSvg.setAttribute('width', String(Math.round(cw)));
  el.cropSvg.setAttribute('height', String(Math.round(ch)));
  // Even-odd: the canvas minus the crop keeps the mask outside the crop only.
  el.cropMask.setAttribute('d', `M0 0H${cw}V${ch}H0Z M${x} ${y}H${x + w}V${y + h}H${x}Z`);

  el.cropBorder.setAttribute('x', String(x));
  el.cropBorder.setAttribute('y', String(y));
  el.cropBorder.setAttribute('width', String(w));
  el.cropBorder.setAttribute('height', String(h));

  let thirds = '';
  for (const f of [1 / 3, 2 / 3]) {
    thirds += `M${x + w * f} ${y}V${y + h}M${x} ${y + h * f}H${x + w}`;
  }
  el.cropThirds.setAttribute('d', thirds);

  const size = Math.max(9, Math.round(Math.min(w, h) * 0.09));
  let handles = '';
  for (const point of handlePoints(x, y, w, h)) {
    // Keep handle squares inside the canvas so full-frame handles are not half-clipped.
    const hx = Math.min(Math.max(point[0] - size / 2, 0.5), Math.max(0.5, cw - size - 0.5));
    const hy = Math.min(Math.max(point[1] - size / 2, 0.5), Math.max(0.5, ch - size - 0.5));
    handles += `M${hx} ${hy}h${size}v${size}h${-size}Z`;
  }
  el.cropHandles.setAttribute('d', handles);
  el.cropLayer.hidden = false;
}

function handlePoints(x, y, w, h) {
  return [
    [x, y],
    [x + w / 2, y],
    [x + w, y],
    [x, y + h / 2],
    [x + w, y + h / 2],
    [x, y + h],
    [x + w / 2, y + h],
    [x + w, y + h],
  ];
}

// ------------------------------------------------------ crop gesture wiring

function wireCropGestures() {
  el.cropLayer.addEventListener('pointerdown', (event) => {
    if (cropDrag.active) return;
    if (!state.cropMode || !state.draft || !state.layout) return;
    if (event.pointerType === 'mouse' && event.button !== 0) return;
    const local = cropLocal(event);
    const rect = draftScreenRect();
    if (!local || !rect) return;
    const hit = event.pointerType === 'mouse' ? 16 : 26;
    const handle = hitHandle(local.x, local.y, rect, hit);
    if (handle === 'none') return;
    // Handles own the pointer: never a keep/reject swipe underneath.
    event.preventDefault();
    event.stopPropagation();
    cropDrag.active = true;
    cropDrag.id = event.pointerId;
    cropDrag.handle = handle;
    cropDrag.x0 = local.x;
    cropDrag.y0 = local.y;
    cropDrag.start = { ...state.draft.crop };
    try {
      el.cropLayer.setPointerCapture(event.pointerId);
    } catch {
      /* not fatal */
    }
  });

  el.cropLayer.addEventListener('pointermove', (event) => {
    if (!cropDrag.active || event.pointerId !== cropDrag.id || !state.draft || !state.layout) return;
    const local = cropLocal(event);
    if (!local) return;
    event.preventDefault();
    const layout = state.layout;
    const dx = (local.x - cropDrag.x0) / layout.canvasWidth;
    const dy = (local.y - cropDrag.y0) / layout.canvasHeight;
    state.draft.crop = resizedCrop(
      cropDrag.start,
      cropDrag.handle,
      dx,
      dy,
      draftAspectRatio(),
      layout.canvasWidth / layout.canvasHeight,
    );
    renderCropLayer();
  });

  const end = (event) => {
    if (!cropDrag.active || event.pointerId !== cropDrag.id) return;
    cropDrag.active = false;
    cropDrag.start = null;
  };
  el.cropLayer.addEventListener('pointerup', end);
  el.cropLayer.addEventListener('pointercancel', end);
}

/** Pointer position inside the turned frame, in its own (unscaled) CSS px. */
function cropLocal(event) {
  const box = el.canvas.getBoundingClientRect();
  if (!box.width || !box.height) return null;
  return { x: event.clientX - box.left, y: event.clientY - box.top };
}

function preloadAround(list) {
  const index = list.findIndex((photo) => photo.stem === state.stem);
  if (index < 0) return;

  const controlled = Boolean(navigator.serviceWorker && navigator.serviceWorker.controller);
  for (const offset of [1, 2, 3, -1]) {
    const photo = list[index + offset];
    if (!photo || !photo.preview) continue;
    const url = photo.preview;
    const entry = preloads.get(url);
    if (entry && (entry.image || entry.objectUrl)) continue;
    // Without a worker an <img> would get a 401; the active photo's fetch()
    // path fills the cache instead.
    const src = (entry && entry.objectUrl) || (controlled ? url : null);
    if (!src) continue;
    const image = new Image();
    image.decoding = 'async';
    image.src = src;
    if (image.decode) image.decode().catch(() => {});
    preloads.set(url, { image });
  }
  trimPreloads();
}

// ------------------------------------------------------------------ actions

function decide(value) {
  const photo = currentPhoto();
  if (!photo || state.cropMode) return;

  const listBefore = visiblePhotos();
  const indexBefore = listBefore.findIndex((entry) => entry.stem === photo.stem);
  const decision = photo.decision === value ? 'undecided' : value;
  photo.decision = decision;

  if (state.filter === 'undecided') {
    // The photo just left the filtered list; the next one takes its place.
    const list = visiblePhotos();
    const at = Math.min(indexBefore, list.length - 1);
    state.stem = list.length ? list[at].stem : photo.stem;
  } else if (decision !== 'undecided') {
    const list = visiblePhotos();
    const index = list.findIndex((entry) => entry.stem === photo.stem);
    if (index >= 0 && index + 1 < list.length) state.stem = list[index + 1].stem;
  }

  renderCull();
  commit(photo.stem, 'decision', decision);
}

function step(delta) {
  if (state.cropMode) return;
  const list = visiblePhotos();
  const index = list.findIndex((photo) => photo.stem === state.stem);
  if (index < 0) return;
  const next = index + delta;
  if (next < 0 || next >= list.length) return;
  state.stem = list[next].stem;
  renderCull();
}

function rotate() {
  const photo = currentPhoto();
  if (!photo || state.cropMode) return;
  const rotation = ((Number(photo.rotation) || 0) + 1) % 4;
  photo.rotation = rotation;
  fitStage();
  updateTopbar();
  commit(photo.stem, 'rotation', rotation);
}

async function commit(stem, field, value) {
  const date = state.date;
  if (!date) return;
  const key = store.changeKey(date, stem, field);
  const at = nextStamp(key);
  state.pending.set(`${stem}|${field}`, value);
  try {
    await store.putChange({ date, stem, field, value, at });
    state.sync?.kick();
  } catch (err) {
    console.error('outbox write failed', err);
    toast('Couldn’t save that change on this device.');
  }
}

/** Stamps must strictly increase, or a clear could lose to an older set server-side. */
function nextStamp(key) {
  const previous = state.lastAt.get(key) || 0;
  const at = Math.max(Date.now(), previous + 1);
  state.lastAt.set(key, at);
  return at;
}

// -------------------------------------------------------------------- sync

function setSyncStatus(status) {
  state.syncStatus = status;
  renderSync();
}

function renderSync() {
  const { pending, offline, limited } = state.syncStatus;
  const unreachable = state.unreachable && !offline;
  let text = 'synced';
  let tone = 'ok';
  if (offline || unreachable) {
    text = pending ? `offline · ${pending} pending` : 'offline';
    tone = 'offline';
  } else if (limited) {
    text = pending ? `locked · ${pending} pending` : 'locked';
    tone = 'offline';
  } else if (pending) {
    text = `${pending} pending`;
    tone = 'pending';
  }
  for (const node of [el.syncPill, el.listSync]) {
    if (!node) continue;
    node.textContent = text;
    node.className = `sync-pill ${tone}`;
  }
}

function dropPendingKeys(removedKeys) {
  for (const key of removedKeys || []) {
    const first = key.indexOf('|');
    const last = key.lastIndexOf('|');
    if (first <= 0 || last <= first) continue;
    // state.pending holds only the open session: keys from another date's
    // flush belong to a different pending map.
    if (key.slice(0, first) !== state.date) continue;
    state.pending.delete(`${key.slice(first + 1, last)}|${key.slice(last + 1)}`);
  }
}

function adoptFromSync(date, body, removedKeys, seq) {
  dropPendingKeys(removedKeys);
  if (state.view === 'cull' && state.date === date && state.session) {
    applySession(body, { seq });
  }
}

// ------------------------------------------------------------------ polling

function startPoll() {
  stopPoll();
  state.pollTimer = setInterval(pollOnce, POLL_MS);
}

function stopPoll() {
  if (state.pollTimer) clearInterval(state.pollTimer);
  state.pollTimer = 0;
}

async function pollOnce() {
  if (state.polling || !state.api || state.view !== 'cull' || !state.date) return;
  if (document.visibilityState !== 'visible') return;
  state.polling = true;
  const seq = ++state.fetchSeq;
  try {
    const body = await state.api.session(state.date);
    if (state.view !== 'cull' || state.date !== body.date) return;
    state.unreachable = false;
    renderSync();
    if (!state.session || body.rev !== state.session.rev) {
      applySession(body, { initial: !state.session, seq });
    }
  } catch (err) {
    if (err instanceof ApiError && err.status === 401) unpair({ revoked: true });
    else if (err instanceof ApiError && err.status === 0) {
      state.unreachable = true;
      renderSync();
    }
    /* everything else: keep the local state, the outbox retries on its own */
  } finally {
    state.polling = false;
  }
}

// ----------------------------------------------------------------- gestures

const drag = { active: false, id: 0, x0: 0, y0: 0, dx: 0, dy: 0, axis: null, t0: 0 };

function wireStageGestures() {
  el.stage.addEventListener('pointerdown', (event) => {
    if (state.cropMode) return; // the crop handles own the stage
    if (!currentPhoto()) return;
    if (event.pointerType === 'mouse' && event.button !== 0) return;
    drag.active = true;
    drag.id = event.pointerId;
    drag.x0 = event.clientX;
    drag.y0 = event.clientY;
    drag.dx = 0;
    drag.dy = 0;
    drag.axis = null;
    drag.t0 = performance.now();
    el.frame.classList.remove('animate');
    try {
      el.stage.setPointerCapture(event.pointerId);
    } catch {
      /* not fatal */
    }
  });

  el.stage.addEventListener('pointermove', (event) => {
    if (!drag.active || event.pointerId !== drag.id) return;
    drag.dx = event.clientX - drag.x0;
    drag.dy = event.clientY - drag.y0;

    if (!drag.axis && Math.hypot(drag.dx, drag.dy) > 10) {
      drag.axis = Math.abs(drag.dx) >= Math.abs(drag.dy) ? 'x' : 'y';
    }
    if (drag.axis === 'x') {
      el.frame.style.transform = `translate3d(${drag.dx}px, 0, 0)`;
      const progress = Math.min(1, Math.abs(drag.dx) / swipeThreshold());
      el.hintLeft.style.opacity = drag.dx < 0 ? String(progress) : '0';
      el.hintRight.style.opacity = drag.dx > 0 ? String(progress) : '0';
    } else if (drag.axis === 'y') {
      el.frame.style.transform = `translate3d(0, ${drag.dy * 0.45}px, 0)`;
    }
  });

  const end = (event) => {
    if (!drag.active || event.pointerId !== drag.id) return;
    drag.active = false;
    const { dx, dy, axis } = drag;
    endDrag();
    if (axis === 'x' && Math.abs(dx) >= swipeThreshold()) {
      decide(dx > 0 ? 'keep' : 'reject');
    } else if (axis === 'y' && Math.abs(dy) >= SWIPE_NAV) {
      step(dy < 0 ? 1 : -1);
    }
  };

  el.stage.addEventListener('pointerup', end);
  el.stage.addEventListener('pointercancel', () => {
    if (!drag.active) return;
    drag.active = false;
    endDrag();
  });

  el.stageImg.addEventListener('load', () => {
    fitStage();
    updateTopbar(); // the crop button needs the preview's pixel size
  });
  el.stageImg.addEventListener('error', () => {
    const url = el.stageImg.dataset.src;
    if (!url) return;
    // The worker path failed (e.g. it had no token yet): retry through fetch().
    if (cachedObjectUrl(url) === el.stageImg.src) {
      setStageMessage('Preview unavailable.');
      return;
    }
    fetchPreviewObjectUrl(url);
  });
}

function swipeThreshold() {
  return Math.max(56, Math.min(120, el.stage.clientWidth * 0.25));
}

function endDrag() {
  el.frame.classList.add('animate');
  resetFrame();
  el.hintLeft.style.opacity = '0';
  el.hintRight.style.opacity = '0';
}

function resetFrame() {
  el.frame.style.transform = 'translate3d(0, 0, 0)';
}

function onKeyDown(event) {
  if (state.view !== 'cull') return;
  if (event.metaKey || event.ctrlKey || event.altKey) return;

  if (state.cropMode) {
    switch (event.key) {
      case 'Escape':
        event.preventDefault();
        exitCropMode({ apply: false });
        break;
      case 'Enter':
        event.preventDefault();
        exitCropMode({ apply: true });
        break;
      case 'c':
      case 'C':
        event.preventDefault();
        toggleCropMode();
        break;
      case 'r':
      case 'R':
        event.preventDefault();
        resetDraft();
        break;
      case 't':
      case 'T':
      case '0':
        event.preventDefault();
        setDraftTilt(0);
        break;
      default:
        break;
    }
    return;
  }

  switch (event.key) {
    case 'z':
    case 'Z':
      event.preventDefault();
      decide('keep');
      break;
    case 'x':
    case 'X':
      event.preventDefault();
      decide('reject');
      break;
    case 'ArrowRight':
    case 'j':
      event.preventDefault();
      step(1);
      break;
    case 'ArrowLeft':
    case 'k':
      event.preventDefault();
      step(-1);
      break;
    case 'r':
    case 'R':
      event.preventDefault();
      rotate();
      break;
    case 'c':
    case 'C':
      event.preventDefault();
      enterCropMode();
      break;
    case 'f':
    case 'F':
      event.preventDefault();
      setFilter(state.filter === 'all' ? 'undecided' : 'all');
      break;
    case 'Escape':
      event.preventDefault();
      goBack();
      break;
    default:
      break;
  }
}

// ------------------------------------------------------------ service worker

async function registerServiceWorker() {
  if (!('serviceWorker' in navigator)) return;
  try {
    await navigator.serviceWorker.register('./sw.js', { scope: './' });
    await navigator.serviceWorker.ready;
    if (!navigator.serviceWorker.controller) {
      await new Promise((resolve) => {
        const timer = setTimeout(resolve, 3000);
        navigator.serviceWorker.addEventListener(
          'controllerchange',
          () => {
            clearTimeout(timer);
            resolve();
          },
          { once: true },
        );
      });
    }
    navigator.serviceWorker.addEventListener('controllerchange', () => {
      if (state.token) postTokenToWorker(state.token);
    });
  } catch (err) {
    console.warn('service worker unavailable', err);
  }
}

function postTokenToWorker(token) {
  const controller = navigator.serviceWorker && navigator.serviceWorker.controller;
  if (controller) controller.postMessage({ type: 'token', token });
}

// -------------------------------------------------------------------- toast

let toastTimer = 0;

function toast(message) {
  el.toast.textContent = message;
  el.toast.hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => {
    el.toast.hidden = true;
  }, 4000);
}
