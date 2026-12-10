// HTTP client for the PhotoCull API (docs/ARCHITECTURE.md §3.1).
// Same-origin only: the PWA is served by the Mac host or by photocull-serve.
// Sessions are addressed by their opaque id, never by their display date.

export class ApiError extends Error {
  constructor(status, message, { finalized = false } = {}) {
    super(message || (status ? `HTTP ${status}` : 'network error'));
    this.name = 'ApiError';
    this.status = status; // 0 = network failure / unreachable host
    this.finalized = Boolean(finalized);
  }
}

export class Api {
  constructor(token) {
    this.token = token;
  }

  async request(path, init = {}) {
    const headers = new Headers(init.headers || {});
    if (this.token) headers.set('Authorization', `Bearer ${this.token}`);
    if (init.body !== undefined) headers.set('Content-Type', 'application/json');

    let res;
    try {
      res = await fetch(path, { ...init, headers, cache: 'no-store' });
    } catch {
      throw new ApiError(0, 'offline');
    }

    if (res.status === 401) throw new ApiError(401, 'unauthorized');
    if (!res.ok) {
      let message = `HTTP ${res.status}`;
      let finalized = false;
      try {
        const body = await res.json();
        if (body && typeof body.error === 'string') message = body.error;
        if (body && body.finalized === true) finalized = true;
      } catch {
        /* not JSON */
      }
      throw new ApiError(res.status, message, { finalized });
    }
    return res.json();
  }

  health() {
    return this.request('/api/health');
  }

  async sessions() {
    const body = await this.request('/api/sessions');
    return Array.isArray(body.sessions) ? body.sessions : [];
  }

  session(id) {
    return this.request(`/api/sessions/${encodeURIComponent(id)}`);
  }

  /**
   * Opens the SSE stream (`GET /api/events`). Raw `fetch` on purpose: the
   * bearer header has to be sent, which native `EventSource` cannot do, so the
   * caller reads the body itself and owns the status handling (401, a host
   * without the route).
   */
  events(init = {}) {
    const headers = new Headers(init.headers || {});
    if (this.token) headers.set('Authorization', `Bearer ${this.token}`);
    return fetch('/api/events', { ...init, headers, cache: 'no-store' });
  }

  /** Returns the full session body (see ARCHITECTURE.md §3.1). */
  changes(id, changes) {
    return this.request(`/api/sessions/${encodeURIComponent(id)}/changes`, {
      method: 'POST',
      body: JSON.stringify({ changes }),
    });
  }

  /** Requeue every failed Immich upload (`POST /api/immich/retry`). */
  retryImmich() {
    return this.request('/api/immich/retry', { method: 'POST' });
  }

  /**
   * Server-side Finalize (REMOTE-CULL.md §8). Only hosts whose health says
   * `finalize: true` have the route. Returns the finalized session's summary.
   */
  finalize(id) {
    return this.request(`/api/sessions/${encodeURIComponent(id)}/finalize`, {
      method: 'POST',
      body: JSON.stringify({ confirm: true }),
    });
  }
}
