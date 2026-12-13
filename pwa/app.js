// Picnick remote — mobile culling. Contract: docs/REMOTE-CULL.md §3.
//
// Decisions are applied optimistically to local state and queued in IndexedDB
// (see store.js); sync.js flushes the queue and hands back the authoritative
// session body. The PWA never deletes or moves anything itself; its one
// destructive action is asking a home server (`photocull-serve`, health
// `finalize: true`) to run its own Finalize after an explicit confirmation
// (docs/REMOTE-CULL.md §8). The Mac's embedded host has no such route.

import { Api, ApiError } from './api.js';
import {
  constrainCrop,
  hitHandle,
  layoutFrame,
  normalizeCrop,
  normalizeTilt,
  resizedCrop,
  sameCrop,
  sameValue,
} from './crop.js';
import * as store from './store.js';
import { EventStream } from './events.js';
import { Sync } from './sync.js';

const POLL_MS = 5000;
const LIVE_DEBOUNCE_MS = 150; // coalesces a burst of live events into one refetch
const SWIPE_NAV = 64; // px of vertical travel to move to the next photo

const state = {
  token: null,
  authGen: 0,
  immichEpoch: 0, // bumped per immich_updated: older health/retry counts are stale
  api: null,
  sync: null,
  events: null, // the live SSE stream (events.js); the rev poll is the fallback
  hostName: '',
  canFinalize: null, // health `finalize: true`; null until health answered
  finalizing: false, // a server Finalize request (or its pre-flush) is running
  finCounts: null, // keep/reject/undecided the open Finalize sheet shows
  view: 'boot',
  serial: 0,
  fetchSeq: 0, // bumped at every session request start (poll, POST, open)
  appliedSeq: 0, // highest fetchSeq whose body was applied

  sessions: [],
  id: null, // the open session's id: what every session route is keyed on
  date: null, // and its display date (YYYY-MM-DD or undated), never an address
  serverSession: null, // authoritative server body before optimistic overlay
  session: null, // projected { date, rev, photos: [...] }
  sessionClosed: false, // true after a terminal 404/410 or 409 finalized
  sessionStatus: '', // the store's status of the open session (`open`, `recovering`)
  stem: null,
  filter: 'all',

  pending: new Map(), // JSON([stem, field]) -> { value, at }, for the open session
  parked: [], // outbox records nothing can deliver (their session is unknown)
  lastAt: new Map(), // store key -> highest `at` used (keeps stamps monotonic)
  syncStatus: { pending: 0, offline: false, limited: false },

  cropMode: false,
  draft: null, // { stem, crop, tilt, aspect, baseCrop, baseTilt, baseRotation }
  layout: null, // crop.js layoutFrame of the photo on screen, in CSS px
  previewFailedUrl: null,

  pollTimer: 0,
  polling: false,
  liveTimer: 0,
  pushedCull: false,
  unreachable: false,
};

function pendingKey(stem, field) {
  return JSON.stringify([stem, field]);
}

/**
 * The open session takes no edits: it is finalized/gone, or the host is
 * recovering an interrupted finalize. Writing either would only queue changes
 * the host refuses (409) forever.
 */
function readOnly() {
  return state.sessionClosed || state.sessionStatus === 'recovering';
}

const el = {};
// Session list sort, a per-device display preference. Dates are `YYYY-MM-DD`
// (string order is date order) or `undated`, which always sorts last.
const SORT_KEY = 'photocull.sessionSort';
const byDate = (dir) => (a, b) => {
  const ua = a.date === 'undated', ub = b.date === 'undated';
  if (ua || ub) return ua - ub;
  return dir * String(a.date).localeCompare(String(b.date));
};
const SESSION_SORTS = {
  newest: byDate(-1),
  oldest: byDate(1),
  undecided: (a, b) => num(b.undecided) - num(a.undecided) || SESSION_SORTS.newest(a, b),
  largest: (a, b) => num(b.total) - num(a.total) || SESSION_SORTS.newest(a, b),
};
// Culling progress filter, also per-device. Matches macOS All/Active/Done plus
// finer Unstarted / In progress buckets.
const FILTER_KEY = 'photocull.sessionFilter';
const GROUP_KEY = 'photocull.sessionGroup';
function sessionStatusName(s) {
  return typeof s.status === 'string' && s.status ? s.status : 'open';
}
function isSessionDone(s) {
  return sessionStatusName(s) === 'open' && num(s.total) > 0 && num(s.undecided) === 0;
}
function sessionGroupKey(s) {
  if (sessionStatusName(s) !== 'open') return 'read-only';
  const verified = s.verified == null ? null : num(s.verified);
  const required = s.required == null ? null : num(s.required);
  if (verified !== null && required !== null && required > 0 && verified < required) return 'arriving';
  if (isSessionDone(s)) return 'done';
  if (num(s.undecided) > 0 && num(s.undecided) < num(s.total)) return 'in-progress';
  return 'unstarted';
}
const SESSION_GROUPS = [
  ['read-only', 'Read only'],
  ['arriving', 'Arriving'],
  ['in-progress', 'In progress'],
  ['unstarted', 'Ready to start'],
  ['done', 'Done'],
];
const SESSION_FILTERS = {
  all: () => true,
  active: (s) => !isSessionDone(s),
  unstarted: (s) => sessionStatusName(s) === 'open' && !isSessionDone(s) && num(s.undecided) >= num(s.total),
  started: (s) => sessionStatusName(s) === 'open' && num(s.undecided) > 0 && num(s.undecided) < num(s.total),
  finished: (s) => isSessionDone(s),
};

const views = {};
const preloads = new Map();
const preloadFetches = new Map();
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
  if (fromHash) {
    try {
      await store.setToken(fromHash);
    } catch (err) {
      // Private mode or a broken IndexedDB: pair for this page load only.
      console.warn('could not store the pairing token', err);
    }
  }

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
    'pair-title', 'pair-body', 'pair-form', 'pair-input', 'pair-submit', 'pair-error',
    'host-name', 'list-sync', 'refresh', 'session-sort', 'session-filter', 'session-group',
    'session-search', 'session-search-clear', 'session-scroll', 'session-list',
    'session-empty', 'session-empty-message', 'session-show-all', 'list-error', 'list-error-text', 'list-error-retry', 'unpair',
    'list-parked', 'list-parked-text', 'list-parked-discard',
    'list-immich', 'list-immich-text', 'list-immich-retry',
    'back', 'cull-date', 'cull-pos', 'cull-stem', 'cull-raw', 'cull-badge', 'sync-pill',
    'cull-notice', 'cull-exif',
    'stage', 'frame', 'viewport', 'canvas', 'stage-img', 'stage-msg', 'hint-left', 'hint-right',
    'crop-layer', 'crop-svg', 'crop-mask', 'crop-thirds', 'crop-border', 'crop-handles',
    'cull-controls', 'crop-controls', 'crop-reset', 'crop-cancel', 'crop-apply', 'session-bloom',
    'tilt-range', 'tilt-readout', 'tilt-zero',
    'btn-keep', 'btn-reject', 'btn-prev', 'btn-next', 'btn-rotate', 'btn-crop', 'toast',
    'btn-finalize', 'finalize-sheet', 'fin-date', 'fin-counts', 'fin-body', 'fin-error',
    'fin-cancel', 'fin-confirm',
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
  el.btnFinalize.addEventListener('click', openFinalizeSheet);
  el.finCancel.addEventListener('click', closeFinalizeSheet);
  el.finConfirm.addEventListener('click', confirmFinalize);

  el.cropReset.addEventListener('click', resetDraft);
  el.cropCancel.addEventListener('click', () => exitCropMode({ apply: false }));
  el.cropApply.addEventListener('click', () => exitCropMode({ apply: true }));
  el.tiltZero.addEventListener('click', () => setDraftTilt(0));
  el.tiltRange.addEventListener('input', () => setDraftTilt(Number(el.tiltRange.value)));

  for (const btn of document.querySelectorAll('.ratio-btn')) {
    btn.addEventListener('click', () => setDraftAspect(btn.dataset.ratio));
  }

  for (const btn of document.querySelectorAll('.filter-btn[data-filter]')) {
    btn.addEventListener('click', () => setFilter(btn.dataset.filter));
  }

  for (const [select, key, options, fallback] of [
    [el.sessionSort, SORT_KEY, SESSION_SORTS, 'newest'],
    [el.sessionFilter, FILTER_KEY, SESSION_FILTERS, 'all'],
  ]) {
    let saved = null;
    try { saved = localStorage.getItem(key); } catch { /* storage blocked */ }
    select.value = Object.hasOwn(options, saved) ? saved : fallback;
    select.addEventListener('change', () => {
      try { localStorage.setItem(key, select.value); } catch { /* per-load only */ }
      renderSessions();
    });
  }
  let savedGroup = false;
  try { savedGroup = localStorage.getItem(GROUP_KEY) === '1'; } catch { /* storage blocked */ }
  el.sessionGroup.setAttribute('aria-pressed', String(savedGroup));
  el.sessionGroup.addEventListener('click', () => {
    const next = el.sessionGroup.getAttribute('aria-pressed') !== 'true';
    el.sessionGroup.setAttribute('aria-pressed', String(next));
    try { localStorage.setItem(GROUP_KEY, next ? '1' : '0'); } catch { /* per-load only */ }
    renderSessions();
  });
  const syncSearchClear = () => {
    el.sessionSearchClear.hidden = el.sessionSearch.value.length === 0;
  };
  el.sessionSearch.addEventListener('input', () => {
    syncSearchClear();
    renderSessions();
  });
  el.sessionSearch.addEventListener('keydown', (event) => {
    if (event.key === 'Escape' && el.sessionSearch.value) {
      event.preventDefault();
      el.sessionSearch.value = '';
      syncSearchClear();
      renderSessions();
    }
  });
  el.sessionSearchClear.addEventListener('click', () => {
    el.sessionSearch.value = '';
    syncSearchClear();
    renderSessions();
    el.sessionSearch.focus();
  });
  el.sessionShowAll.addEventListener('click', () => {
    el.sessionFilter.value = 'all';
    el.sessionSearch.value = '';
    syncSearchClear();
    el.sessionFilter.dispatchEvent(new Event('change'));
    el.sessionFilter.focus();
  });
  el.refresh.addEventListener('click', () => {
    loadSessions();
    loadHealth(); // the Immich queue line too
  });
  el.listParkedDiscard.addEventListener('click', () => discardParked());
  el.listImmichRetry.addEventListener('click', () => retryImmich());
  el.listErrorRetry.addEventListener('click', () => loadSessions());
  el.unpair.addEventListener('click', unpair);
  el.pairForm.addEventListener('submit', (event) => {
    event.preventDefault();
    pairFromInput();
  });

  wireStageGestures();
  wireCropGestures();
  addEventListener('keydown', onKeyDown);
  addEventListener('resize', fitStage);
  addEventListener('orientationchange', () => setTimeout(fitStage, 120));
  if ('ResizeObserver' in window) new ResizeObserver(() => fitStage()).observe(el.stage);

  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible') {
      state.events?.resume();
      loadHealth(); // Immich events were missed while hidden
      if (state.view === 'cull') {
        pollOnce();
        startPoll();
      } else if (state.view === 'sessions') {
        loadSessions({ silent: true });
      }
      state.sync?.kick();
    } else {
      stopPoll();
      state.events?.pause();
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

// A Home Screen web app on iOS has its own storage, so a token stored by the
// Safari tab never reaches it: let the user paste the token (or the whole link).
async function pairFromInput() {
  const raw = el.pairInput.value.trim();
  const hash = raw.indexOf('#token=');
  let token = hash >= 0 ? raw.slice(hash + 7) : raw;
  try {
    token = decodeURIComponent(token);
  } catch {
    /* keep raw */
  }
  token = token.trim();
  if (!token) return;
  el.pairSubmit.disabled = true;
  el.pairError.hidden = true;
  try {
    await new Api(token).health();
  } catch (err) {
    el.pairError.textContent = err instanceof ApiError && err.status === 401
      ? 'That token was not accepted.'
      : `Couldn’t reach the server (${err.message}).`;
    el.pairError.hidden = false;
    return;
  } finally {
    el.pairSubmit.disabled = false;
  }
  try {
    await store.setToken(token);
  } catch (err) {
    console.warn('could not store the pairing token', err);
  }
  el.pairInput.value = '';
  startWithToken(token);
  render();
}

async function startWithToken(token) {
  state.sync?.dispose();
  const authGen = ++state.authGen;
  state.token = token;
  state.api = new Api(token);
  state.sync = new Sync({
    api: state.api,
    seq: () => ++state.fetchSeq,
    onStatus: setSyncStatus,
    onSession: (id, body, removed, seq) => {
      if (authGen !== state.authGen) return;
      adoptFromSync(id, body, removed, seq);
    },
    onAuthError: () => {
      if (authGen !== state.authGen) return;
      unpair({ revoked: true, expectedToken: token });
    },
    onDropped: (info) => {
      if (authGen !== state.authGen) return;
      dropPendingRecords(info.removed);
      if (info.finalized && state.view === 'cull' && state.id === info.date) {
        markSessionClosed('This session was finalized.');
      }
      refreshParked();
      toast(`Couldn’t sync ${info.count} change${info.count === 1 ? '' : 's'} (${info.message})`);
      if (state.view === 'cull' && state.id === info.date && !info.finalized) pollOnce();
    },
    onPeerSync: (records) => {
      if (authGen !== state.authGen) return;
      dropPendingRecords(records);
      reconcilePendingWithStore();
    },
  });
  postTokenToWorker(token);
  // Live updates (§3.1): edits made on the Mac reach this screen in ~1 s. The
  // rev poll below stays the fallback whenever the stream is disconnected.
  state.events?.stop();
  state.events = new EventStream({
    api: state.api,
    onEvent: (name, data) => {
      if (authGen !== state.authGen) return;
      onLiveEvent(name, data);
    },
    onConnect: () => {
      if (authGen !== state.authGen) return;
      scheduleLiveRefresh(); // the bus has no replay: catch up after a drop
      loadHealth(); // including the Immich queue depth
    },
    onAuthError: () => {
      if (authGen !== state.authGen) return;
      unpair({ revoked: true, expectedToken: token });
    },
  });
  state.events.start();
  const count = await state.sync.refresh();
  if (count > 0) state.sync.kick();

  await loadHealth();
}

async function loadHealth() {
  if (!state.api) return;
  const token = state.token;
  const authGen = state.authGen;
  const immichEpoch = state.immichEpoch;
  try {
    const health = await state.api.health();
    if (authGen !== state.authGen) return;
    state.hostName = (health && health.name) || '';
    el.hostName.textContent = state.hostName;
    el.hostName.title = state.hostName;
    // Only photocull-serve advertises the §8 route; the Mac's API omits it.
    state.canFinalize = Boolean(health && health.finalize === true);
    if (immichEpoch === state.immichEpoch) renderImmich(health && health.immich);
    updateTopbar();
  } catch (err) {
    if (authGen !== state.authGen) return;
    if (err instanceof ApiError && err.status === 401) {
      return unpair({ revoked: true, expectedToken: token });
    }
    /* unreachable host: the session list shows the error; retried on the next load */
  }
}

async function unpair({ revoked = false, expectedToken = null } = {}) {
  // A stale 401 for a token this page no longer uses must not tear down the
  // current pairing; only the explicit Unpair button clears unconditionally.
  if (expectedToken != null && expectedToken !== state.token) return;
  state.authGen += 1;
  state.serial += 1;
  stopPoll();
  cancelStageDrag();
  closeCropEditor();
  state.events?.stop();
  state.events = null;
  if (state.liveTimer) clearTimeout(state.liveTimer);
  state.liveTimer = 0;
  state.sync?.dispose();
  state.sync = null;
  state.token = null;
  state.api = null;
  state.canFinalize = null;
  state.serverSession = null;
  state.session = null;
  state.sessionClosed = false;
  state.stem = null;
  state.sessions = [];
  state.id = null;
  state.date = null;
  state.sessionStatus = '';
  state.pending.clear();
  for (const entry of preloads.values()) {
    if (entry.objectUrl) URL.revokeObjectURL(entry.objectUrl);
  }
  preloads.clear();
  preloadFetches.clear();
  // Another tab may already have stored a new pairing: then the worker keeps
  // its token and previews, which belong to that pairing.
  let cleared = true;
  try {
    if (expectedToken != null) cleared = await store.clearTokenIfMatches(expectedToken);
    else await store.clearToken();
  } catch {
    /* ignore */
  }
  if (cleared) {
    postTokenToWorker(null);
    if (navigator.serviceWorker && navigator.serviceWorker.controller) {
      navigator.serviceWorker.controller.postMessage({ type: 'clearPreviews' });
    }
  }
  showPairing({ revoked });
}

function showPairing({ revoked = false } = {}) {
  state.view = 'pair';
  stopPoll();
  setView('pair');
  el.pairTitle.textContent = revoked ? 'Pairing expired' : 'Pair with your Mac';
  el.pairBody.textContent = revoked
    ? 'This device is no longer paired. Open the pairing link from Picnick on your Mac again.'
    : 'In Picnick on your Mac, turn on “Cull from phone”. Scan the QR code or paste the link below.';
}

function updateTheme() {
  const daylight = matchMedia('(prefers-color-scheme: light)').matches;
  document.querySelector('meta[name="theme-color"]').content =
    state.view === 'cull' ? '#181818' : daylight ? '#faf6e9' : '#1d2924';
}
matchMedia('(prefers-color-scheme: light)').addEventListener('change', updateTheme);

function setView(name) {
  updateTheme();
  for (const [key, node] of Object.entries(views)) node.hidden = key !== name;
  if (name !== 'cull') {
    stopPoll();
    closeCropEditor();
    closeFinalizeSheet();
  }
}

// ------------------------------------------------------------------ routing

function currentRoute() {
  const match = location.hash.match(/^#\/s\/(.+)$/);
  if (match) {
    let id = match[1];
    try {
      id = decodeURIComponent(id);
    } catch {
      /* keep raw */
    }
    return { view: 'cull', id };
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
  if (route.view === 'cull') await openSession(route.id);
  else await showSessions();
}

// ------------------------------------------------------------ session list

async function showSessions() {
  state.serial += 1;
  cancelStageDrag();
  state.view = 'sessions';
  state.serverSession = null;
  state.session = null;
  state.sessionClosed = false;
  state.sessionStatus = '';
  stopPoll();
  setView('sessions');
  await loadSessions();
}

/** Health's `immich` object (present only on a host that uploads): the queue
 * depth while anything is pending or failed, with Retry for failed files. */
function renderImmich(immich) {
  const pending = immich ? num(immich.pending) : 0;
  const failed = immich ? num(immich.failed) : 0;
  el.listImmich.hidden = pending === 0 && failed === 0;
  el.listImmichRetry.hidden = failed === 0;
  el.listImmichText.textContent = `Immich: ${pending} pending · ${failed} failed`;
}

async function retryImmich() {
  if (!state.api) return;
  const token = state.token;
  const authGen = state.authGen;
  const immichEpoch = state.immichEpoch;
  el.listImmichRetry.disabled = true;
  try {
    const body = await state.api.retryImmich();
    if (authGen !== state.authGen) return; // unpaired or re-paired meanwhile
    if (immichEpoch === state.immichEpoch) renderImmich(body); // else a newer event already says
  } catch (err) {
    if (authGen !== state.authGen) return;
    if (err instanceof ApiError && err.status === 401) {
      return unpair({ revoked: true, expectedToken: token });
    }
    el.listImmichText.textContent = `Couldn’t retry: ${err.message}`;
  } finally {
    el.listImmichRetry.disabled = false; // harmless for a new pairing too
  }
}

async function loadSessions({ silent = false } = {}) {
  if (!state.api) return;
  refreshParked();
  const token = state.token;
  const authGen = state.authGen;
  if (!silent) {
    el.listError.hidden = true;
    if (!state.sessions.length) {
      el.sessionShowAll.hidden = true;
      el.sessionEmptyMessage.textContent = 'Loading sessions…';
      el.sessionEmpty.hidden = false;
    }
  }
  try {
    const sessions = await state.api.sessions();
    if (authGen !== state.authGen) return;
    state.sessions = sessions;
    el.listError.hidden = true;
    state.unreachable = false;
    if (state.canFinalize === null) loadHealth();
    renderSync();
    renderSessions();
  } catch (err) {
    if (authGen !== state.authGen) return;
    if (err instanceof ApiError && err.status === 401) return unpair({ revoked: true, expectedToken: token });
    state.unreachable = err instanceof ApiError && err.status === 0;
    renderSync();
    if (silent && state.sessions.length) return;
    el.listError.hidden = false;
    el.listErrorText.textContent =
      err instanceof ApiError && err.status === 0
        ? 'Can’t reach your Mac. Make sure Picnick is running and Cull from phone is on.'
        : `Couldn’t load sessions: ${err.message}`;
    renderSessions();
  }
}

function renderSessions() {
  renderParked();
  el.sessionList.textContent = '';
  const rows = document.createDocumentFragment();
  const sort = SESSION_SORTS[el.sessionSort.value] || SESSION_SORTS.newest;
  const filterKey = el.sessionFilter.value;
  const filter = SESSION_FILTERS[filterKey] || SESSION_FILTERS.all;
  const needle = el.sessionSearch.value.trim();
  const needleLower = needle.toLowerCase();
  const grouped = el.sessionGroup.getAttribute('aria-pressed') === 'true';
  const shown = state.sessions
    .filter((session) => {
      if (!filter(session)) return false;
      if (!needleLower) return true;
      const date = String(session.date || '').toLowerCase();
      const folder = String(session.folder || '').toLowerCase();
      return date.includes(needleLower) || folder.includes(needleLower);
    })
    .sort(sort);

  const buildRow = (session) => {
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
    date.textContent = session.folder || session.date;
    const badge = document.createElement('span');
    badge.className = `s-status st-${status.replace(/\s+/g, '-')}`;
    badge.textContent = status || '—';
    if (status === 'recovering') {
      // Listed so the owner can see it, but the host refuses writes until it
      // finishes the interrupted finalize.
      row.title = 'Finalize was interrupted; this session is read-only until the host recovers it.';
    }
    // §3.1 upload progress: the session is cullable before every file has
    // arrived, so say how much of it is here instead of hiding that state.
    const verified = session.verified == null ? null : num(session.verified);
    const required = session.required == null ? null : num(session.required);
    const meta = document.createElement('span');
    meta.className = 's-meta';
    if (verified !== null && required !== null && required > 0 && verified < required) {
      const upload = document.createElement('span');
      upload.className = 's-upload mono';
      upload.textContent = `↑ ${verified}/${required}`;
      upload.title = `${verified} of ${required} files have arrived on the host; the rest are still uploading.`;
      meta.append(upload);
    }
    meta.append(badge);
    top.append(date, meta);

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
    row.addEventListener('click', () => go(`#/s/${encodeURIComponent(session.id)}`, 'cull'));
    return row;
  };

  if (grouped) {
    const buckets = new Map();
    for (const session of shown) {
      const key = sessionGroupKey(session);
      if (!buckets.has(key)) buckets.set(key, []);
      buckets.get(key).push(session);
    }
    for (const [key, label] of SESSION_GROUPS) {
      const groupItems = buckets.get(key);
      if (!groupItems || !groupItems.length) continue;
      const heading = document.createElement('h2');
      heading.className = 'session-group-head';
      const title = document.createElement('span');
      title.textContent = label;
      const count = document.createElement('span');
      count.className = 'mono';
      count.textContent = String(groupItems.length);
      heading.append(title, count);
      rows.append(heading);
      for (const session of groupItems) rows.append(buildRow(session));
    }
  } else {
    for (const session of shown) rows.append(buildRow(session));
  }

  el.sessionList.append(rows);
  el.sessionEmpty.hidden = !el.listError.hidden || shown.length > 0;
  el.sessionShowAll.hidden = !state.sessions.length || el.sessionEmpty.hidden;
  if (!state.sessions.length) {
    el.sessionEmptyMessage.textContent =
      'No sessions yet. Add photos to the inbox on your Mac, then tap Refresh.';
  } else {
    const filterLabel = el.sessionFilter.selectedOptions[0]?.textContent || 'Filtered';
    if (filterKey !== 'all' && needle) {
      el.sessionEmptyMessage.textContent = `No ${filterLabel.toLowerCase()} sessions match “${needle}”.`;
    } else if (needle) {
      el.sessionEmptyMessage.textContent = `No sessions match “${needle}”.`;
    } else {
      el.sessionEmptyMessage.textContent = `No sessions match “${filterLabel}”.`;
    }
  }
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

// ------------------------------------------------------------ parked edits

/**
 * Edits an older page filed under a display date that matches no single session
 * (and every edit whose session the host no longer knows). Nothing will ever
 * send them, so they are invisible unless the list says so: they stay on disk
 * until the owner discards them here, explicitly.
 */
async function refreshParked() {
  try {
    state.parked = await store.parked();
  } catch {
    state.parked = [];
  }
  renderParked();
}

function renderParked() {
  const count = state.parked.length;
  el.listParked.hidden = count === 0;
  if (!count) return;
  el.listParkedText.textContent =
    `${count} offline edit${count === 1 ? '' : 's'} couldn’t be matched to a session, ` +
    'so the server will never receive them.';
}

/** Parked records that may belong to the open session: keyed by its id, or by
 * its display date (a legacy record whose session id could not be determined). */
function parkedForSession() {
  const id = state.id;
  const date = state.date;
  return (state.parked || []).filter(
    (rec) => rec.date === id || (date && rec.date === date),
  );
}

async function discardParked() {
  const count = state.parked.length;
  if (!count) return;
  const edit = count === 1 ? 'edit' : 'edits';
  if (!confirm(`Discard ${count} offline ${edit}? They can’t be matched to a session, so they can never be sent.`)) {
    return;
  }
  try {
    await store.discardParked();
  } catch (err) {
    console.error('could not discard parked edits', err);
    toast('Couldn’t discard those edits.');
    return;
  }
  await refreshParked();
  toast(`Discarded ${count} offline ${edit}.`);
}

// ------------------------------------------------------------- culling view

async function openSession(id) {
  if (!state.api) return;
  if (state.view === 'cull' && state.id === id && state.session) {
    setView('cull');
    startPoll();
    return;
  }

  const serial = ++state.serial;
  const seq = ++state.fetchSeq;
  const token = state.token;
  const authGen = state.authGen;
  cancelStageDrag();
  state.view = 'cull';
  state.id = id;
  state.date = null;
  state.serverSession = null;
  state.session = null;
  state.sessionClosed = false;
  state.sessionStatus = '';
  state.previewFailedUrl = null;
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

  await loadPending(id);
  if (serial !== state.serial) return;

  try {
    const body = await state.api.session(id);
    if (serial !== state.serial || authGen !== state.authGen) return;
    applySession(body, { initial: true, seq });
    startPoll();
    if (state.canFinalize === null) loadHealth();
  } catch (err) {
    if (serial !== state.serial || authGen !== state.authGen) return;
    if (err instanceof ApiError && err.status === 401) return unpair({ revoked: true, expectedToken: token });
    if (err instanceof ApiError && (err.status === 404 || err.status === 410 || err.finalized)) {
      // Terminal: the session was finalized (410) or removed. Polling cannot bring it back.
      markSessionClosed(
        err.finalized || err.status === 410 ? 'This session was finalized.' : 'This session is no longer available.',
      );
      return;
    }
    setStageMessage(
      err instanceof ApiError && err.status === 0
        ? 'Can’t reach your Mac. Retrying…'
        : err.message,
    );
    updateTopbar();
    startPoll();
  }
}

async function loadPending(id) {
  await refreshParked();
  const records = (await store.allPending()).filter((rec) => rec.date === id && !rec.parked);
  state.pending.clear();
  for (const rec of records) {
    state.pending.set(pendingKey(rec.stem, rec.field), { value: rec.value, at: rec.at });
    const previous = state.lastAt.get(rec.key) || 0;
    if (rec.at > previous) state.lastAt.set(rec.key, rec.at);
  }
  state.sync?.refresh();
}

function projectSession(body) {
  const photos = (Array.isArray(body.photos) ? body.photos : []).map((photo) => {
    const stem = photo.stem;
    const pDec = state.pending.get(pendingKey(stem, 'decision'));
    const pRot = state.pending.get(pendingKey(stem, 'rotation'));
    const pCrop = state.pending.get(pendingKey(stem, 'crop'));
    const pTilt = state.pending.get(pendingKey(stem, 'tilt'));
    return {
      stem,
      hasRaw: !!photo.hasRaw,
      preview: photo.preview,
      decision: pDec !== undefined ? pDec.value : photo.decision || 'undecided',
      rotation:
        pRot !== undefined
          ? pRot.value
          : ((Number(photo.rotation) % 4) + 4) % 4 || 0,
      crop: normalizeCrop(pCrop !== undefined ? pCrop.value : photo.crop),
      tilt: normalizeTilt(pTilt !== undefined ? pTilt.value : photo.tilt),
      exif: photo.exif && typeof photo.exif === 'object' ? photo.exif : null,
    };
  });
  return { date: body.date || state.date, rev: body.rev, photos };
}

function recomputeSession() {
  if (!state.serverSession || state.view !== 'cull') return;
  const previousStem = state.stem;
  const previousIndex = state.session
    ? state.session.photos.findIndex((photo) => photo.stem === previousStem)
    : -1;
  state.session = projectSession(state.serverSession);
  retargetStem(previousIndex);
  renderCull();
}

function markSessionClosed(message) {
  state.sessionClosed = true;
  stopPoll();
  cancelStageDrag();
  closeCropEditor();
  setStageMessage(message || 'Session finalized or no longer available.');
  updateTopbar();
}

function applySession(body, { initial = false, seq = 0 } = {}) {
  // A body fetched before a newer one was applied must not regress the state.
  if (seq && seq < state.appliedSeq) return;
  if (seq) state.appliedSeq = seq;

  // Record observed server stamps so newly authored local edits always out-stamp
  // what the user is looking at, even if this device's clock lags behind.
  state.id = body.id || state.id;
  state.date = body.date || state.date;
  state.sessionStatus = bodyStatus(body);
  const id = state.id;
  for (const photo of Array.isArray(body.photos) ? body.photos : []) {
    const stamps = photo.stamps || {};
    for (const field of ['decision', 'rotation', 'crop', 'tilt']) {
      const serverAt = Number(stamps[field]) || 0;
      if (serverAt > 0) {
        const key = store.changeKey(id, photo.stem, field);
        if (serverAt > (state.lastAt.get(key) || 0)) state.lastAt.set(key, serverAt);
      }
    }
  }

  state.serverSession = body;
  const previousStem = state.stem;
  const previousIndex = state.session
    ? state.session.photos.findIndex((photo) => photo.stem === previousStem)
    : -1;
  const projected = projectSession(body);

  // If the photo currently open in crop mode was rotated elsewhere, its
  // coordinate frame changed: close the draft so we never save a stale frame.
  if (state.cropMode && state.draft) {
    const updated = projected.photos.find((p) => p.stem === state.draft.stem);
    if (!updated || updated.rotation !== state.draft.baseRotation) {
      closeCropEditor();
      toast('Photo changed elsewhere; crop draft closed.');
    }
  }

  state.session = projected;

  if (initial) {
    const last = Number(body.last_index);
    const index = Number.isFinite(last) ? Math.min(Math.max(0, Math.trunc(last)), projected.photos.length - 1) : 0;
    state.stem = projected.photos.length ? projected.photos[index].stem : null;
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
  renderExif(photo, state.cropMode);

  const decision = photo ? photo.decision : 'undecided';
  el.cullBadge.textContent = decision.toUpperCase();
  el.cullBadge.className = `badge ${decision}`;

  el.btnKeep.classList.toggle('active', decision === 'keep');
  el.btnReject.classList.toggle('active', decision === 'reject');
  const locked = state.cropMode; // the crop editor owns the photo until Apply/Cancel
  const closed = readOnly(); // finalized/gone, or recovering: nothing can be edited
  el.btnPrev.disabled = !photo || index <= 0 || locked;
  el.btnNext.disabled = !photo || index >= list.length - 1 || locked;
  el.btnRotate.disabled = !photo || locked || closed;
  el.btnKeep.disabled = !photo || locked || closed;
  el.btnReject.disabled = !photo || locked || closed;
  el.btnCrop.disabled = !photo || !previewReady() || closed;
  el.btnCrop.classList.toggle('edited', Boolean(photo && (photo.crop || Math.abs(photo.tilt) > 0)));
  el.btnCrop.title = photo && (photo.crop || Math.abs(photo.tilt) > 0)
    ? 'Crop and tilt (edited)'
    : 'Crop and tilt';
  el.btnFinalize.hidden = !state.canFinalize || !state.session || closed;
  el.btnFinalize.disabled = locked || state.finalizing;

  // A recovering session is listed and readable, but the host refuses every
  // write until it finishes the interrupted finalize: say so, and leave the
  // controls disabled (above) so nothing is queued to 409 forever.
  el.cullNotice.hidden = state.sessionStatus !== 'recovering';
  renderBloom();
}

function renderBloom() {
  if (!el.sessionBloom) return;
  const photos = state.session?.photos || [];
  const total = photos.length;
  el.sessionBloom.hidden = total === 0 || state.cropMode;
  if (!total || state.cropMode) return;
  const decided = photos.filter((p) => p.decision && p.decision !== 'undecided').length;
  const t = Math.max(0, Math.min(1, decided / total)) * 4;
  for (let i = 0; i < 5; i += 1) {
    const opacity = Math.max(0, 1 - Math.abs(t - i));
    el.sessionBloom.style.setProperty(`--s${i + 1}`, opacity.toFixed(3));
  }
}

/**
 * The current photo's EXIF summary (§3.1) as one dim line at the foot of the
 * stage: it never takes layout space from the photo, and the crop editor hides
 * it so the handles stay unobstructed.
 */
function renderExif(photo, cropping) {
  const text = photo && !cropping ? exifLine(photo.exif) : '';
  el.cullExif.textContent = text;
  el.cullExif.hidden = !text;
}

/**
 * `FUJIFILM X-T5 · 23mm · f/1.4 · 1/250s · ISO 640`, with every field the host
 * has not derived left out; empty when it has no EXIF for the photo yet.
 */
function exifLine(exif) {
  if (!exif || typeof exif !== 'object') return '';
  const parts = [];
  const make = typeof exif.make === 'string' ? exif.make.trim() : '';
  const model = typeof exif.model === 'string' ? exif.model.trim() : '';
  if (model) {
    // "FUJIFILM X-T5", never "FUJIFILM FUJIFILM X-T5".
    parts.push(make && !model.toUpperCase().startsWith(make.toUpperCase()) ? `${make} ${model}` : model);
  } else if (make) {
    parts.push(make);
  }
  const focal = Number(exif.focal_length_mm);
  if (Number.isFinite(focal) && focal > 0) {
    parts.push(`${Number.isInteger(focal) ? focal : Number(focal.toFixed(1))}mm`);
  }
  const aperture = Number(exif.f_number);
  if (Number.isFinite(aperture) && aperture > 0) {
    parts.push(`f/${Number.isInteger(aperture) ? aperture : Number(aperture.toFixed(1))}`);
  }
  const exposure = typeof exif.exposure_time === 'string' ? exif.exposure_time.trim() : '';
  if (exposure) parts.push(`${exposure}s`);
  const iso = Number(exif.iso);
  if (Number.isFinite(iso) && iso > 0) parts.push(`ISO ${iso}`);
  return parts.join(' · ');
}

function renderFilters() {
  for (const btn of document.querySelectorAll('.filter-btn[data-filter]')) {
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
  if (el.stageImg.dataset.src !== url || state.previewFailedUrl === url) {
    state.previewFailedUrl = null;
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

async function fetchPreviewObjectUrl(url, attempt = 0, { background = false } = {}) {
  const token = state.token;
  const authGen = state.authGen;
  if (!token || !url) return;
  if (cachedObjectUrl(url)) return;
  const inFlight = preloadFetches.get(url);
  if (inFlight) {
    if (!background) {
      await inFlight;
      const ready = cachedObjectUrl(url);
      if (ready && authGen === state.authGen && el.stageImg.dataset.src === url) {
        state.previewFailedUrl = null;
        el.stageImg.src = ready;
      }
    }
    return;
  }
  const job = (async () => {
    try {
      const response = await fetch(url, {
        headers: { Authorization: `Bearer ${token}` },
        credentials: 'same-origin',
      });
      if (authGen !== state.authGen) return;
      if (response.status === 401) {
        unpair({ revoked: true, expectedToken: token });
        return;
      }
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      const objectUrl = URL.createObjectURL(await response.blob());
      const decoded = new Image();
      decoded.decoding = 'async';
      decoded.src = objectUrl;
      if (decoded.decode) decoded.decode().catch(() => {});
      rememberObjectUrl(url, objectUrl, decoded);
      if (el.stageImg.dataset.src === url) {
        state.previewFailedUrl = null;
        el.stageImg.src = objectUrl;
      }
    } catch {
      if (authGen !== state.authGen) return;
      if (!background && attempt < 1) {
        preloadFetches.delete(url);
        return fetchPreviewObjectUrl(url, attempt + 1);
      }
      if (!background && el.stageImg.dataset.src === url) {
        state.previewFailedUrl = url;
        setStageMessage('Preview unavailable.');
      }
    } finally {
      if (preloadFetches.get(url) === job) preloadFetches.delete(url);
    }
  })();
  preloadFetches.set(url, job);
  return job;
}

function rememberObjectUrl(url, objectUrl, image = null) {
  const entry = preloads.get(url) || {};
  if (entry.objectUrl && entry.objectUrl !== objectUrl) URL.revokeObjectURL(entry.objectUrl);
  preloads.set(url, { ...entry, objectUrl, ...(image ? { image } : {}) });
  trimPreloads();
}

/** The preload map is the cap for both preloaded images and page-fetched blobs. */
function trimPreloads() {
  while (preloads.size > 16) {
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
  if (!photo || state.cropMode || readOnly() || !previewReady()) return;
  cancelStageDrag();
  state.cropMode = true;
  state.draft = {
    stem: photo.stem,
    crop: photo.crop ? { ...photo.crop } : { x: 0, y: 0, w: 1, h: 1 },
    tilt: photo.tilt || 0,
    aspect: 'free',
    baseCrop: photo.crop ? { ...photo.crop } : null,
    baseTilt: photo.tilt || 0,
    baseRotation: photo.rotation || 0,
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
 * Leave crop mode. `apply` commits only the fields that really changed relative
 * to the draft's opening snapshot, each with its own stamp, so straightening a
 * photo never overwrites a crop edited elsewhere (or the other way round).
 */
function exitCropMode({ apply = false } = {}) {
  if (!state.cropMode) return;
  const draft = state.draft;
  const photo = currentPhoto();
  closeCropEditor();

  if (apply && draft && photo && draft.stem === photo.stem && !readOnly()) {
    const crop = normalizeCrop(draft.crop);
    const tilt = normalizeTilt(draft.tilt);
    const cropChanged = !sameCrop(crop, draft.baseCrop);
    const tiltChanged = Math.abs(tilt - (draft.baseTilt || 0)) > 1e-9;
    if (cropChanged) {
      photo.crop = crop;
      commit(photo.stem, 'crop', crop);
    }
    if (tiltChanged) {
      photo.tilt = tilt;
      commit(photo.stem, 'tilt', tilt);
    }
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
  el.cropLayer.addEventListener('lostpointercapture', end);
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
  const offsets = controlled ? [1, 2, 3, -1, -2] : [1, 2, -1];
  for (const offset of offsets) {
    const photo = list[index + offset];
    if (!photo || !photo.preview) continue;
    const url = photo.preview;
    const entry = preloads.get(url);
    if (entry && (entry.image || entry.objectUrl)) {
      // Refresh LRU position so nearby photos stay hot while stepping.
      preloads.delete(url);
      preloads.set(url, entry);
      continue;
    }
    if (!controlled) {
      fetchPreviewObjectUrl(url, 0, { background: true });
      continue;
    }
    const image = new Image();
    image.decoding = 'async';
    image.src = url;
    if (image.decode) image.decode().catch(() => {});
    preloads.set(url, { image });
  }
  trimPreloads();
}

// ------------------------------------------------------------------ actions

function decide(value) {
  const photo = currentPhoto();
  if (!photo || state.cropMode || readOnly()) return;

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
  cancelStageDrag();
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
  if (!photo || state.cropMode || readOnly()) return;
  const rotation = ((Number(photo.rotation) || 0) + 1) % 4;
  photo.rotation = rotation;
  fitStage();
  updateTopbar();
  commit(photo.stem, 'rotation', rotation);
}

async function commit(stem, field, value) {
  const id = state.id;
  if (!id || readOnly()) return;
  const key = store.changeKey(id, stem, field);
  const pKey = pendingKey(stem, field);
  const at = nextStamp(key);
  state.pending.set(pKey, { value, at });
  try {
    await store.putChange({ date: id, stem, field, value, at });
    state.sync?.kick();
  } catch (err) {
    console.error('outbox write failed', err);
    // Roll back only this failed version so a non-durable edit is not shown as saved.
    const current = state.pending.get(pKey);
    if (current && current.at === at && sameValue(current.value, value)) {
      state.pending.delete(pKey);
      recomputeSession();
    }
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

function dropPendingRecords(removed) {
  let droppedAny = false;
  for (const rec of removed || []) {
    if (!rec || rec.date !== state.id) continue;
    const pKey = pendingKey(rec.stem, rec.field);
    const current = state.pending.get(pKey);
    if (current && current.at === rec.at && sameValue(current.value, rec.value)) {
      state.pending.delete(pKey);
      droppedAny = true;
    }
  }
  if (droppedAny) recomputeSession();
}

/**
 * Another tab resolved outbox records: rebuild this session's pending overlay
 * from IndexedDB, the shared source of truth, so nothing stays projected that
 * the store no longer holds (and nothing the store holds is lost).
 */
async function reconcilePendingWithStore() {
  const id = state.id;
  const authGen = state.authGen;
  if (!id) return;
  let records;
  try {
    records = (await store.allPending()).filter((rec) => rec.date === id && !rec.parked);
  } catch {
    return;
  }
  if (authGen !== state.authGen || id !== state.id) return;
  const next = new Map();
  for (const rec of records) next.set(pendingKey(rec.stem, rec.field), { value: rec.value, at: rec.at });
  let changed = next.size !== state.pending.size;
  for (const [key, value] of next) {
    const current = state.pending.get(key);
    if (!current || current.at !== value.at || !sameValue(current.value, value.value)) changed = true;
  }
  if (!changed) return;
  state.pending = next;
  recomputeSession();
}

function adoptFromSync(id, body, removedRecords, seq) {
  dropPendingRecords(removedRecords);
  if (state.view === 'cull' && state.id === id && state.session) {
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

async function pollOnce({ force = false } = {}) {
  if (!force && !el.finalizeSheet.hidden) return; // the open sheet shows a snapshot
  if (state.polling || !state.api || state.view !== 'cull' || !state.id || state.sessionClosed) return;
  if (document.visibilityState !== 'visible') return;
  state.polling = true;
  const serial = state.serial;
  const authGen = state.authGen;
  const token = state.token;
  const seq = ++state.fetchSeq;
  try {
    const body = await state.api.session(state.id);
    if (serial !== state.serial || authGen !== state.authGen) return;
    if (state.view !== 'cull' || state.id !== body.id) return;
    state.unreachable = false;
    renderSync();
    if (!state.session || body.rev !== state.session.rev || bodyStatus(body) !== state.sessionStatus) {
      applySession(body, { initial: !state.session, seq });
    } else if (state.previewFailedUrl) {
      renderPhoto();
    }
  } catch (err) {
    if (serial !== state.serial || authGen !== state.authGen) return;
    if (err instanceof ApiError && err.status === 401) {
      unpair({ revoked: true, expectedToken: token });
    } else if (
      err instanceof ApiError &&
      (err.status === 404 || err.status === 410 || (err.status === 409 && err.finalized))
    ) {
      markSessionClosed(
        err.finalized || err.status === 410 ? 'This session was finalized.' : 'This session is no longer available.',
      );
    } else if (err instanceof ApiError && err.status === 0) {
      state.unreachable = true;
      renderSync();
    }
    /* everything else: keep the local state, the outbox retries on its own */
  } finally {
    state.polling = false;
  }
}

// ------------------------------------------------------------ live updates

/** The open session's status, normalized for a host that predates it. */
function bodyStatus(body) {
  return body && typeof body.status === 'string' ? body.status : '';
}

/**
 * `GET /api/events` names what changed and nothing more (§3.1), so every event
 * becomes one debounced refetch of the view that shows it. `immich_updated`
 * carries the queue depth itself, so it only updates the failed-upload notice.
 */
function onLiveEvent(name, data) {
  if (name === 'immich_updated') {
    state.immichEpoch += 1;
    return renderImmich(data);
  }
  if (name !== 'session_updated' && name !== 'upload_progress' && name !== 'session_finalized') return;
  const id = typeof data.id === 'string' ? data.id : '';
  if (state.view === 'cull' && state.id && id && id !== state.id) return; // nothing on screen changed
  if (name === 'session_finalized' && state.view === 'cull' && state.id === id) {
    markSessionClosed('This session was finalized.');
    return;
  }
  scheduleLiveRefresh();
}

function scheduleLiveRefresh() {
  if (state.liveTimer) return; // already about to refetch
  state.liveTimer = setTimeout(runLiveRefresh, LIVE_DEBOUNCE_MS);
}

function runLiveRefresh() {
  state.liveTimer = 0;
  if (!state.api) return;
  if (state.view === 'cull' && state.id && !state.sessionClosed) {
    pollOnce({ force: true }); // the sheet, a hidden tab and a closed session still say no
  } else if (state.view === 'sessions') {
    loadSessions({ silent: true });
  }
}

// ----------------------------------------------------------------- gestures

const drag = { active: false, id: 0, x0: 0, y0: 0, dx: 0, dy: 0, axis: null, t0: 0, session: null, stem: null };

function cancelStageDrag() {
  if (!drag.active) return;
  drag.active = false;
  drag.session = null;
  drag.stem = null;
  endDrag();
}

const activePointers = new Set();

function wireStageGestures() {
  const release = (event) => activePointers.delete(event.pointerId);
  el.stage.addEventListener('pointerdown', (event) => {
    activePointers.add(event.pointerId);
    if (activePointers.size > 1) {
      // A second finger (pinch, accidental palm) cancels the swipe outright.
      cancelStageDrag();
      return;
    }
    if (state.cropMode || readOnly()) return; // the crop handles own the stage
    if (drag.active) return;
    const photo = currentPhoto();
    if (!photo) return;
    if (event.pointerType === 'mouse' && event.button !== 0) return;
    drag.active = true;
    drag.id = event.pointerId;
    drag.x0 = event.clientX;
    drag.y0 = event.clientY;
    drag.dx = 0;
    drag.dy = 0;
    drag.axis = null;
    drag.t0 = performance.now();
    drag.session = state.id;
    drag.stem = photo.stem;
    el.frame.classList.remove('animate');
    try {
      el.stage.setPointerCapture(event.pointerId);
    } catch {
      /* not fatal */
    }
  });

  el.stage.addEventListener('pointermove', (event) => {
    if (!drag.active || event.pointerId !== drag.id) return;
    if (state.view !== 'cull' || state.id !== drag.session || currentPhoto()?.stem !== drag.stem) {
      cancelStageDrag();
      return;
    }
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
    const { dx, dy, axis, session, stem } = drag;
    drag.active = false;
    drag.session = null;
    drag.stem = null;
    endDrag();
    if (state.view !== 'cull' || state.cropMode || readOnly()) return;
    if (session !== state.id || stem !== currentPhoto()?.stem) return;
    if (axis === 'x' && Math.abs(dx) >= swipeThreshold()) {
      decide(dx > 0 ? 'keep' : 'reject');
    } else if (axis === 'y' && Math.abs(dy) >= SWIPE_NAV) {
      step(dy < 0 ? 1 : -1);
    }
  };

  const cancelOwn = (event) => {
    if (drag.active && event.pointerId === drag.id) cancelStageDrag();
  };
  el.stage.addEventListener('pointerup', (event) => {
    release(event);
    end(event);
  });
  el.stage.addEventListener('pointercancel', (event) => {
    release(event);
    cancelOwn(event);
  });
  el.stage.addEventListener('lostpointercapture', (event) => {
    release(event);
    cancelOwn(event);
  });

  el.stageImg.addEventListener('load', () => {
    state.previewFailedUrl = null;
    fitStage();
    updateTopbar(); // the crop button needs the preview's pixel size
  });
  el.stageImg.addEventListener('error', () => {
    const url = el.stageImg.dataset.src;
    if (!url) return;
    // The worker path failed (e.g. it had no token yet): retry through fetch().
    if (cachedObjectUrl(url) === el.stageImg.src) {
      state.previewFailedUrl = url;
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

  if (!el.finalizeSheet.hidden) {
    // The sheet owns the keyboard: no shortcut confirms; Enter/Space press only the focused sheet button.
    if (event.key === 'Escape') {
      event.preventDefault();
      closeFinalizeSheet();
    }
    return;
  }

  if (state.cropMode) {
    // Let focused buttons/inputs handle Enter/Space natively so pressing Enter
    // on Cancel does not accidentally Apply the draft.
    const tag = event.target && event.target.tagName;
    const interactive = tag === 'BUTTON' || tag === 'INPUT' || tag === 'SELECT' || tag === 'A';
    if (interactive && (event.key === 'Enter' || event.key === ' ')) return;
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
    // `ready` never settles when the first install fails (e.g. offline
    // precache); boot must not hang on it.
    const ready = await Promise.race([
      navigator.serviceWorker.ready.then(() => true),
      new Promise((resolve) => setTimeout(() => resolve(false), 5000)),
    ]);
    if (ready && !navigator.serviceWorker.controller) {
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

// ------------------------------------------------------- server Finalize

/** Counts of the session as this device shows it, pending local edits included. */
function sessionCounts() {
  return countDecisions(state.session ? state.session.photos : []);
}

function countDecisions(photos) {
  const counts = { keep: 0, reject: 0, undecided: 0, total: 0 };
  for (const photo of photos) {
    counts.total += 1;
    if (photo.decision === 'keep') counts.keep += 1;
    else if (photo.decision === 'reject') counts.reject += 1;
    else counts.undecided += 1;
  }
  return counts;
}

function sameCounts(a, b) {
  return a.keep === b.keep && a.reject === b.reject && a.undecided === b.undecided;
}

function renderFinalizeCounts({ keep, reject, undecided }) {
  el.finCounts.textContent = '';
  el.finCounts.append(
    countSpan('keep', keep),
    countSpan('reject', reject),
    countSpan('undecided', undecided),
  );
}

/** Shows `counts` in the sheet; they are what a confirm tap agrees to. */
function showFinalizePlan(counts) {
  state.finCounts = counts;
  renderFinalizeCounts(counts);
  if (counts.undecided > 0) {
    el.finBody.textContent =
      `${counts.undecided} photo${counts.undecided === 1 ? ' is' : 's are'} still undecided. ` +
      'The server only finalizes a session where every photo is kept or rejected.';
  } else {
    el.finBody.textContent =
      `The server moves ${counts.keep} keeper${counts.keep === 1 ? '' : 's'} to its archive and ` +
      `${counts.reject} reject${counts.reject === 1 ? '' : 's'} to its trash folder, which it ` +
      'empties after its retention period. The session leaves the inbox. ' +
      'This cannot be undone from the app.';
  }
  // Parked edits for this date are never sent, so a finalize that looks fully
  // decided is not: say so in the confirmation that lists what will move.
  const parked = parkedForSession().length;
  if (parked > 0) {
    el.finBody.textContent +=
      ` ${parked} offline edit${parked === 1 ? '' : 's'} for this date couldn’t be matched ` +
      'to a session and will not be sent.';
  }
  el.finConfirm.disabled = counts.undecided > 0;
}

function openFinalizeSheet() {
  if (!state.canFinalize || !state.session || readOnly() || state.cropMode) return;
  cancelStageDrag();
  stopPoll(); // the sheet shows a snapshot; polling resumes when it closes
  el.finDate.textContent = state.date;
  el.finError.hidden = true;
  el.finCancel.textContent = 'Cancel';
  el.finConfirm.hidden = false;
  showFinalizePlan(sessionCounts());
  el.finalizeSheet.hidden = false;
  el.viewCull.inert = true; // Keep / Reject behind the sheet take no keys or taps
  el.finCancel.focus();
}

function hideFinalizeSheet() {
  el.finalizeSheet.hidden = true;
  el.viewCull.inert = false;
}

function closeFinalizeSheet() {
  if (state.finalizing || !el.finalizeSheet || el.finalizeSheet.hidden) return;
  hideFinalizeSheet();
  if (state.view === 'cull' && !state.sessionClosed) startPoll();
}

function showFinalizeError(message) {
  el.finError.textContent = message;
  el.finError.hidden = false;
}

/**
 * Reads the session straight from the server (pollOnce may be busy and skip),
 * adopts it, and returns the server's own counts — what Finalize would move.
 */
async function fetchServerCounts(id, stale) {
  const seq = ++state.fetchSeq;
  const body = await state.api.session(id);
  if (stale()) return null;
  if (state.view === 'cull' && state.id === body.id) {
    state.unreachable = false;
    applySession(body, { seq });
  }
  return countDecisions(
    (Array.isArray(body.photos) ? body.photos : []).map((photo) => ({ decision: photo.decision })),
  );
}

async function confirmFinalize() {
  if (state.finalizing || !state.api || !state.id || readOnly() || !state.finCounts) return;
  const id = state.id;
  const label = state.date || id;
  const serial = state.serial;
  const authGen = state.authGen;
  const token = state.token;
  const shown = state.finCounts; // what the user just agreed to
  // The user left this session (history back) or unpaired while it ran.
  const stale = () => serial !== state.serial || authGen !== state.authGen;
  let phase = 'sync'; // sync -> verify -> finalize: only `finalize` can have moved anything
  let lockConfirm = false; // the outcome needs a look before another attempt
  state.finalizing = true;
  el.finConfirm.disabled = true;
  el.finCancel.disabled = true;
  el.finError.hidden = true;
  el.finConfirm.textContent = 'Syncing…';
  updateTopbar();
  try {
    // The server finalizes what it has: every local decision must be there first.
    const left = state.sync ? await state.sync.settle(id) : 0;
    if (stale()) return;
    if (left !== 0) {
      const parked = parkedForSession().length;
      const parkedNote =
        parked > 0
          ? ` ${parked} parked offline edit${parked === 1 ? '' : 's'} for this date will never be sent.`
          : '';
      showFinalizeError(
        (left > 0
          ? `${left} change${left === 1 ? '' : 's'} on this device ${left === 1 ? 'has' : 'have'} not reached the server yet. Nothing was finalized; try again once synced.`
          : 'Sync stopped. Nothing was finalized.') + parkedNote,
      );
      return;
    }
    // settle() can drop a rejected change, and another device or the Mac can
    // change a decision while the sheet is open: compare with the server now.
    phase = 'verify';
    el.finConfirm.textContent = 'Checking…';
    const now = await fetchServerCounts(id, stale);
    if (!now) return;
    if (!sameCounts(now, shown)) {
      showFinalizePlan(now);
      showFinalizeError(
        'The counts changed on the server since this sheet opened. Nothing was finalized; ' +
          (now.undecided > 0 ? 'decide the remaining photos first.' : 'check them and tap Finalize again.'),
      );
      return;
    }
    phase = 'finalize';
    el.finConfirm.textContent = 'Finalizing…';
    const summary = await state.api.finalize(id);
    const total = num(summary && summary.total);
    const keep = num(summary && summary.keep);
    const reject = num(summary && summary.reject);
    const text =
      `Finalized ${total} photo${total === 1 ? '' : 's'}: ` +
      `${keep} moved to the archive, ${reject} to the server’s trash.`;
    if (authGen !== state.authGen) return;
    state.sessions = state.sessions.filter((entry) => entry.id !== id);
    if (stale()) {
      toast(`${label}: ${text}`);
      if (state.view === 'sessions') loadSessions({ silent: true });
      return;
    }
    renderFinalizeCounts({ keep, reject, undecided: num(summary && summary.undecided) });
    el.finBody.textContent = text;
    el.finConfirm.hidden = true;
    el.finCancel.textContent = 'Done';
    markSessionClosed('This session was finalized.');
  } catch (err) {
    if (authGen !== state.authGen) return;
    const status = err instanceof ApiError ? err.status : -1;
    if (status === 401) {
      unpair({ revoked: true, expectedToken: token });
      return;
    }
    let reason;
    if (phase !== 'finalize') {
      reason = status === 0
        ? 'Can’t reach the server. Nothing was finalized.'
        : `Couldn’t check the session: ${err.message}. Nothing was finalized.`;
    } else if (status === 0 || status === -1) {
      // The request may have reached the server and run; a retry would 404 then.
      lockConfirm = true;
      reason =
        'No answer from the server, so whether this session was finalized is unknown. ' +
        'Go back and reopen it to check.';
    } else if (status === 500) {
      // A failed move can leave photos half moved, with a recovery record.
      lockConfirm = true;
      reason =
        `Finalize failed on the server: ${err.message}. Some photos may already have moved; ` +
        'check the server log and the session’s recovery record before trying again.';
    } else {
      // 409 undecided / still arriving / collision / locked, 404, 400:
      // the server's own words say why.
      reason = `Not finalized: ${err.message}`;
    }
    if (stale()) {
      toast(`${label}: ${reason}`);
      return;
    }
    showFinalizeError(reason);
    if (status === 404 || status === 410 || (status === 409 && err.finalized)) {
      markSessionClosed(
        err.finalized || status === 410 ? 'This session was finalized.' : 'This session is no longer available.',
      );
    } else if (status === 409) {
      // Show what the server sees now (e.g. a photo reset to undecided elsewhere).
      try {
        const now = await fetchServerCounts(id, stale);
        if (now && !stale()) showFinalizePlan(now);
      } catch (refreshErr) {
        if (
          !stale() &&
          refreshErr instanceof ApiError &&
          (refreshErr.status === 404 || refreshErr.status === 410 || refreshErr.finalized)
        ) {
          markSessionClosed(
            refreshErr.finalized || refreshErr.status === 410
              ? 'This session was finalized.'
              : 'This session is no longer available.',
          );
        }
        /* otherwise keep the refusal text; the counts stay as they were */
      }
    }
  } finally {
    state.finalizing = false;
    el.finCancel.disabled = false;
    el.finConfirm.textContent = 'Finalize';
    if (stale() || state.view !== 'cull') {
      hideFinalizeSheet();
    } else {
      el.finConfirm.disabled =
        lockConfirm || readOnly() || !state.finCounts || state.finCounts.undecided > 0;
      updateTopbar();
    }
  }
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
