// Live updates: `GET /api/events` (docs/ARCHITECTURE.md §3.1).
//
// Native `EventSource` cannot send an `Authorization` header, so the stream is
// opened with `fetch()` and read here: `event:`/`data:` frames, one blank line
// between them, until the host closes the body.
//
// The bus has no replay, so a reconnect or a hidden tab misses notifications.
// That is why the page keeps its `rev` poll as the fallback and refreshes once
// when the stream comes back; nothing here is data, only a hint to refetch.

const FIRST_DELAY = 2000;
const MAX_DELAY = 30000;

export class EventStream {
  constructor({ api, onEvent, onConnect, onAuthError }) {
    this.api = api;
    this.onEvent = onEvent || (() => {});
    this.onConnect = onConnect || (() => {}); // a stream was open before: catch up
    this.onAuthError = onAuthError || (() => {});

    this.stopped = true;
    this.hidden = typeof document !== 'undefined' && document.visibilityState === 'hidden';
    this.controller = null;
    this.timer = 0;
    this.delay = FIRST_DELAY;
    // Bumped by stop(): a pass that was in flight must not schedule a retry.
    this.generation = 0;
  }

  start() {
    if (!this.stopped) return;
    this.stopped = false;
    this.delay = FIRST_DELAY;
    this.connect();
  }

  stop() {
    this.stopped = true;
    this.generation += 1;
    clearTimeout(this.timer);
    this.timer = 0;
    this.abort();
  }

  /** A background tab keeps no stream open: the radio is better spent on the
   * refresh `visibilitychange` already triggers when the page comes back. */
  pause() {
    this.hidden = true;
    clearTimeout(this.timer);
    this.timer = 0;
    this.abort();
  }

  resume() {
    if (!this.hidden) return;
    this.hidden = false;
    if (this.stopped) return;
    this.delay = FIRST_DELAY;
    this.connect();
  }

  abort() {
    const controller = this.controller;
    this.controller = null;
    if (controller) controller.abort();
  }

  async connect() {
    if (this.stopped || this.hidden || this.controller) return;
    const generation = this.generation;
    const controller = new AbortController();
    this.controller = controller;
    const stale = () => this.stopped || this.hidden || generation !== this.generation;
    try {
      const response = await this.api.events({ signal: controller.signal });
      if (stale()) return;
      if (response.status === 401) {
        this.stop();
        this.onAuthError();
        return;
      }
      if (!response.ok || !response.body) throw new Error(`HTTP ${response.status}`);
      this.delay = FIRST_DELAY; // the host is there: the next drop retries at once
      if (this.connected) this.onConnect();
      this.connected = true;
      await this.read(response.body, stale);
      // The host closed the body: the same backoff as a network drop.
    } catch {
      /* offline, aborted or a host without the route */
    } finally {
      if (this.controller === controller) this.controller = null;
    }
    if (stale()) return;
    this.scheduleRetry();
  }

  scheduleRetry() {
    if (this.stopped || this.hidden || this.timer) return;
    const generation = this.generation;
    const delay = this.delay;
    this.delay = Math.min(this.delay * 2, MAX_DELAY);
    this.timer = setTimeout(() => {
      this.timer = 0;
      if (generation !== this.generation) return;
      this.connect();
    }, delay);
  }

  async read(body, stale) {
    const reader = body.getReader();
    const decoder = new TextDecoder();
    let buffer = '';
    try {
      for (;;) {
        const { value, done } = await reader.read();
        if (done || stale()) break;
        // The host writes `\n` only. Normalising the whole buffer (not the
        // chunk) keeps a `\r\n` split across two reads from splitting a frame.
        buffer = (buffer + decoder.decode(value, { stream: true })).replace(/\r\n/g, '\n');
        let cut = buffer.indexOf('\n\n');
        while (cut >= 0) {
          this.dispatch(buffer.slice(0, cut));
          buffer = buffer.slice(cut + 2);
          cut = buffer.indexOf('\n\n');
        }
      }
    } finally {
      try {
        await reader.cancel();
      } catch {
        /* already closed */
      }
    }
  }

  /** One SSE frame: `event:` names the change, `data:` is its JSON body. */
  dispatch(frame) {
    let name = 'message';
    const data = [];
    for (const line of frame.split('\n')) {
      if (!line || line.startsWith(':')) continue; // comment / heartbeat
      const colon = line.indexOf(':');
      const field = colon < 0 ? line : line.slice(0, colon);
      let value = colon < 0 ? '' : line.slice(colon + 1);
      if (value.startsWith(' ')) value = value.slice(1);
      if (field === 'event') name = value || 'message';
      else if (field === 'data') data.push(value);
    }
    if (!data.length) return;
    let body;
    try {
      body = JSON.parse(data.join('\n'));
    } catch {
      return; // a frame we cannot read is not a reason to drop the stream
    }
    if (!body || typeof body !== 'object') return;
    this.onEvent(name, body);
  }
}
