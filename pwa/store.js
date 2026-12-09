// IndexedDB persistence: the API token (shared with the service worker, which
// needs it to fetch previews on behalf of <img>) and the change outbox.

import { sameValue } from './crop.js';

const DB_NAME = 'photocull';
const DB_VERSION = 1;
const OUTBOX = 'outbox';
const META = 'meta';

let dbPromise = null;

function upgrade(db) {
  if (!db.objectStoreNames.contains(OUTBOX)) db.createObjectStore(OUTBOX, { keyPath: 'key' });
  if (!db.objectStoreNames.contains(META)) db.createObjectStore(META, { keyPath: 'key' });
}

export function openDB() {
  if (dbPromise) return dbPromise;
  const pending = new Promise((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, DB_VERSION);
    req.onupgradeneeded = () => upgrade(req.result);
    req.onsuccess = () => {
      const db = req.result;
      // A closed or superseded connection is never reused: the next call reopens.
      const forget = () => {
        if (dbPromise === pending) dbPromise = null;
      };
      db.onclose = forget;
      db.onversionchange = () => {
        forget();
        db.close();
      };
      resolve(db);
    };
    req.onerror = () => reject(req.error);
    req.onblocked = () => reject(new Error('indexedDB blocked'));
  });
  dbPromise = pending;
  // A failed or blocked open is not cached; a later call retries.
  pending.catch(() => {
    if (dbPromise === pending) dbPromise = null;
  });
  return pending;
}

function one(request) {
  return new Promise((resolve, reject) => {
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error);
  });
}

function done(tx) {
  return new Promise((resolve, reject) => {
    tx.oncomplete = () => resolve();
    tx.onerror = () => reject(tx.error);
    tx.onabort = () => reject(tx.error || new Error('transaction aborted'));
  });
}

// ---- token ----------------------------------------------------------------

export async function getToken() {
  try {
    const db = await openDB();
    const row = await one(db.transaction(META, 'readonly').objectStore(META).get('token'));
    return row && typeof row.value === 'string' ? row.value : null;
  } catch {
    return null;
  }
}

export async function setToken(token) {
  const db = await openDB();
  const tx = db.transaction(META, 'readwrite');
  tx.objectStore(META).put({ key: 'token', value: token });
  await done(tx);
}

export async function clearToken() {
  const db = await openDB();
  const tx = db.transaction(META, 'readwrite');
  tx.objectStore(META).delete('token');
  await done(tx);
}

/** Delete the stored token only if it still equals `expected` (atomic single tx). */
export async function clearTokenIfMatches(expected) {
  const db = await openDB();
  const tx = db.transaction(META, 'readwrite');
  const meta = tx.objectStore(META);
  const row = await one(meta.get('token'));
  const current = row && typeof row.value === 'string' ? row.value : null;
  if (expected == null || current === expected) {
    meta.delete('token');
    await done(tx);
    return true;
  }
  await done(tx);
  return false;
}

// ---- outbox ---------------------------------------------------------------

export function changeKey(date, stem, field) {
  return JSON.stringify([date, stem, field]);
}

/**
 * Queue one change. One entry per (date, stem, field): a later change replaces
 * the earlier one, which is all the server merge rule needs (the newest stamp
 * wins).
 */
export async function putChange({ date, stem, field, value, at }) {
  const key = changeKey(date, stem, field);
  const db = await openDB();
  const tx = db.transaction(OUTBOX, 'readwrite');
  tx.objectStore(OUTBOX).put({ key, date, stem, field, value, at });
  await done(tx);
  return key;
}

export async function allPendingStrict() {
  const db = await openDB();
  return await one(db.transaction(OUTBOX, 'readonly').objectStore(OUTBOX).getAll());
}

export async function allPending() {
  try {
    return await allPendingStrict();
  } catch {
    return [];
  }
}

/** Records the flusher may send: everything an earlier page left parked is kept
 * on disk but never sent and never deleted (its session id is unknown). */
export function flushable(records) {
  return records.filter((rec) => !rec.parked);
}

export async function pendingCount() {
  return flushable(await allPending()).length;
}

/** Records nothing will ever deliver: kept until the owner discards them. */
export async function parked() {
  return (await allPending()).filter((rec) => rec.parked);
}

/** Deletes every parked record and returns how many were dropped. They cannot
 * be sent, so discarding them is the only way to stop the notice from showing
 * forever; it is an explicit, confirmed action in the UI. */
export async function discardParked() {
  const db = await openDB();
  const tx = db.transaction(OUTBOX, 'readwrite');
  const outbox = tx.objectStore(OUTBOX);
  const rows = await one(outbox.getAll());
  let removed = 0;
  for (const row of rows) {
    if (!row.parked) continue;
    outbox.delete(row.key);
    removed += 1;
  }
  await done(tx);
  return removed;
}

/**
 * Re-key one queued change onto `sessionId`, atomically and only while the
 * record still holds what was read (`at` and value), so an edit made while the
 * migration runs is never lost or re-keyed from stale data. Returns true when
 * the record moved.
 *
 * The destination is not simply overwritten: an id-keyed change for the same
 * stem+field may be newer than the legacy record (filed after it), so whichever
 * carries the newer `at` is kept — a re-key never makes an older edit win. The
 * legacy record is deleted either way; the caller retries anything it could not
 * compare.
 */
export async function rekeyChange(record, sessionId) {
  const key = changeKey(sessionId, record.stem, record.field);
  if (key === record.key) return false;
  const db = await openDB();
  const tx = db.transaction(OUTBOX, 'readwrite');
  const outbox = tx.objectStore(OUTBOX);
  const now = await one(outbox.get(record.key));
  const destination = await one(outbox.get(key));
  let moved = false;
  if (now && now.at === record.at && sameValue(now.value, record.value)) {
    outbox.delete(record.key);
    if (!destination || record.at > destination.at) {
      outbox.put({ key, date: sessionId, stem: record.stem, field: record.field,
                   value: record.value, at: record.at });
    }
    moved = true;
  }
  await done(tx);
  return moved;
}

/**
 * Keep a change on disk but stop trying to send it: its session id is unknown to
 * the host, so it can neither be delivered nor deleted (that would throw away
 * an unsent edit). Same compare-and-set as `rekeyChange`.
 */
export async function parkChange(record) {
  const db = await openDB();
  const tx = db.transaction(OUTBOX, 'readwrite');
  const outbox = tx.objectStore(OUTBOX);
  const now = await one(outbox.get(record.key));
  let parked = false;
  if (now && now.at === record.at && sameValue(now.value, record.value)) {
    outbox.put({ ...now, parked: true });
    parked = true;
  }
  await done(tx);
  return parked;
}

/**
 * Atomically compare and delete entries that still match what was sent, inside
 * a single readwrite transaction so a concurrent local edit written while the
 * request was in flight can never be deleted. Returns the acknowledged records.
 */
export async function resolveSent(sent) {
  if (!sent || !sent.length) return [];
  const db = await openDB();
  const tx = db.transaction(OUTBOX, 'readwrite');
  const outbox = tx.objectStore(OUTBOX);
  const removed = [];
  for (const rec of sent) {
    const now = await one(outbox.get(rec.key));
    if (now && now.at === rec.at && sameValue(now.value, rec.value)) {
      outbox.delete(rec.key);
      removed.push(rec);
    }
  }
  await done(tx);
  return removed;
}
