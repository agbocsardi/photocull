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
    this.pending = await store.pendingCount();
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
    try {
      const body = await this.api.changes(date, changes);
      if (this.disposed) return { status: 'stopped' };
      this.backoff = FIRST_DELAY;
      this.limited = false;
      this.offline = false;
      const removed = await store.resolveSent(chunk);
      this.broadcastResolved(removed);
      await this.refresh();
      this.onSession(date, body, removed, seq);
      return { status: 'ok' };
    } catch (err) {
      if (this.disposed) return { status: 'stopped' };
      if (!(err instanceof ApiError)) {
        this.offline = true;
        return { status: 'retry' };
      }
      if (err.status === 401) {
        this.onAuthError();
        return { status: 'auth' };
      }
      if (err.status === 409) {
        if (err.finalized) {
          const removed = await store.resolveSent(chunk);
          this.broadcastResolved(removed);
          await this.refresh();
          this.onDropped({ date, count: chunk.length, message: err.message, removed, finalized: true });
          return { status: 'finalized' };
        }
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
      if (err.status === 400 && chunk.length > 1) {
        // Isolate bad record(s) without discarding valid edits in the same batch.
        const mid = Math.floor(chunk.length / 2);
        const left = await this.sendChunk(date, chunk.slice(0, mid));
        if (left.status === 'auth' || left.status === 'stopped') return left;
        const right = await this.sendChunk(date, chunk.slice(mid));
        if (right.status === 'auth' || right.status === 'stopped') return right;
        return left.status === 'retry' || right.status === 'retry' ? { status: 'retry' } : { status: 'ok' };
      }
      // Single invalid 400 record or 404 (session/stem gone): drop only this chunk.
      const removed = await store.resolveSent(chunk);
      this.broadcastResolved(removed);
      await this.refresh();
      this.onDropped({ date, count: chunk.length, message: err.message, removed, finalized: false });
      return { status: 'dropped' };
    }
  }

  async flush() {
    if (this.disposed) return;
    if (this.busy) {
      this.queued = true;
      return;
    }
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
              const removed = await store.resolveSent(rest);
              this.broadcastResolved(removed);
              await this.refresh();
              this.onDropped({ date, count: rest.length, message: 'session finalized', removed, finalized: true });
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
