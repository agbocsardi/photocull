// Outbox flusher. Every cull change is written to IndexedDB first, then POSTed
// in per-session batches. The server merge rule makes replays idempotent, so a
// batch that 409s or dies on the network is simply retried later.
//
// An outbox written by an older page is keyed by the session's display date
// while every route is keyed by the session id. `migrateLegacy` re-keys what
// maps unambiguously before anything is flushed, and parks what does not: an
// unsent edit is never posted to an id it does not belong to, and never deleted
// because that id answered 404.

import { ApiError } from './api.js';
import * as store from './store.js';

const FIRST_DELAY = 2000;
const MAX_DELAY = 60000;
const MAX_BATCH_CHANGES = 500;
const MAX_BATCH_BYTES = 900_000;

/** A legacy outbox key: `YYYY-MM-DD` or `undated`, never a session id (a UUID). */
function legacyKey(value) {
  return typeof value === 'string' && (/^\d{4}-\d{2}-\d{2}$/.test(value) || value === 'undated');
}

export class Sync {
  constructor({ api, seq, onStatus, onSession, onAuthError, onDropped, onPeerSync }) {
    this.api = api;
    this.seq = seq || null; // numbers a request at its start; lets callers drop stale bodies
    this.onStatus = onStatus || (() => {});
    this.onSession = onSession || (() => {});
    this.onAuthError = onAuthError || (() => {});
    this.onDropped = onDropped || (() => {});
    this.onPeerSync = onPeerSync || (() => {});

    this.pending = 0;
    // `offline` is the indicator only: reaching the host or not is decided by
    // the request itself, so a retry is never blocked by a stale guess.
    this.offline = !navigator.onLine;
    this.limited = false;
    this.disposed = false;

    this.busy = false;
    this.running = Promise.resolve(); // the flush pass in progress, for settle()
    this.queued = false;
    this.backoff = FIRST_DELAY;
    this.timer = 0;
    this.retryTimer = 0;
    this.migrated = false; // the date-keyed outbox upgrade has run
    this.migrating = null;

    this._onOnline = () => {
      if (this.disposed) return;
      this.offline = false;
      this.backoff = FIRST_DELAY;
      this.publish();
      this.kick();
    };
    this._onOffline = () => {
      if (this.disposed) return;
      this.offline = true;
      this.publish();
    };
    addEventListener('online', this._onOnline);
    addEventListener('offline', this._onOffline);

    this.channel = typeof BroadcastChannel === 'function' ? new BroadcastChannel('photocull-sync') : null;
    if (this.channel) {
      this.channel.onmessage = (event) => {
        if (this.disposed || !event.data) return;
        if (event.data.type === 'resolved') {
          this.onPeerSync(event.data.records || []);
          this.refresh();
        }
      };
    }
  }

  dispose() {
    this.disposed = true;
    clearTimeout(this.timer);
    clearTimeout(this.retryTimer);
    this.timer = 0;
    this.retryTimer = 0;
    removeEventListener('online', this._onOnline);
    removeEventListener('offline', this._onOffline);
    if (this.channel) {
      this.channel.close();
      this.channel = null;
    }
  }

  publish() {
    if (this.disposed) return;
    this.onStatus({ pending: this.pending, offline: this.offline, limited: this.limited });
  }

  async refresh() {
    if (this.disposed) return 0;
    const pending = await store.pendingCount();
    if (this.disposed) return 0;
    this.pending = pending;
    this.publish();
    return this.pending;
  }

  /**
   * Upgrade step for an outbox keyed by date. For every record whose key is
   * date-shaped, ask the host for its sessions and re-key the record when exactly
   * one open session has that date. Zero candidates (the host has not opened
   * that folder yet) keep the record and retry on the next flush; several (two
   * shoots on the same day) park it, because a guess could file an edit under
   * another shoot's photo.
   *
   * Runs before every flush while any date-keyed record is left, and only while
   * it can reach the host: a failure leaves every record as it was.
   */
  async migrateLegacy() {
    if (this.migrated) return true;
    if (this.migrating) return this.migrating;
    if (this.disposed || !this.api) return false;
    const run = (async () => {
      const legacy = (await store.allPending()).filter((rec) => !rec.parked && legacyKey(rec.date));
      if (!legacy.length) {
        this.migrated = true;
        return true;
      }
      let sessions;
      try {
        sessions = await this.api.sessions();
      } catch {
        return false; // offline or unauthorized: try again on the next flush
      }
      if (this.disposed) return false;
      const byDate = new Map();
      for (const session of sessions) {
        if (!session || typeof session.date !== 'string' || typeof session.id !== 'string') continue;
        if (!byDate.has(session.date)) byDate.set(session.date, []);
        byDate.get(session.date).push(session.id);
      }
      let rekeyed = 0;
      let parked = 0;
      let waiting = 0;
      for (const rec of legacy) {
        const candidates = byDate.get(rec.date) || [];
        if (candidates.length === 1) {
          // A record an older page rewrote while we looked is left for the next
          // pass rather than counted as done.
          if (await store.rekeyChange(rec, candidates[0])) rekeyed += 1;
          else waiting += 1;
        } else if (candidates.length > 1) {
          if (await store.parkChange(rec)) parked += 1;
        } else {
          waiting += 1;
        }
      }
      if (rekeyed || parked) {
        console.info(`outbox: re-keyed ${rekeyed} date-keyed change(s), parked ${parked} ambiguous`);
        await this.refresh();
      }
      // Nothing left to resolve: every date-keyed record found its session. A
      // record whose date has no session yet keeps the migration running so the
      // next flush retries it, but it is never sent until then.
      this.migrated = waiting === 0;
      return true;
    })();
    this.migrating = run;
    try {
      return await run;
    } finally {
      this.migrating = null;
    }
  }

  /** Ask for a flush soon (coalesces bursts of edits). */
  kick() {
    if (this.disposed) return;
    clearTimeout(this.timer);
    this.timer = setTimeout(() => this.flush(), 100);
  }

  schedule(delay) {
    if (this.disposed) return;
    clearTimeout(this.retryTimer);
    this.retryTimer = setTimeout(() => this.flush(), delay);
  }

  broadcastResolved(records) {
    if (this.channel && records && records.length) {
      try {
        this.channel.postMessage({ type: 'resolved', records });
      } catch {
        /* ignore closed channel */
      }
    }
  }

  chunkGroup(group) {
    const chunks = [];
    let current = [];
    let bytes = 16; // {"changes":[]}
    for (const rec of group) {
      const wire = { stem: rec.stem, field: rec.field, value: rec.value, at: rec.at };
      const size = JSON.stringify(wire).length + 1;
      if (current.length > 0 && (current.length >= MAX_BATCH_CHANGES || bytes + size > MAX_BATCH_BYTES)) {
        chunks.push(current);
        current = [];
        bytes = 16;
      }
      current.push(rec);
      bytes += size;
    }
    if (current.length) chunks.push(current);
    return chunks;
  }

  async sendChunk(date, chunk) {
    if (this.disposed) return { status: 'stopped' };
    const changes = chunk.map(({ stem, field, value, at }) => ({ stem, field, value, at }));
    const seq = this.seq ? this.seq() : 0;
    // Only the request itself decides "offline": a local IndexedDB failure
    // below must surface as an error, not be mistaken for a network drop.
    let body;
    let err = null;
    try {
      body = await this.api.changes(date, changes);
    } catch (e) {
      err = e;
    }
    if (this.disposed) return { status: 'stopped' };
    if (!err) {
      this.backoff = FIRST_DELAY;
      this.limited = false;
      this.offline = false;
      const removed = await store.resolveSent(chunk);
      if (this.disposed) return { status: 'stopped' };
      this.broadcastResolved(removed);
      await this.refresh();
      if (this.disposed) return { status: 'stopped' };
      this.onSession(date, body, removed, seq);
      return { status: 'ok' };
    }
    if (!(err instanceof ApiError)) {
      this.offline = true;
      return { status: 'retry' };
    }
    if (err.status === 401) {
      this.onAuthError();
      return { status: 'auth' };
    }
    if (err.status === 410) {
      // v2 (ARCHITECTURE.md §3.1): the session is finalized and takes no edits, ever.
      return this.dropChunk(date, chunk, err.message, true);
    }
    if (err.status === 409) {
      // Session locked (finalizing or recovering): retry later.
      this.limited = true;
      this.publish();
      return { status: 'retry' };
    }
    if (err.status === 0 || err.status >= 500 || err.status === 413) {
      this.offline = err.status === 0;
      this.publish();
      return { status: 'retry' };
    }
    if (err.status === 404) {
      // A 404 can mean two things: this session does not exist on the host (an
      // id from a library rebuilt under us, or a record the old page filed
      // under a date) or the batch names a stem the session no longer has.
      // Deleting an edit whose session is merely unknown would lose it, so ask
      // before dropping anything.
      const known = await this.sessionKnown(date);
      if (this.disposed) return { status: 'stopped' };
      if (known === null) return { status: 'retry' }; // could not ask: keep the edits
      if (!known) return this.parkChunk(date, chunk, err.message);
    }
    if ((err.status === 400 || err.status === 404) && chunk.length > 1) {
      // Isolate bad record(s) (or a stem the host no longer has) without
      // discarding valid edits in the same batch.
      const mid = Math.floor(chunk.length / 2);
      const left = await this.sendChunk(date, chunk.slice(0, mid));
      if (left.status === 'auth' || left.status === 'stopped') return left;
      if (left.status === 'finalized') {
        // The whole date is gone: the right half cannot land either.
        return this.dropChunk(date, chunk.slice(mid), 'session finalized', true);
      }
      const right = await this.sendChunk(date, chunk.slice(mid));
      if (right.status === 'auth' || right.status === 'stopped' || right.status === 'finalized') return right;
      return left.status === 'retry' || right.status === 'retry' ? { status: 'retry' } : { status: 'ok' };
    }
    // Single invalid 400 record or 404 (session/stem gone): drop only this chunk.
    return this.dropChunk(date, chunk, err.message, false);
  }

  /**
   * Whether the host knows session `id`: `true`/`false`, or `null` when the
   * question could not be answered (offline, unauthorized). Only a 404 asks,
   * so this is one extra list request in a rare case.
   */
  async sessionKnown(id) {
    if (!this.api) return null;
    let sessions;
    try {
      sessions = await this.api.sessions();
    } catch {
      return null;
    }
    return sessions.some((session) => session && session.id === id);
  }

  /**
   * Keep a chunk whose session id the host does not know: parked records are
   * never sent again and never deleted, so an unsent edit is not thrown away
   * because a route answered 404. The UI stops showing them as pending, since
   * nothing will deliver them.
   */
  async parkChunk(date, chunk, message) {
    const parkedRecords = [];
    for (const rec of chunk) {
      if (await store.parkChange(rec)) parkedRecords.push(rec);
    }
    if (this.disposed) return { status: 'stopped' };
    this.broadcastResolved(parkedRecords);
    await this.refresh();
    if (this.disposed) return { status: 'stopped' };
    this.onDropped({ date, count: chunk.length, message, removed: parkedRecords, finalized: false });
    return { status: 'dropped' };
  }

  async dropChunk(date, chunk, message, finalized) {
    const removed = await store.resolveSent(chunk);
    if (this.disposed) return { status: 'stopped' };
    this.broadcastResolved(removed);
    await this.refresh();
    if (this.disposed) return { status: 'stopped' };
    this.onDropped({ date, count: chunk.length, message, removed, finalized });
    return { status: finalized ? 'finalized' : 'dropped' };
  }

  /**
   * Send everything queued now and report what is still waiting for `date`:
   * waits out a pass already running, then runs one more. Server Finalize
   * calls this so the host sees every local change before it moves photos.
   */
  async settle(date) {
    if (this.disposed) return -1;
    clearTimeout(this.timer);
    if (this.running) await this.running;
    if (this.disposed) return -1;
    await this.flush();
    if (this.disposed) return -1;
    // Only what can still be delivered counts: a parked or date-keyed record
    // will never reach `date`, so it must not block a finalize forever.
    return store.flushable(await store.allPending())
      .filter((rec) => rec.date === date && !legacyKey(rec.date)).length;
  }

  flush() {
    if (this.disposed) return Promise.resolve();
    if (this.busy) {
      this.queued = true;
      return this.running;
    }
    this.running = this.runFlush();
    return this.running;
  }

  async runFlush() {
    this.busy = true;
    this.queued = false;
    try {
      // An outbox written by an older page is keyed by date: re-key it onto the
      // session ids before anything is posted, and never send what is left.
      await this.migrateLegacy();
      if (this.disposed) return;
      const records = store.flushable(await store.allPending())
        .filter((rec) => !legacyKey(rec.date));
      if (this.disposed) return;
      this.pending = records.length;
      this.publish();
      if (!records.length) return;

      const byDate = new Map();
      for (const rec of records) {
        if (!byDate.has(rec.date)) byDate.set(rec.date, []);
        byDate.get(rec.date).push(rec);
      }

      let retry = false;
      for (const [date, group] of byDate) {
        if (this.disposed) return;
        group.sort((a, b) => a.at - b.at);
        const chunks = this.chunkGroup(group);
        for (const chunk of chunks) {
          const outcome = await this.sendChunk(date, chunk);
          if (outcome.status === 'auth' || outcome.status === 'stopped') return;
          if (outcome.status === 'retry') {
            retry = true;
            break; // move on to next date; retry this date later
          }
          if (outcome.status === 'finalized') {
            // Drop any remaining chunks for this finalized date too.
            const rest = chunks.slice(chunks.indexOf(chunk) + 1).flat();
            if (rest.length) {
              const dropped = await this.dropChunk(date, rest, 'session finalized', true);
              if (dropped.status === 'stopped') return;
            }
            break;
          }
        }
      }
      if (retry && !this.disposed) this.schedule(this.nextDelay());
    } finally {
      this.busy = false;
      if (!this.disposed) {
        await this.refresh();
        if (this.queued) this.kick();
      }
    }
  }

  nextDelay() {
    const delay = this.backoff;
    this.backoff = Math.min(this.backoff * 2, MAX_DELAY);
    return delay;
  }
}
