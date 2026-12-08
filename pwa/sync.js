// Outbox flusher. Every cull change is written to IndexedDB first, then POSTed
// in per-session batches. The server merge rule makes replays idempotent, so a
// batch that 409s or dies on the network is simply retried later.

import { ApiError } from './api.js';
import * as store from './store.js';

const FIRST_DELAY = 2000;
const MAX_DELAY = 60000;
const MAX_BATCH_CHANGES = 500;
const MAX_BATCH_BYTES = 900_000;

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
    if (err.status === 409) {
      if (err.finalized) return this.dropChunk(date, chunk, err.message, true);
      // Session locked (e.g. Finalize is running): retry later.
      this.limited = true;
      this.publish();
      return { status: 'retry' };
    }
    if (err.status === 0 || err.status >= 500 || err.status === 413) {
      this.offline = err.status === 0;
      this.publish();
      return { status: 'retry' };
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
    return this.dropChunk(date, chunk, err.message, Boolean(err.finalized));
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
    return (await store.allPending()).filter((rec) => rec.date === date).length;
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
      const records = await store.allPending();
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
