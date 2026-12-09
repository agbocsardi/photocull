import Foundation
import PhotoCullCore

// Covers RemoteClientStore (Sources/PhotoCullCore/RemoteClientStore.swift): the
// docs/ARCHITECTURE.md §4.2 client database — its migration, the spool session
// and file lifecycle, the change outbox's upsert and in-flight-safe delete, and
// the preview/original cache index with its LRU budget.
//
// Every store is built in a throwaway directory under the harness temp root.
// Nothing here names a real library path, and nothing outside the temp root is
// written.

/// Builds a client store over a fresh temp root.
private func tempClientRoot(_ tag: String) throws -> URL {
    try makeTempDir("remote-client-\(tag)")
}

/// The table names in a client database (read through its own connection, so the
/// store's lock is not held).
private func clientTables(_ path: String) throws -> Set<String> {
    let db = try SQLiteDatabase(path: path)
    defer { db.close() }
    let statement = try db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'")
    var names: Set<String> = []
    while try statement.step() == .row {
        if let name = statement.text(at: 0) { names.insert(name) }
    }
    return names
}

private func clientRowCount(_ path: String, table: String) throws -> Int64 {
    let db = try SQLiteDatabase(path: path)
    defer { db.close() }
    return try db.queryOne("SELECT COUNT(*) FROM \(table)") { $0.int64(at: 0) ?? 0 } ?? -1
}

private func spoolInput(_ stem: String, _ kind: RemoteSpoolFileKind, size: Int64 = 100,
                        sessionID: String = "s1") -> RemoteSpoolFileInput {
    let name = "\(stem).\(kind == .jpg ? "JPG" : "RAF")"
    return RemoteSpoolFileInput(stem: stem, kind: kind, name: name,
                                relPath: "\(sessionID)/\(name)", size: size,
                                mtimeNS: 1_700_000_000_000_000_000, sha256: "sha-\(stem)-\(kind.rawValue)")
}

func suiteRemoteClientStore() throws {
    // MARK: default root and mode gate

    do {
        check(RemoteClientStore.defaultRoot(mode: .fixture) == nil,
              "a fixture run has no client database")
        checkEqual(RemoteClientStore.defaultRoot(mode: .dev)?.path,
                   NSHomeDirectory() + "/Library/Caches/PhotoCull/remote/dev",
                   "DEV is scoped to its own remote folder")
        checkEqual(RemoteClientStore.defaultRoot(mode: .real)?.path,
                   NSHomeDirectory() + "/Library/Caches/PhotoCull/remote/real",
                   "REAL is scoped to its own remote folder")
    }

    // MARK: migration from an empty root

    do {
        let root = try tempClientRoot("migrate")
        defer { try? FileManager.default.removeItem(at: root) }
        let expectedPath = root.appendingPathComponent("client.db").path
        check(!FileManager.default.fileExists(atPath: expectedPath),
              "client.db absent before the first open")

        let store = try RemoteClientStore(root: root)
        checkEqual(store.databasePath, expectedPath, "the database lives at <root>/client.db")
        check(FileManager.default.fileExists(atPath: expectedPath), "open creates client.db")
        checkEqual(try store.userVersion(), RemoteClientStore.schemaVersion, "schema migrated to v1")

        let tables = try clientTables(store.databasePath)
        for table in ["spool_sessions", "spool_files", "outbox", "cache_index"] {
            check(tables.contains(table), "schema has the \(table) table")
        }

        for folder in ["spool", "cache/previews", "cache/originals"] {
            var isDirectory: ObjCBool = false
            let path = root.appendingPathComponent(folder).path
            let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            check(exists && isDirectory.boolValue, "open creates the \(folder)/ folder")
        }

        // WAL + foreign keys are what the rest of the design relies on.
        let db = try SQLiteDatabase(path: store.databasePath)
        checkEqual(try db.journalMode(), "wal", "client.db is in WAL mode")
        checkEqual(try db.queryOne("PRAGMA foreign_keys") { $0.int64(at: 0) } ?? 0, 1,
                   "foreign keys are enforced")

        // spool_files is owned by its session, whatever path wrote the row.
        var orphanRejected = false
        do {
            try db.execute("""
                INSERT INTO spool_files
                    (session_id, stem, kind, name, rel_path, size, mtime_ns, sha256, state)
                VALUES ('gone', 'X', 'jpg', 'X.JPG', 'gone/X.JPG', 1, 1, 'h', 'pending')
                """)
        } catch let error as SQLiteError {
            orphanRejected = error.code == 19   // SQLITE_CONSTRAINT
        }
        check(orphanRejected, "a spool file without its session is refused by the database")
        db.close()

        // A database written by a newer build is refused, not silently used.
        let newer = try SQLiteDatabase(path: store.databasePath)
        try newer.setUserVersion(RemoteClientStore.schemaVersion + 1)
        newer.close()
        var refusedNewer = false
        do {
            _ = try RemoteClientStore(root: root)
        } catch RemoteClientStoreError.schemaTooNew(let found, let supported) {
            refusedNewer = found == RemoteClientStore.schemaVersion + 1
                && supported == RemoteClientStore.schemaVersion
        }
        check(refusedNewer, "a newer schema version is refused")
        let restored = try SQLiteDatabase(path: store.databasePath)
        try restored.setUserVersion(RemoteClientStore.schemaVersion)
        restored.close()
    }

    // MARK: reopen idempotence

    do {
        let root = try tempClientRoot("reopen")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try RemoteClientStore(root: root)
        _ = try first.createSpoolSession(id: "shoot-1", date: "2026-01-02",
                                         files: [spoolInput("DSCF1", .jpg)], now: 500)
        _ = try first.enqueueChange(sessionID: "shoot-1", stem: "DSCF1", field: .decision,
                                    valueJSON: "\"keep\"", at: 700)
        try first.recordCacheEntry(kind: .preview, sessionID: "shoot-1", stem: "DSCF1",
                                   relPath: "previews/shoot-1/DSCF1.jpg", size: 40,
                                   mtimeNS: 5, sha256: "sha-p", etag: "etag-p", now: 900)
        first.close()

        let second = try RemoteClientStore(root: root)
        defer { second.close() }
        checkEqual(try second.userVersion(), RemoteClientStore.schemaVersion,
                   "reopening keeps schema v1")
        checkEqual(try second.spoolSessions().count, 1, "the spool session survived the reopen")
        checkEqual(try second.spoolFiles(sessionID: "shoot-1").count, 1, "its file row survived")
        checkEqual(try second.pendingChanges().count, 1, "the queued change survived")
        checkEqual(try second.cacheEntry(kind: .preview, sessionID: "shoot-1", stem: "DSCF1")?.etag,
                   "etag-p", "the cache row survived")
    }

    // MARK: spool session and file lifecycle

    do {
        let root = try tempClientRoot("spool")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RemoteClientStore(root: root)
        defer { store.close() }

        let created = try store.createSpoolSession(
            id: "shoot-1", date: "2026-01-02",
            files: [spoolInput("dscf1", .jpg), spoolInput("dscf1", .raw),
                    spoolInput("DSCF2", .jpg)], now: 1000)
        checkEqual(created.id, "shoot-1", "the created session is returned")
        checkEqual(created.date, "2026-01-02", "its date is kept")
        checkEqual(created.createdAt, 1000, "its ingest time is kept")
        check(!created.registered, "a fresh spool session is not registered yet")
        check(created.pausedError == nil, "a fresh spool session is not paused")

        let sessions = try store.spoolSessions()
        checkEqual(sessions.count, 1, "the session is listed")
        checkEqual(sessions[0], created, "the listed session matches what was created")

        var files = try store.spoolFiles(sessionID: "shoot-1")
        checkEqual(files.count, 3, "every declared file has a row")
        checkEqual(files.map { "\($0.stem)/\($0.kind.rawValue)" },
                   ["DSCF1/jpg", "DSCF1/raw", "DSCF2/jpg"],
                   "files are ordered by stem then kind, with an uppercased stem")
        check(files.allSatisfy { $0.state == .pending }, "every file starts pending")
        check(files.allSatisfy { !$0.previewUploaded }, "no preview is marked uploaded")
        checkEqual(files[0].name, "dscf1.JPG", "the on-disk name is kept verbatim")
        checkEqual(files[0].relPath, "s1/dscf1.JPG", "the relative path is kept verbatim")
        checkEqual(files[0].sha256, "sha-dscf1-jpg", "the ingest hash is kept")
        checkEqual(files[0].mtimeNS, 1_700_000_000_000_000_000, "the ingest mtime is kept")

        // Duplicate ids and untrustworthy paths are refused up front.
        var duplicateRefused = false
        do {
            _ = try store.createSpoolSession(id: "shoot-1", date: "2026-01-02", files: [])
        } catch RemoteClientStoreError.duplicateSpoolSession("shoot-1") {
            duplicateRefused = true
        }
        check(duplicateRefused, "creating a second session with the same id is refused")

        for (label, bad) in [("an absolute path",
                              RemoteSpoolFileInput(stem: "X", kind: .jpg, name: "X.JPG",
                                                   relPath: "/etc/X.JPG", size: 1, mtimeNS: 1,
                                                   sha256: "h")),
                             ("an escaping path",
                              RemoteSpoolFileInput(stem: "X", kind: .jpg, name: "X.JPG",
                                                   relPath: "../X.JPG", size: 1, mtimeNS: 1,
                                                   sha256: "h")),
                             ("an empty stem",
                              RemoteSpoolFileInput(stem: "", kind: .jpg, name: "X.JPG",
                                                   relPath: "s1/X.JPG", size: 1, mtimeNS: 1,
                                                   sha256: "h")),
                             ("a negative size",
                              RemoteSpoolFileInput(stem: "X", kind: .jpg, name: "X.JPG",
                                                   relPath: "s1/X.JPG", size: -1, mtimeNS: 1,
                                                   sha256: "h"))] {
            var refused = false
            do {
                _ = try store.createSpoolSession(id: "bad-\(label)", date: "2026-01-02",
                                                 files: [bad])
            } catch RemoteClientStoreError.invalidValue {
                refused = true
            }
            check(refused, "creating a session with \(label) is refused")
        }
        checkEqual(try store.spoolSessions().count, 1, "a refused create wrote no session")

        // Registration, pause and the per-file progress marks.
        checkEqual(try store.markSessionRegistered(id: "shoot-1").registered, true,
                   "marking the session registered is reported back")
        checkEqual(try store.spoolSessions()[0].registered, true,
                   "the registered flag is stored")
        checkEqual(try store.setSpoolError(sessionID: "shoot-1",
                                          error: "spool file missing: s1/dscf1.RAF").pausedError,
                   "spool file missing: s1/dscf1.RAF", "the pause reason is stored")
        check(try store.setSpoolError(sessionID: "shoot-1", error: nil).pausedError == nil,
              "clearing the pause reason works")

        checkEqual(try store.markPreviewUploaded(sessionID: "shoot-1", stem: "dscf1"), 2,
                   "a preview marks both files of its stem")
        files = try store.spoolFiles(sessionID: "shoot-1")
        check(files.filter { $0.stem == "DSCF1" }.allSatisfy { $0.previewUploaded },
              "the DSCF1 rows know their preview is uploaded")
        check(!files.first { $0.stem == "DSCF2" }!.previewUploaded,
              "another stem's preview is untouched")
        checkEqual(try store.markPreviewUploaded(sessionID: "shoot-1", stem: "NOPE"), 0,
                   "an unknown stem's preview marks nothing")

        checkEqual(try store.markFileUploaded(sessionID: "shoot-1", stem: "dscf1", kind: .jpg).state,
                   .uploaded, "a verified JPG is marked uploaded")
        files = try store.spoolFiles(sessionID: "shoot-1")
        checkEqual(files.first { $0.stem == "DSCF1" && $0.kind == .jpg }?.state, .uploaded,
                   "the JPG row is uploaded")
        checkEqual(files.first { $0.stem == "DSCF1" && $0.kind == .raw }?.state, .pending,
                   "its RAW row is still pending")
        checkEqual(try store.markFileEvicted(sessionID: "shoot-1", stem: "dscf1", kind: .raw).state,
                   .evicted, "an uploaded RAW is marked evicted from the spool")
        checkEqual(try store.spoolFiles(sessionID: "shoot-1")[0].sha256, "sha-dscf1-jpg",
                   "eviction keeps the hash the row was recorded with")

        var unknownFileRefused = false
        do {
            _ = try store.markFileUploaded(sessionID: "shoot-1", stem: "NOPE", kind: .jpg)
        } catch RemoteClientStoreError.spoolFileNotFound(sessionID: "shoot-1", stem: "NOPE", kind: .jpg) {
            unknownFileRefused = true
        }
        check(unknownFileRefused, "marking an unknown file is refused, not ignored")

        var unknownSessionRefused = false
        do {
            _ = try store.markSessionRegistered(id: "no-such-session")
        } catch RemoteClientStoreError.spoolSessionNotFound("no-such-session") {
            unknownSessionRefused = true
        }
        check(unknownSessionRefused, "marking an unknown session registered is refused")

        // A change queued for the session outlives the spool copy.
        _ = try store.enqueueChange(sessionID: "shoot-1", stem: "DSCF1", field: .decision,
                                    valueJSON: "\"keep\"", at: 2000)
        check(try store.removeSpoolSession(id: "shoot-1"), "removing the spool session reports it")
        check(try store.spoolSessions().isEmpty, "the session is gone")
        check(try store.spoolFiles(sessionID: "shoot-1").isEmpty,
              "its file rows are gone with it (ON DELETE CASCADE)")
        checkEqual(try store.pendingChanges(sessionID: "shoot-1").count, 1,
                   "a queued change survives the spool copy")
        check(!(try store.removeSpoolSession(id: "shoot-1")),
              "removing it a second time reports nothing was deleted")
    }

    // MARK: change outbox

    do {
        let root = try tempClientRoot("outbox")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RemoteClientStore(root: root)
        defer { store.close() }

        check(try store.enqueueChange(sessionID: "s1", stem: "dscf1", field: .decision,
                                      valueJSON: "\"keep\"", at: 100),
              "the first change is queued")
        var pending = try store.pendingChanges(sessionID: "s1")
        checkEqual(pending.count, 1, "one change is pending")
        checkEqual(pending[0].sessionID, "s1", "the session id is stored")
        checkEqual(pending[0].stem, "DSCF1", "the stem is uppercased")
        checkEqual(pending[0].field, .decision, "the field is stored")
        checkEqual(pending[0].valueJSON, "\"keep\"", "the value JSON is stored verbatim")
        checkEqual(pending[0].at, 100, "the stamp is stored")

        check(!(try store.enqueueChange(sessionID: "s1", stem: "DSCF1", field: .decision,
                                       valueJSON: "\"reject\"", at: 99)),
              "an older change is not written")
        pending = try store.pendingChanges(sessionID: "s1")
        checkEqual(pending[0].valueJSON, "\"keep\"", "the older value did not replace the queued one")
        checkEqual(pending[0].at, 100, "the queued stamp is unchanged")

        check(try store.enqueueChange(sessionID: "s1", stem: "DSCF1", field: .decision,
                                      valueJSON: "\"reject\"", at: 100),
              "an equal stamp still wins, so the later value is queued")
        checkEqual(try store.pendingChanges(sessionID: "s1")[0].valueJSON, "\"reject\"",
                   "the equal-stamp value replaced the old one")

        // Server clamp/tie: a newer edit made while the request is in flight
        // must never be deleted by the acknowledgement of the older one.
        let flushed = try store.pendingChanges(sessionID: "s1")
        check(try store.enqueueChange(sessionID: "s1", stem: "DSCF1", field: .decision,
                                      valueJSON: "\"keep\"", at: 200),
              "a newer local edit queues while the flush is in flight")
        checkEqual(try store.deleteChanges(flushed), 0,
                   "the flushed row is not deleted once a newer value replaced it")
        let remaining = try store.pendingChanges(sessionID: "s1")
        checkEqual(remaining.count, 1, "the newer edit is still queued")
        checkEqual(remaining[0].at, 200, "the newer edit is the one that remains")
        checkEqual(try store.deleteChanges(remaining), 1, "acknowledging the current row deletes it")
        check(try store.pendingChanges(sessionID: "s1").isEmpty, "the outbox is empty again")

        // Same stamp, different value: the row is not the one that was flushed.
        check(try store.enqueueChange(sessionID: "s2", stem: "X", field: .rotation,
                                      valueJSON: "1", at: 10), "rotation queued")
        let sent = try store.pendingChanges(sessionID: "s2")
        check(try store.enqueueChange(sessionID: "s2", stem: "X", field: .rotation,
                                      valueJSON: "2", at: 10), "same-stamp rewrite wins")
        checkEqual(try store.deleteChanges(sent), 0,
                   "a same-stamp row rewritten in flight is not deleted")
        checkEqual(try store.pendingChanges(sessionID: "s2").count, 1,
                   "the rewritten row stays queued")

        // Per-field rows, oldest first, filtered by session or not.
        check(try store.enqueueChange(sessionID: "s2", stem: "X", field: .crop,
                                      valueJSON: "{\"x\":0,\"y\":0,\"w\":1,\"h\":1}", at: 5),
              "crop queued")
        check(try store.enqueueChange(sessionID: "s3", stem: "Y", field: .tilt,
                                      valueJSON: "1.5", at: 7), "tilt queued for another session")
        checkEqual(try store.pendingChanges(sessionID: "s2").map { $0.field }, [.crop, .rotation],
                   "one session's changes come back in stamp order")
        let all = try store.pendingChanges()
        checkEqual(all.map { $0.at }, [5, 7, 10], "all sessions' changes come back oldest first")
        checkEqual(try store.deleteChanges(all), 3, "a full flush deletes every matching row")
        check(try store.pendingChanges().isEmpty, "nothing is left after the flush")

        checkEqual(try store.deleteChanges([]), 0, "deleting an empty list does nothing")

        var badValueRefused = false
        do {
            _ = try store.enqueueChange(sessionID: "s1", stem: "X", field: .decision,
                                        valueJSON: "", at: 1)
        } catch RemoteClientStoreError.invalidValue {
            badValueRefused = true
        }
        check(badValueRefused, "an empty value is refused")
    }

    // MARK: cache index and LRU budget

    do {
        let root = try tempClientRoot("cache")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RemoteClientStore(root: root)
        defer { store.close() }

        let stems = ["A", "B", "C", "D"]
        for (index, stem) in stems.enumerated() {
            try store.recordCacheEntry(kind: .original, sessionID: "s1", stem: stem,
                                       relPath: "originals/s1/\(stem).JPG", size: 100,
                                       mtimeNS: 1000 + Int64(index), sha256: "sha-\(stem)",
                                       etag: "etag-\(stem)", now: Int64(index + 1) * 10)
        }
        let entry = try store.cacheEntry(kind: .original, sessionID: "s1", stem: "b")
        checkEqual(entry?.relPath, "originals/s1/B.JPG", "a cache row is read back (uppercased stem)")
        checkEqual(entry?.size, 100, "its size is stored")
        checkEqual(entry?.sha256, "sha-B", "its hash is stored")
        checkEqual(entry?.etag, "etag-B", "its ETag is stored")
        checkEqual(entry?.lastAccessed, 20, "its access time is stored")
        check(try store.cacheEntry(kind: .preview, sessionID: "s1", stem: "A") == nil,
              "the other kind has no such row")

        // Re-recording the same key replaces the row instead of adding one.
        try store.recordCacheEntry(kind: .original, sessionID: "s1", stem: "B",
                                   relPath: "originals/s1/B.JPG", size: 120, mtimeNS: 2000,
                                   sha256: "sha-B2", etag: "etag-B2", now: 25)
        checkEqual(try clientRowCount(store.databasePath, table: "cache_index"), 4,
                   "re-recording a cached file replaces its row")
        checkEqual(try store.cacheEntry(kind: .original, sessionID: "s1", stem: "B")?.size, 120,
                   "the replacement took the new size")

        // LRU: touching a row moves it to the newest end.
        check(try store.touchCacheEntry(kind: .original, sessionID: "s1", stem: "A", now: 100),
              "touching a cached file reports the row was found")
        checkEqual(try store.cacheEntry(kind: .original, sessionID: "s1", stem: "A")?.lastAccessed,
                   100, "the touch updated its access time")
        check(!(try store.touchCacheEntry(kind: .original, sessionID: "s1", stem: "ZZ", now: 100)),
              "touching an absent file reports it was not found")

        // 120 (B) + 100 (C) + 100 (D) + 100 (A) = 420 bytes; budget 250 evicts
        // the two oldest (B at 25, C at 30) and leaves D + A = 200.
        var evicted = try store.evictLRU(kind: .original, maxBytes: 250)
        checkEqual(evicted, ["originals/s1/B.JPG", "originals/s1/C.JPG"],
                   "eviction takes the oldest access times first")
        check(try store.cacheEntry(kind: .original, sessionID: "s1", stem: "B") == nil,
              "an evicted row is gone from the index")
        check(try store.cacheEntry(kind: .original, sessionID: "s1", stem: "D") != nil,
              "the newest row survives a budget that fits it")

        // Exactly at the budget evicts nothing; one byte under it evicts one.
        check(try store.evictLRU(kind: .original, maxBytes: 200).isEmpty,
              "a cache exactly at its budget evicts nothing")
        evicted = try store.evictLRU(kind: .original, maxBytes: 199)
        checkEqual(evicted, ["originals/s1/D.JPG"],
                   "one byte under the budget evicts the oldest surviving row")
        checkEqual(try store.cacheEntry(kind: .original, sessionID: "s1", stem: "A")?.size, 100,
                   "the row that fits the budget is still there")

        // Kinds are independent budgets.
        try store.recordCacheEntry(kind: .preview, sessionID: "s1", stem: "A",
                                   relPath: "previews/s1/A.jpg", size: 40, mtimeNS: 1,
                                   sha256: "sha-p", etag: "etag-p", now: 500)
        evicted = try store.evictLRU(kind: .original, maxBytes: 0)
        checkEqual(evicted, ["originals/s1/A.JPG"], "a zero budget evicts every original")
        checkEqual(try store.cacheEntry(kind: .preview, sessionID: "s1", stem: "A")?.relPath,
                   "previews/s1/A.jpg", "the preview budget is untouched by an original eviction")
        check(try store.evictLRU(kind: .original, maxBytes: 1000).isEmpty,
              "an empty kind evicts nothing")

        // Per-entry deletion, then per-session purge of both kinds.
        checkEqual(try store.removeCacheEntry(kind: .preview, sessionID: "s1", stem: "A"),
                   "previews/s1/A.jpg", "removing an entry returns its relative path")
        check(try store.cacheEntry(kind: .preview, sessionID: "s1", stem: "A") == nil,
              "the removed entry is gone")
        check(try store.removeCacheEntry(kind: .preview, sessionID: "s1", stem: "A") == nil,
              "removing an absent entry returns nothing")

        try store.recordCacheEntry(kind: .preview, sessionID: "s1", stem: "A",
                                   relPath: "previews/s1/A.jpg", size: 40, mtimeNS: 1,
                                   sha256: "sha-p", etag: "etag-p", now: 600)
        try store.recordCacheEntry(kind: .original, sessionID: "s1", stem: "A",
                                   relPath: "originals/s1/A.JPG", size: 100, mtimeNS: 1,
                                   sha256: "sha-o", etag: "etag-o", now: 600)
        try store.recordCacheEntry(kind: .original, sessionID: "s2", stem: "A",
                                   relPath: "originals/s2/A.JPG", size: 100, mtimeNS: 1,
                                   sha256: "sha-o", etag: "etag-o", now: 600)
        let purged = try store.removeSessionCache(sessionID: "s1")
        checkEqual(purged, ["originals/s1/A.JPG", "previews/s1/A.jpg"],
                   "a finalized session's cache rows are purged, both kinds")
        check(try store.cacheEntry(kind: .original, sessionID: "s1", stem: "A") == nil,
              "its original row is gone")
        check(try store.cacheEntry(kind: .preview, sessionID: "s1", stem: "A") == nil,
              "its preview row is gone")
        check(try store.cacheEntry(kind: .original, sessionID: "s2", stem: "A") != nil,
              "another session's cache is untouched")
        check(try store.removeSessionCache(sessionID: "s1").isEmpty,
              "purging an already-purged session returns nothing")

        var cachePathRefused = false
        do {
            try store.recordCacheEntry(kind: .preview, sessionID: "s1", stem: "A",
                                       relPath: "../escape.jpg", size: 1, mtimeNS: 1,
                                       sha256: "h", etag: "e", now: 1)
        } catch RemoteClientStoreError.invalidValue {
            cachePathRefused = true
        }
        check(cachePathRefused, "a cache path that leaves cache/ is refused")
    }

    // MARK: one connection shared by concurrent writers

    do {
        let root = try tempClientRoot("concurrent")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RemoteClientStore(root: root)
        defer { store.close() }
        let failures = LockedBox<[String]>([])
        let group = DispatchGroup()
        for writer in 0..<4 {
            DispatchQueue.global().async(group: group) {
                do {
                    for index in 0..<25 {
                        _ = try store.enqueueChange(sessionID: "s\(writer)",
                                                    stem: "IMG\(index)", field: .decision,
                                                    valueJSON: "\"keep\"", at: Int64(index))
                        _ = try store.spoolSessions()
                        try store.recordCacheEntry(kind: .preview, sessionID: "s\(writer)",
                                                   stem: "IMG\(index)",
                                                   relPath: "previews/s\(writer)/IMG\(index).jpg",
                                                   size: 10, mtimeNS: 1, sha256: "h",
                                                   etag: "e", now: Int64(index))
                    }
                } catch {
                    failures.update { $0.append("writer \(writer): \(error)") }
                }
            }
        }
        group.wait()
        check(failures.snapshot().isEmpty,
              "concurrent writers share the one connection without error "
                + failures.snapshot().joined(separator: ", "))
        checkEqual(try store.pendingChanges().count, 100, "every concurrent change is queued")
        checkEqual(try store.removeSessionCache(sessionID: "s0").count, 25,
                   "the concurrent cache rows are readable and purgeable")
        checkEqual(try store.evictLRU(kind: .preview, maxBytes: 0).count, 75,
                   "the rest of the concurrent cache rows are evictable")
    }
}
