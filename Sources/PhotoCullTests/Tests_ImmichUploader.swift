import Foundation
import PhotoCullCore
import PhotoCullHost
import PhotoCullImage
import PhotoCullImmich
import PhotoCullServer
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Covers the unified Immich hand-off (docs/ARCHITECTURE.md §2.3, §5):
//
//   * `LibraryStore+ImmichQueue.swift` — the next due row, settling, backoff and
//     the status counts on the SQLite queue;
//   * `PhotoCullHost/ImmichUploader.swift` — the actor that drives those rows,
//     the one-uploader-per-root lock, its safety gates, the on-demand render of
//     a JPG-only edited keeper, and per-file failure classification.
//
// Every library is a throwaway directory under the harness temp root, every
// upload goes to a stub sender, and no test names or reads a real library path.
// Nothing here talks to an Immich server.

/// A real baseline JPEG, 32×24, encoded once and embedded so the render path is
/// exercised the same way on macOS and Linux (image-core decodes it in both).
/// Shared with `FinalizeImmichQueue`, which finalizes a RAW-backed edited keeper
/// to prove its archived JPG is already the render.
let baselineJPEG = Data(base64Encoded: """
/9j/4AAQSkZJRgABAQAASABIAAD/4QBARXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAAIKADAAQAAAABAAAAGAAAAAD/7QA4UGhvdG9zaG9wIDMuMAA4QklNBAQAAAAAAAA4QklNBCUAAAAAABDUHYzZjwCyBOmACZjs+EJ+/8AAEQgAGAAgAwEiAAIRAQMRAf/EAB8AAAEFAQEBAQEBAAAAAAAAAAABAgMEBQYHCAkKC//EALUQAAIBAwMCBAMFBQQEAAABfQECAwAEEQUSITFBBhNRYQcicRQygZGhCCNCscEVUtHwJDNicoIJChYXGBkaJSYnKCkqNDU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6g4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2drh4uPk5ebn6Onq8fLz9PX29/j5+v/EAB8BAAMBAQEBAQEBAQEAAAAAAAABAgMEBQYHCAkKC//EALURAAIBAgQEAwQHBQQEAAECdwABAgMRBAUhMQYSQVEHYXETIjKBCBRCkaGxwQkjM1LwFWJy0QoWJDThJfEXGBkaJicoKSo1Njc4OTpDREVGR0hJSlNUVVZXWFlaY2RlZmdoaWpzdHV2d3h5eoKDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uLj5OXm5+jp6vLz9PX29/j5+v/bAEMAAQEBAQEBAgEBAgMCAgIDBAMDAwMEBQQEBAQEBQYFBQUFBQUGBgYGBgYGBgcHBwcHBwgICAgICQkJCQkJCQkJCf/bAEMBAQEBAgICBAICBAkGBQYJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCf/dAAQAAv/aAAwDAQACEQMRAD8A+2KK/nP/AOH/AJ/1Sb/yvf8A3uo/4f8An/VJv/K9/wDe6v5P/wCJMfEr/oW/+VaH/wAsP+VH/in54u/9Cj/yvhv/AJcf6UFFfgf/AMPwf+qYf+Vr/wC4KP8Ah+D/ANUw/wDK1/8AcFf5E/8AEp3iB/0L/wDyrR/+WH/ex/xI14pf9Cv/AMrYf/5af//Q/h3ooor/AEwPy8/rwooor/Ec/wC5A//Z
""")!

private let queueDate = "2024-05-03"
private let queueSession = "session-1"
/// The session folder (what Finalize archives into); its display date differs on
/// purpose, so a row keyed on the date instead of the folder would not resolve.
private let queueFolder = "2024-05-03-shoot"
/// Fixed clock for the queue and backoff checks: 2024-05-03T00:00:00Z.
private let queueNow: Int64 = 1_714_694_400_000
private let immichOrigin = URL(string: "http://127.0.0.1:2283")!

// MARK: - Fixtures

private func tempLibrary(_ tag: String) throws -> URL {
    try makeTempDir("immich-\(tag)")
}

/// Creates one open session, finalizes it and enqueues `entries` — the real
/// path Finalize uses (stage under the session lock, then commit), so the queue
/// rows are whatever the schema allows.
private func queue(_ root: URL, _ entries: [ImmichQueueEntry]) throws -> LibraryStore {
    let store = try LibraryStore(root: root)
    try store.createSession(id: queueSession, date: queueDate, folderName: queueFolder)
    try store.beginFinalize(sessionID: queueSession)
    try store.stageImmichRows(sessionID: queueSession, entries: entries)
    try store.finalize(sessionID: queueSession)
    return store
}

/// `archive/<folder>/`, keyed like `LibraryStore.finalize` keys a queue row: the
/// session's folder name, which is what Finalize archived into.
private func archiveURL(_ root: URL, _ name: String) -> URL {
    root.appendingPathComponent("archive", isDirectory: true)
        .appendingPathComponent(queueFolder, isDirectory: true)
        .appendingPathComponent(name)
}

@discardableResult
private func writeArchive(_ root: URL, _ name: String, bytes: Data = Data(repeating: 0x41, count: 64),
                          modified: Date? = nil) throws -> URL {
    let url = archiveURL(root, name)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try bytes.write(to: url)
    if let modified {
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }
    return url
}

private func entry(_ stem: String, _ kind: ImmichQueueEntry.Kind = .jpg, file: String,
                   capture: Int64 = queueNow, edit: String? = nil) -> ImmichQueueEntry {
    ImmichQueueEntry(stem: stem, kind: kind, archivePath: file, captureMTime: capture,
                     editJSON: edit)
}

private func row(_ store: LibraryStore, _ stem: String) throws -> ImmichQueueRecord? {
    try store.immichQueue(sessionID: queueSession).first { $0.stem == stem.uppercased() }
}

/// `<root>/.photocull/immich-tmp`, the uploader's disposable folder.
private func spoolRoot(_ root: URL) -> URL {
    root.appendingPathComponent(".photocull/immich-tmp", isDirectory: true)
}

/// `<root>/.photocull/immich.lock`, the one-uploader-per-root lock.
private func rootLockURL(_ root: URL) -> URL {
    root.appendingPathComponent(".photocull/immich.lock")
}

/// What is left in `immich-tmp`: renders and multipart spools are cleaned up
/// after the row that made them, and every start empties the folder.
private func workEntries(_ root: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: spoolRoot(root).path)) ?? []).sorted()
}

/// Turns `immich-tmp` into a regular file, so a render cannot reach the disk
/// for any user (ENOTDIR) — the transient render failure a test can force.
private func breakWorkDirectory(_ root: URL) throws {
    let work = spoolRoot(root)
    try? FileManager.default.removeItem(at: work)
    try Data(repeating: 0x41, count: 8).write(to: work)
}

private func restoreWorkDirectory(_ root: URL) throws {
    let work = spoolRoot(root)
    try? FileManager.default.removeItem(at: work)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
}

/// A clock the test moves by hand: the queue's backoff has to run from the
/// moment of the failure, and a test cannot wait for a real one to pass.
private final class TestClock: @unchecked Sendable {
    private let box = LockedBox<Int64>(queueNow)

    var now: Int64 {
        get { box.snapshot() }
        set { box.update { $0 = newValue } }
    }

    func advance(_ milliseconds: Int64) { box.update { $0 += milliseconds } }

    /// The reading function an uploader takes.
    var read: @Sendable () -> Int64 {
        let box = self.box
        return { box.snapshot() }
    }
}

// MARK: - A stub client

/// Records every upload and throws what a test tells it to. Bytes are copied
/// while the file still exists: the uploader deletes its render afterwards.
private final class StubSender: ImmichAssetSender, @unchecked Sendable {
    struct Call: Sendable {
        var path: String
        var deviceAssetId: String
        var fileCreatedAt: Date
        var fileModifiedAt: Date
        var filename: String?
        var bytes: Data
    }

    private let lock = NSLock()
    private var calls: [Call] = []
    private var queuedErrors: [Error] = []
    private var stemErrors: [String: Error] = [:]
    /// Called before recording, so a test can hold an upload in flight or move
    /// the clock while it is happening.
    var onUpload: (@Sendable (String) -> Void)?

    func enqueue(_ errors: [Error]) {
        lock.lock(); defer { lock.unlock() }
        queuedErrors = errors
    }

    func failAlways(_ error: Error, stem: String) {
        lock.lock(); defer { lock.unlock() }
        stemErrors[stem.uppercased()] = error
    }

    func uploaded() -> [Call] {
        lock.lock(); defer { lock.unlock() }
        return calls
    }

    func upload(fileAt file: URL, deviceAssetId: String, fileCreatedAt: Date,
                fileModifiedAt: Date, filename: String?) async throws -> String? {
        onUpload?(deviceAssetId)
        // Read the bytes while the file exists: the uploader deletes its render
        // as soon as the call returns, and a test wants what was sent.
        let bytes = (try? Data(contentsOf: file)) ?? Data()
        let error = record(Call(path: file.lastPathComponent, deviceAssetId: deviceAssetId,
                               fileCreatedAt: fileCreatedAt, fileModifiedAt: fileModifiedAt,
                               filename: filename, bytes: bytes))
        if let error { throw error }
        return "asset-\(deviceAssetId)"
    }

    /// Locks outside the async context: `NSLock` is not async-safe to hold there.
    private func record(_ call: Call) -> Error? {
        lock.lock(); defer { lock.unlock() }
        calls.append(call)
        return stemErrors[call.deviceAssetId.uppercased()]
            ?? (queuedErrors.isEmpty ? nil : queuedErrors.removeFirst())
    }
}

/// Runs `body` to completion from the synchronous test harness.
private func awaitAsync<T: Sendable>(_ tag: String,
                                     _ body: @escaping @Sendable () async throws -> T) throws -> T {
    let done = DispatchSemaphore(value: 0)
    let box = LockedBox<Result<T, Error>?>(nil)
    Task.detached {
        do {
            let value = try await body()
            box.update { $0 = .success(value) }
        } catch {
            box.update { $0 = .failure(error) }
        }
        done.signal()
    }
    done.wait()
    guard let result = box.snapshot() else {
        throw ImmichError.transport("async bridge produced no result (\(tag))")
    }
    return try result.get()
}

// MARK: - The queue's store operations

func suiteImmichQueue() throws {
    // MARK: the next due row

    do {
        let root = try tempLibrary("read")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try queue(root, [entry("A", file: "A.JPG"),
                                     entry("B", .raw, file: "B.RAF")])
        checkEqual(try store.immichQueueCounts(), ImmichQueueCounts(pending: 2),
                   "finalize enqueues two pending rows")

        let first = try store.nextDueImmichRow(now: queueNow)
        checkEqual(first?.stem, "A", "the oldest row comes first")
        checkEqual(first?.status, .pending, "the row comes back pending")
        checkEqual(first?.archivePath, "A.JPG", "the row carries its archive path")
        checkEqual(first?.kind, .jpg, "the row carries its kind")
        checkEqual(first?.attempts, 0, "reading a row charges no attempt")
        checkEqual(first?.nextRetryAt, 0, "a fresh row is due at once")
        checkEqual(try store.nextDueImmichRow(now: queueNow)?.id, first?.id,
                   "reading is repeatable: a read claims nothing")

        _ = try store.markImmichUploaded(id: first!.id)
        checkEqual(try store.nextDueImmichRow(now: queueNow)?.stem, "B",
                   "a settled row is never read again")
    }

    // MARK: settling

    do {
        let root = try tempLibrary("settle")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try queue(root, [entry("A", file: "A.JPG"), entry("B", file: "B.JPG"),
                                     entry("C", file: "C.JPG")])
        let a = try store.nextDueImmichRow(now: queueNow)!
        checkEqual(a.stem, "A", "the first row is read")
        checkEqual(try store.markImmichUploaded(id: a.id, assetID: "asset-1"), true,
                   "a row can be marked uploaded")
        let done = try row(store, "A")
        checkEqual(done?.status, .done, "the row is done")
        checkEqual(done?.immichAssetID, "asset-1", "the Immich asset id is recorded")
        checkEqual(done?.nextRetryAt, 0, "a done row has no retry time")
        check(!(try store.markImmichUploaded(id: a.id)),
              "marking a settled row uploaded again is a no-op")

        let b = try store.nextDueImmichRow(now: queueNow)!
        checkEqual(try store.markImmichFailedPermanently(id: b.id, lastError: "gone"), true,
                   "a row can be marked failed")
        let failed = try row(store, "B")
        checkEqual(failed?.status, .failed, "the row is failed")
        checkEqual(failed?.lastError, "gone", "the reason is recorded")
        checkEqual(failed?.nextRetryAt, 0, "a failed row has no retry time")
        checkEqual(try store.nextDueImmichRow(now: queueNow)?.stem, "C",
                   "the settled rows are behind us")

        // Long errors are clipped: `last_error` is a diagnostic, not a log.
        let c = try store.nextDueImmichRow(now: queueNow)!
        let long = String(repeating: "x", count: 900)
        check(try store.markImmichFailedPermanently(id: c.id, lastError: long),
              "a row can fail with a long reason")
        checkEqual(try row(store, "C")?.lastError?.count, LibraryStore.immichLastErrorLimit,
                   "last_error is clipped to its limit")

        checkEqual(try store.immichQueueCounts(), ImmichQueueCounts(done: 1, failed: 2),
                   "counts follow the three states")
        check(try store.nextImmichRetryAt() == nil,
              "with nothing pending there is no next retry time")

        // Retry is what the API's "retry failed" does: failed rows become
        // pending and due, with the backoff starting over.
        checkEqual(try store.retryFailedImmichRows(now: queueNow + 5), 2, "both failed rows requeued")
        checkEqual(try row(store, "B")?.status, .pending, "a requeued row is pending")
        checkEqual(try row(store, "B")?.attempts, 0, "a requeued row starts its attempts over")
        checkEqual(try row(store, "B")?.nextRetryAt, queueNow + 5, "a requeued row is due at once")
        checkEqual(try row(store, "B")?.lastError, "gone",
                   "the previous reason survives until the row succeeds")
        checkEqual(try store.retryFailedImmichRows(), 0, "retrying with nothing failed is a no-op")
        check(try store.nextDueImmichRow(now: queueNow + 5) != nil
              && (try store.nextDueImmichRow(now: queueNow + 5) != nil),
              "the requeued rows are due again")
    }

    // MARK: attempts are charged by failures, and the backoff runs from them

    do {
        let root = try tempLibrary("backoff")
        defer { try? FileManager.default.removeItem(at: root) }
        checkEqual(LibraryStore.immichRetryDelay(attempts: 1), 60_000, "first retry waits 1 min")
        checkEqual(LibraryStore.immichRetryDelay(attempts: 2), 120_000, "second waits 2 min")
        checkEqual(LibraryStore.immichRetryDelay(attempts: 3), 240_000, "third waits 4 min")
        checkEqual(LibraryStore.immichRetryDelay(attempts: 5), 960_000, "fifth waits 16 min")
        checkEqual(LibraryStore.immichRetryDelay(attempts: 6), 1_800_000, "sixth hits the 30 min ceiling")
        checkEqual(LibraryStore.immichRetryDelay(attempts: 40), 1_800_000, "the ceiling holds")
        checkEqual(LibraryStore.immichRetryDelay(attempts: 0), 60_000, "a fresh row waits 1 min")

        let store = try queue(root, [entry("A", file: "A.JPG")])
        let read = try store.nextDueImmichRow(now: queueNow)!
        checkEqual(read.attempts, 0, "reading a row charges nothing")
        checkEqual(try store.scheduleImmichRetry(id: read.id, lastError: "timed out",
                                                 now: queueNow),
                   ImmichRetry(attempts: 1, nextRetryAt: queueNow + 60_000),
                   "a failure charges one attempt and waits a minute")
        checkEqual(try row(store, "A")?.status, .pending, "a retried row stays pending")
        checkEqual(try row(store, "A")?.lastError, "timed out", "the reason is recorded")
        check(try store.nextDueImmichRow(now: queueNow + 59_999) == nil,
              "a backed-off row is not due a millisecond early")

        let due = try store.nextDueImmichRow(now: queueNow + 60_000)!
        checkEqual(due.attempts, 1, "reading the due row again charges nothing")
        // The delay counts from the failure: a failure five minutes into the
        // transfer waits two minutes from there, not from the read.
        let slowFailure = queueNow + 60_000 + 300_000
        checkEqual(try store.scheduleImmichRetry(id: due.id, lastError: "slow", now: slowFailure),
                   ImmichRetry(attempts: 2, nextRetryAt: slowFailure + 120_000),
                   "the failure's own time is the backoff's start")

        // A settled row takes no further settle, so a second write with the same
        // id cannot move the retry time it already recorded.
        check(try store.markImmichUploaded(id: due.id), "the row uploads on a later attempt")
        checkEqual(try row(store, "A")?.attempts, 2,
                   "a success keeps the failures it took to get there")
        check(!(try store.markImmichFailedPermanently(id: due.id, lastError: "late")),
              "a done row cannot be failed")
        check(try store.scheduleImmichRetry(id: due.id, lastError: "late",
                                            now: slowFailure) == nil,
              "a done row cannot be retried")
        check(try store.scheduleImmichRetry(id: 9_999, lastError: "late",
                                            now: slowFailure) == nil,
              "an unknown row is not retried")
        checkEqual(try row(store, "A")?.lastError, nil, "a done row carries no error")
    }

    // MARK: idle is "nothing pending"

    do {
        let root = try tempLibrary("idle")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try queue(root, [entry("A", file: "A.JPG"), entry("B", file: "B.JPG")])
        check(!(try store.immichQueueCounts().isIdle), "a pending row is work")

        let a = try store.nextDueImmichRow(now: queueNow)!
        _ = try store.markImmichUploaded(id: a.id)
        check(!(try store.immichQueueCounts().isIdle),
              "an uploaded row beside a pending one is not idle yet")

        let b = try store.nextDueImmichRow(now: queueNow)!
        _ = try store.markImmichFailedPermanently(id: b.id, lastError: "no")
        let settled = try store.immichQueueCounts()
        checkEqual(settled, ImmichQueueCounts(done: 1, failed: 1), "one done, one failed")
        check(settled.isIdle, "uploaded and failed rows are settled: the queue is idle")
        checkEqual(settled.total, 2, "the total still counts them")
    }

    // MARK: queue fields survive the round trip

    do {
        let root = try tempLibrary("fields")
        defer { try? FileManager.default.removeItem(at: root) }
        let edit = ImmichEdit(crop: CropRect(x: 0.25, y: 0.25, w: 0.5, h: 0.5), tilt: 2.5,
                              quarterTurns: 1)
        let store = try queue(root, [entry("A", file: "A.JPG", capture: 1_714_694_401_234,
                                           edit: edit.json)])
        let stored = try row(store, "A")
        checkEqual(stored?.captureMTime, 1_714_694_401_234, "capture_mtime round-trips")
        checkEqual(stored?.editJSON, edit.json, "edit_json round-trips")
        checkEqual(ImmichEdit.decode(stored?.editJSON), edit, "the edit decodes back to the same value")
        checkEqual(stored?.kind, .jpg, "the kind round-trips")
        checkEqual(stored?.archivePath, "A.JPG", "the archive path round-trips")
    }

    // MARK: an empty queue

    do {
        let root = try tempLibrary("empty")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        checkEqual(try store.immichQueueCounts(), ImmichQueueCounts(), "a fresh database has no rows")
        check(try store.nextImmichRetryAt() == nil, "an empty queue has no next retry time")
        check(try store.nextDueImmichRow(now: queueNow) == nil, "nothing is due")
        check(try store.immichQueueCounts().isIdle, "an empty queue is idle")
    }
}

// MARK: - The uploader

func suiteImmichUploader() throws {
    // MARK: the safety gates

    do {
        let root = try tempLibrary("gates")
        defer { try? FileManager.default.removeItem(at: root) }
        let local = URL(string: "http://127.0.0.1:2283")!
        let remote = URL(string: "https://immich.example.com")!

        func refusal(_ mode: LibraryMode, _ origin: URL) -> ImmichUploader.Refusal? {
            do {
                _ = try ImmichUploader(root: root, origin: origin, apiKey: "k",
                                       sender: StubSender(), mode: mode)
                return nil
            } catch let refusal as ImmichUploader.Refusal {
                return refusal
            } catch {
                return nil
            }
        }

        checkEqual(refusal(.fixture, local), .fixture, "fixture mode never uploads")
        checkEqual(refusal(.fixture, remote), .fixture,
                   "fixture mode refuses before the host is even looked at")
        checkEqual(refusal(.dev, remote), .notLoopback(host: "immich.example.com"),
                   "a DEV build may only reach loopback")
        check(refusal(.dev, local) == nil, "a DEV build accepts a loopback Immich")
        check(refusal(.dev, URL(string: "http://localhost:2283")!) == nil,
              "localhost is loopback")
        check(refusal(.real, remote) == nil, "REAL mode may reach any Immich origin")
        check(FileManager.default.fileExists(atPath: spoolRoot(root).path),
              "the uploader prepares its disposable spool folder")
        check(FileManager.default.fileExists(atPath: rootLockURL(root).path),
              "and its library-root lock file")
    }

    // MARK: one uploader per library root

    do {
        let root = try tempLibrary("root-lock")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "A.JPG", bytes: baselineJPEG)
        let store = try queue(root, [entry("A", file: "A.JPG")])
        let sender = StubSender()
        let first = try ImmichUploader(root: root, origin: immichOrigin, sender: sender,
                                       mode: .dev, clock: TestClock().read)

        var secondRefusal: ImmichUploader.Refusal?
        do {
            _ = try ImmichUploader(root: root, origin: immichOrigin, sender: StubSender(),
                                   mode: .dev, clock: TestClock().read)
        } catch let refusal as ImmichUploader.Refusal {
            secondRefusal = refusal
        } catch {}
        checkEqual(secondRefusal, .alreadyRunning(path: rootLockURL(root).path),
                   "a second uploader on the same root fails fast")
        check(sender.uploaded().isEmpty, "and no upload happened while it tried")

        let result = try awaitAsync("root-lock") { try await first.uploadDue() }
        checkEqual(result.uploaded, 1, "the lock holder still uploads")
        checkEqual(try store.immichQueueCounts(), ImmichQueueCounts(done: 1), "and settles its row")
    }

    // MARK: the work folder is wiped on start

    do {
        let root = try tempLibrary("work-wipe")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "A.JPG", bytes: baselineJPEG)
        _ = try queue(root, [entry("A", file: "A.JPG")])
        // What a crash and an older uploader leave behind: renders, a multipart
        // spool and the lock file itself (which holds no lock without a holder).
        let work = spoolRoot(root)
        let worker = work.appendingPathComponent("worker-crashed", isDirectory: true)
        try FileManager.default.createDirectory(at: worker, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 4).write(to: worker.appendingPathComponent("lock"))
        try Data(repeating: 0x42, count: 4).write(to: work.appendingPathComponent("stale-edit.jpg"))
        let lock = rootLockURL(root)
        try FileManager.default.createDirectory(at: lock.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data().write(to: lock)

        let sender = StubSender()
        let uploader = try ImmichUploader(root: root, origin: immichOrigin, sender: sender,
                                          mode: .dev, clock: TestClock().read)
        check(FileManager.default.fileExists(atPath: work.path), "immich-tmp is recreated")
        checkEqual(workEntries(root), [], "and everything the last run left is gone")
        check(!FileManager.default.fileExists(atPath: worker.path),
              "an abandoned worker folder is gone with it")
        let attributes = try FileManager.default.attributesOfItem(atPath: work.path)
        checkEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700,
                   "the recreated folder is private")

        let result = try awaitAsync("work-wipe") { try await uploader.uploadDue() }
        checkEqual(result.uploaded, 1, "the new uploader works on the wiped folder")
    }

    // MARK: a clean pass

    do {
        let root = try tempLibrary("pass")
        defer { try? FileManager.default.removeItem(at: root) }
        let modified = Date(timeIntervalSince1970: 1_714_694_500)
        try writeArchive(root, "IMG_0001.JPG", bytes: baselineJPEG, modified: modified)
        try writeArchive(root, "IMG_0001.RAF", bytes: Data(repeating: 0x42, count: 32), modified: modified)
        let store = try queue(root, [entry("IMG_0001", .jpg, file: "IMG_0001.JPG",
                                          capture: queueNow),
                                     entry("IMG_0001", .raw, file: "IMG_0001.RAF",
                                           capture: queueNow + 500)])
        let clock = TestClock()
        let sender = StubSender()
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          apiKey: "secret-key", sender: sender, mode: .dev,
                                          clock: clock.read)

        let result = try awaitAsync("pass") { try await uploader.uploadDue() }
        checkEqual(result.claimed, 2, "both rows claimed")
        checkEqual(result.uploaded, 2, "both rows uploaded")
        checkEqual(result.failed, 0, "nothing failed")
        checkEqual(result.retrying, 0, "nothing is waiting for a retry")

        let calls = sender.uploaded()
        checkEqual(calls.count, 2, "the client was called once per row")
        checkEqual(calls.map(\.deviceAssetId), ["IMG_0001", "IMG_0001"],
                   "the asset id is the uppercased stem")
        checkEqual(calls.map(\.filename), [nil, nil] as [String?],
                   "an archived original keeps its own name")
        checkEqual(calls.first?.fileCreatedAt, Date(timeIntervalSince1970: 1_714_694_400),
                   "the capture time comes from the queue row")
        checkClose(calls.first?.fileModifiedAt.timeIntervalSince1970 ?? 0, 1_714_694_500, 0.01,
                   "the modification time comes from the file")
        checkEqual(calls.first?.bytes.count, baselineJPEG.count, "the archived bytes are sent")
        checkEqual(calls.last?.fileCreatedAt, Date(timeIntervalSince1970: 1_714_694_400.5),
                   "a RAW keeps its own capture time")

        checkEqual(try store.immichQueueCounts(), ImmichQueueCounts(done: 2), "both rows are done")
        let uploaded = try store.immichQueue(sessionID: queueSession)
        checkEqual(uploaded.map(\.attempts), [0, 0],
                   "a row that uploaded first time records no failure")
        check(try store.nextImmichRetryAt() == nil, "a drained queue has nothing pending")
        check(try store.immichQueueCounts().isIdle, "and is idle although the rows stay")

        let second = try awaitAsync("pass-again") { try await uploader.uploadDue() }
        check(second.nothingDue, "a done row is never read again")
        checkEqual(sender.uploaded().count, 2, "and never uploaded again")
        checkEqual(try store.immichQueue(sessionID: queueSession).map(\.attempts), [0, 0],
                   "an idle pass charges no attempt either")

        let status = try awaitAsync("status") { try await uploader.status() }
        checkEqual(status, ImmichQueueCounts(done: 2), "status reports the queue")
    }

    // MARK: failure classification

    do {
        let root = try tempLibrary("failures")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "MISSING_NEXT.JPG", bytes: baselineJPEG)
        try writeArchive(root, "TERMINAL.JPG", bytes: baselineJPEG)
        try writeArchive(root, "TRANSIENT.JPG", bytes: baselineJPEG)
        let store = try queue(root, [entry("GONE", file: "GONE.JPG"),
                                     entry("TERMINAL", file: "TERMINAL.JPG"),
                                     entry("TRANSIENT", file: "TRANSIENT.JPG"),
                                     entry("MISSING_NEXT", file: "MISSING_NEXT.JPG")])
        let clock = TestClock()
        let sender = StubSender()
        sender.failAlways(ImmichError.http(status: 400, message: "unacceptable"), stem: "TERMINAL")
        sender.failAlways(ImmichError.http(status: 503, message: "busy"), stem: "TRANSIENT")
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          sender: sender, mode: .dev, clock: clock.read)

        let result = try awaitAsync("failures") { try await uploader.uploadDue() }
        checkEqual(result.claimed, 4, "every due row was claimed")
        checkEqual(result.uploaded, 1, "the readable row still went up")
        checkEqual(result.failed, 2, "the missing file and the 400 are terminal")
        checkEqual(result.retrying, 1, "a 503 is worth retrying")

        let gone = try row(store, "GONE")
        checkEqual(gone?.status, .failed, "a missing archived file fails its row")
        checkEqual(gone?.attempts, 0, "a permanent failure charges no retry attempt")
        check(gone?.lastError?.contains("archive/\(queueFolder)/GONE.JPG") == true,
              "the failure names the missing file")
        checkEqual(try row(store, "TERMINAL")?.status, .failed, "a 400 fails the row for good")
        check(try row(store, "TERMINAL")?.lastError?.contains("400") == true,
              "the failure keeps Immich's status")

        let transient = try row(store, "TRANSIENT")
        checkEqual(transient?.status, .pending, "a 503 keeps the row pending")
        checkEqual(transient?.nextRetryAt, queueNow + 60_000, "and backs off one minute")
        checkEqual(transient?.attempts, 1, "a failure charges exactly one attempt")
        check(try row(store, "MISSING_NEXT")?.status == .done,
              "a bad row never blocks the rows behind it")

        checkEqual(try store.immichQueueCounts(),
                   ImmichQueueCounts(pending: 1, done: 1, failed: 2), "counts reflect the pass")
        check(!(try store.immichQueueCounts().isIdle), "a pending row keeps the queue busy")

        // Not due yet, then due: the backoff is enforced by the queue itself.
        clock.now = queueNow + 59_999
        let idle = try awaitAsync("not-due") { try await uploader.uploadDue() }
        check(idle.nothingDue, "a backed-off row is not retried early")
        clock.now = queueNow + 60_000
        let retried = try awaitAsync("due") { try await uploader.uploadDue() }
        checkEqual(retried.claimed, 1, "the backed-off row is read when due")
        checkEqual(retried.retrying, 1, "still failing, so it backs off again")
        checkEqual(try row(store, "TRANSIENT")?.nextRetryAt, queueNow + 60_000 + 120_000,
                   "the second failure waits two minutes")
        checkEqual(try row(store, "TRANSIENT")?.attempts, 2, "two failures, two attempts")

        // A single 401/403/408/429 is transient: the key or the server can be fixed.
        for status in [401, 403, 408, 429] {
            let other = try tempLibrary("transient-\(status)")
            defer { try? FileManager.default.removeItem(at: other) }
            try writeArchive(other, "A.JPG", bytes: baselineJPEG)
            let otherStore = try queue(other, [entry("A", file: "A.JPG")])
            let otherSender = StubSender()
            otherSender.failAlways(ImmichError.http(status: status, message: "later"), stem: "A")
            let otherUploader = try ImmichUploader(
                root: other, origin: immichOrigin, sender: otherSender, mode: .dev,
                clock: TestClock().read)
            let outcome = try awaitAsync("transient-\(status)") {
                try await otherUploader.uploadDue()
            }
            checkEqual(outcome.retrying, 1, "HTTP \(status) is retryable")
            checkEqual(try row(otherStore, "A")?.status, .pending, "HTTP \(status) keeps the row")
        }

        // A transport failure is transient too; an unknown failure is not worth
        // spinning on, so it settles the row rather than looping forever.
        let transportRoot = try tempLibrary("transport")
        defer { try? FileManager.default.removeItem(at: transportRoot) }
        try writeArchive(transportRoot, "A.JPG", bytes: baselineJPEG)
        let transportStore = try queue(transportRoot, [entry("A", file: "A.JPG")])
        let transportSender = StubSender()
        transportSender.failAlways(ImmichError.transport("connection refused"), stem: "A")
        let transportUploader = try ImmichUploader(
            root: transportRoot, origin: immichOrigin, sender: transportSender, mode: .dev,
            clock: TestClock().read)
        let transportOutcome = try awaitAsync("transport") {
            try await transportUploader.uploadDue()
        }
        checkEqual(transportOutcome.retrying, 1, "a transport error is retried")
        checkEqual(try row(transportStore, "A")?.status, .pending, "the row stays pending")
    }

    // MARK: the backoff runs from the failure, not from the read

    do {
        let root = try tempLibrary("failure-clock")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "A.JPG", bytes: baselineJPEG)
        let store = try queue(root, [entry("A", file: "A.JPG")])
        let clock = TestClock()
        let sender = StubSender()
        // A slow, failing transfer: five minutes pass between reading the row and
        // the moment it is settled.
        sender.onUpload = { _ in clock.advance(5 * 60_000) }
        sender.enqueue([ImmichError.http(status: 503, message: "busy")])
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          sender: sender, mode: .dev, clock: clock.read)

        let result = try awaitAsync("slow-failure") { try await uploader.uploadDue() }
        checkEqual(result.retrying, 1, "the slow failure is retried")
        checkEqual(try row(store, "A")?.nextRetryAt, queueNow + 5 * 60_000 + 60_000,
                   "the retry is a minute after the failure, not after the read")
        check(try store.nextDueImmichRow(now: queueNow + 5 * 60_000 + 59_999) == nil,
              "so it is not already due when the pass ends")
    }

    // MARK: the API key never reaches the queue

    do {
        let root = try tempLibrary("scrub")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "A.JPG", bytes: baselineJPEG)
        let store = try queue(root, [entry("A", file: "A.JPG")])
        let secret = "super-secret-key"
        let sender = StubSender()
        sender.failAlways(ImmichError.http(status: 400,
                                           message: "your key \(secret) is not allowed"),
                          stem: "A")
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          apiKey: secret, sender: sender, mode: .dev,
                                          clock: TestClock().read)
        _ = try awaitAsync("scrub") { try await uploader.uploadDue() }
        let reason = try row(store, "A")?.lastError ?? ""
        check(reason.contains("••••"), "the recorded reason is scrubbed")
        check(!reason.contains(secret), "the API key never lands in last_error")
        check(try row(store, "A")?.status == .failed, "the row failed for good")
    }

    // MARK: edited JPG-only keepers render on demand

    do {
        let root = try tempLibrary("render")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "DSCF0001.JPG", bytes: baselineJPEG)
        let edit = ImmichEdit(crop: CropRect(x: 0.25, y: 0.25, w: 0.5, h: 0.5), tilt: 0,
                              quarterTurns: 0)
        let store = try queue(root, [entry("DSCF0001", file: "DSCF0001.JPG",
                                           edit: edit.json)])
        let sender = StubSender()
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          sender: sender, mode: .dev, clock: TestClock().read)
        let result = try awaitAsync("render") { try await uploader.uploadDue() }
        checkEqual(result.uploaded, 1, "the edited keeper uploaded")

        let call = sender.uploaded().first
        checkEqual(call?.filename, "DSCF0001.JPG",
                   "the render goes up under the archived JPG's name")
        checkEqual(call?.deviceAssetId, "DSCF0001", "and keeps the photo's id")
        let probe = call.map { try? ImageCore.probe($0.bytes) } ?? nil
        checkEqual(probe?.width, 16, "the uploaded image is the cropped width")
        checkEqual(probe?.height, 12, "the uploaded image is the cropped height")
        checkEqual(workEntries(root), [], "the render is cleaned up after uploading")
        checkEqual(try row(store, "DSCF0001")?.status, .done, "the row is done")
        checkEqual(try row(store, "DSCF0001")?.immichAssetID, "asset-DSCF0001",
                   "the asset id Immich reported is recorded")

        // An identity edit is not a render: those bytes are the archived file.
        let plainRoot = try tempLibrary("render-identity")
        defer { try? FileManager.default.removeItem(at: plainRoot) }
        try writeArchive(plainRoot, "A.JPG", bytes: baselineJPEG)
        let identity = ImmichEdit(crop: nil, tilt: 0, quarterTurns: 0).json
        _ = try queue(plainRoot, [entry("A", file: "A.JPG", edit: identity)])
        let plainSender = StubSender()
        let plainUploader = try ImmichUploader(
            root: plainRoot, origin: immichOrigin, sender: plainSender, mode: .dev,
            clock: TestClock().read)
        _ = try awaitAsync("identity") { try await plainUploader.uploadDue() }
        checkEqual(plainSender.uploaded().first?.bytes, baselineJPEG,
                   "an identity edit uploads the archived bytes unchanged")
        checkEqual(plainSender.uploaded().first?.filename, nil,
                   "and keeps the archived name")
        checkEqual(workEntries(plainRoot), [], "no render was left behind")
    }

    // MARK: a render that fails twice then succeeds uploads the edit

    do {
        let root = try tempLibrary("render-retry")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "DSCF0010.JPG", bytes: baselineJPEG)
        let edit = ImmichEdit(crop: CropRect(x: 0, y: 0, w: 0.5, h: 0.5), tilt: 0,
                              quarterTurns: 0)
        let store = try queue(root, [entry("DSCF0010", file: "DSCF0010.JPG", edit: edit.json)])
        let clock = TestClock()
        let sender = StubSender()
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          sender: sender, mode: .dev, clock: clock.read)
        // The render cannot reach the disk: `immich-tmp` is a regular file
        // (ENOTDIR), which fails for any user, root included.
        try breakWorkDirectory(root)

        let first = try awaitAsync("render-retry-1") { try await uploader.uploadDue() }
        checkEqual(first.retrying, 1, "a render that cannot reach the disk is retried")
        checkEqual(first.uploaded, 0, "the unedited original is not uploaded in its place")
        checkEqual(sender.uploaded().count, 0, "nothing was sent")
        checkEqual(try row(store, "DSCF0010")?.status, .pending, "the row is still pending")
        checkEqual(try row(store, "DSCF0010")?.attempts, 1, "one failed render, one attempt")
        checkEqual(try row(store, "DSCF0010")?.nextRetryAt, queueNow + 60_000,
                   "it backs off like any other failure")
        check(try row(store, "DSCF0010")?.lastError?.contains("render the edit") == true,
              "the reason names the render")

        clock.now = queueNow + 60_000
        let second = try awaitAsync("render-retry-2") { try await uploader.uploadDue() }
        checkEqual(second.retrying, 1, "the second failed render still keeps the edit")
        checkEqual(try row(store, "DSCF0010")?.attempts, 2, "two failed renders, two attempts")
        checkEqual(try row(store, "DSCF0010")?.nextRetryAt, clock.now + 120_000,
                   "the second retry waits two minutes")

        // The disk is back: the third try renders the edit and sends it.
        try restoreWorkDirectory(root)
        clock.advance(120_000)
        let third = try awaitAsync("render-retry-3") { try await uploader.uploadDue() }
        checkEqual(third.uploaded, 1, "the third attempt uploads the edit")
        let call = sender.uploaded().first
        checkEqual(call?.filename, "DSCF0010.JPG", "the render goes up under the archived name")
        let probe = call.map { try? ImageCore.probe($0.bytes) } ?? nil
        checkEqual(probe?.width, 16, "the uploaded image is the rendered edit")
        checkEqual(probe?.height, 12, "and not the archived original")
        checkEqual(try row(store, "DSCF0010")?.status, .done, "the row is done")
        checkEqual(try row(store, "DSCF0010")?.attempts, 2,
                   "the success adds no attempt of its own")
        checkEqual(workEntries(root), [], "the render is cleaned up")
    }

    // MARK: a render that keeps failing falls back after N attempts

    do {
        let root = try tempLibrary("render-fallback")
        defer { try? FileManager.default.removeItem(at: root) }
        // Readable, but not a decodable image, so the render fails every time.
        let garbage = Data(repeating: 0x37, count: 128)
        try writeArchive(root, "DSCF0002.JPG", bytes: garbage)
        let edit = ImmichEdit(crop: CropRect(x: 0, y: 0, w: 0.5, h: 0.5), tilt: 3,
                              quarterTurns: 1)
        let store = try queue(root, [entry("DSCF0002", file: "DSCF0002.JPG", edit: edit.json)])
        let clock = TestClock()
        let sender = StubSender()
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          sender: sender, mode: .dev, clock: clock.read)

        for attempt in 1...ImmichUploader.renderFallbackAttempts {
            // Well past any backoff, so the row is always due for this attempt.
            if attempt > 1 { clock.advance(LibraryStore.immichRetryCeilingMilliseconds) }
            let result = try awaitAsync("render-fallback-\(attempt)") {
                try await uploader.uploadDue()
            }
            checkEqual(try row(store, "DSCF0002")?.attempts, Int64(attempt),
                       "failed render \(attempt) is charged to the row")
            if attempt < ImmichUploader.renderFallbackAttempts {
                checkEqual(result.retrying, 1,
                           "render failure \(attempt) keeps the edit for another try")
                checkEqual(sender.uploaded().count, 0,
                           "the original is not uploaded before the last attempt")
                checkEqual(try row(store, "DSCF0002")?.status, .pending,
                           "the row waits for the next attempt")
            } else {
                checkEqual(result.uploaded, 1,
                           "after \(attempt) failed renders the photo still reaches Immich")
                checkEqual(sender.uploaded().first?.bytes, garbage,
                           "the archived JPG is sent when the edit cannot be rendered")
                checkEqual(sender.uploaded().first?.filename, nil,
                           "the fallback keeps the archived name")
                checkEqual(try row(store, "DSCF0002")?.status, .done, "the row is done")
            }
        }
        checkEqual(workEntries(root), [], "the failed renders left nothing behind")
    }

    // MARK: a row whose path escapes the archive

    do {
        let root = try tempLibrary("unsafe-path")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "ESCAPE.JPG", bytes: baselineJPEG)
        // Finalize never writes this, but a hand-edited row must not walk out
        // of `archive/<date>/`.
        let store = try queue(root, [entry("ESCAPE", file: "../ESCAPE.JPG")])
        let sender = StubSender()
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          sender: sender, mode: .dev, clock: TestClock().read)
        let result = try awaitAsync("unsafe") { try await uploader.uploadDue() }
        checkEqual(result.failed, 1, "a path outside the archive fails its row")
        checkEqual(sender.uploaded().count, 0, "and nothing is read or uploaded")
        check(try row(store, "ESCAPE")?.lastError?.contains("inside the archive") == true,
              "the reason names the bad path")
    }

    // MARK: a cancelled run charges nothing and leaves the rows due

    do {
        let root = try tempLibrary("cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "A.JPG", bytes: baselineJPEG)
        try writeArchive(root, "B.JPG", bytes: baselineJPEG)
        let store = try queue(root, [entry("A", file: "A.JPG"), entry("B", file: "B.JPG")])
        let clock = TestClock()
        let sender = StubSender()
        sender.enqueue([CancellationError()])
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          sender: sender, mode: .dev, clock: clock.read)
        var cancelled = false
        do { _ = try awaitAsync("cancel") { try await uploader.uploadDue() } }
        catch is CancellationError { cancelled = true }
        catch {}
        check(cancelled, "a cancelled upload stops the pass")
        checkEqual(try store.immichQueueCounts(), ImmichQueueCounts(pending: 2),
                   "both rows are still pending")
        let left = try store.immichQueue(sessionID: queueSession)
        checkEqual(left.map(\.attempts), [0, 0], "a stopped run charges no attempt")
        check(left.allSatisfy { $0.nextRetryAt <= clock.now },
              "and its row is due at once, with nothing to give back")
        checkEqual(sender.uploaded().count, 1, "exactly one upload was attempted")
    }

    // MARK: the background worker and the retry API

    do {
        let root = try tempLibrary("worker")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "A.JPG", bytes: baselineJPEG)
        let store = try queue(root, [entry("A", file: "A.JPG")])
        let clock = TestClock()
        let sender = StubSender()
        sender.enqueue([ImmichError.http(status: 500, message: "later")])
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          sender: sender, mode: .dev, clock: clock.read)
        try awaitAsync("start") { await uploader.start() }

        var counts = ImmichQueueCounts()
        let deadline = Date().addingTimeInterval(10)
        repeat {
            counts = try awaitAsync("poll") { try await uploader.status() }
            if counts.done + counts.failed > 0 || sender.uploaded().count > 0 { break }
            usleep(20_000)
        } while Date() < deadline
        checkEqual(counts, ImmichQueueCounts(pending: 1), "the worker tried the row and backed it off")
        checkEqual(sender.uploaded().count, 1, "the worker made exactly one attempt")

        try awaitAsync("stop") { await uploader.stop() }
        try awaitAsync("stop-again") { await uploader.stop() }
        check(true, "stop is idempotent")

        // The API's retry: the failed row is due again and the worker picks it up.
        let requeued = try awaitAsync("retry") { try await uploader.retryFailed() }
        checkEqual(requeued, 0, "nothing is failed yet, so retry requeues nothing")
        let pending = try row(store, "A")!
        _ = try store.markImmichFailedPermanently(id: pending.id, lastError: "gave up")
        checkEqual(try awaitAsync("retry-2") { try await uploader.retryFailed() }, 1,
                   "retry requeues the failed row")
        checkEqual(try row(store, "A")?.status, .pending, "the row is pending again")
        checkEqual(try awaitAsync("pass-after-retry") {
            try await uploader.uploadDue()
        }.uploaded, 1, "the requeued row uploads")
        checkEqual(try store.immichQueueCounts(), ImmichQueueCounts(done: 1), "and is done")
    }

    // MARK: network failures do not spend an edit's render budget

    do {
        let root = try tempLibrary("render-budget")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "DSCF0020.JPG", bytes: baselineJPEG)
        let edit = ImmichEdit(crop: CropRect(x: 0, y: 0, w: 0.5, h: 0.5), tilt: 0,
                              quarterTurns: 0)
        let store = try queue(root, [entry("DSCF0020", file: "DSCF0020.JPG", edit: edit.json)])
        let clock = TestClock()
        let sender = StubSender()
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          sender: sender, mode: .dev, clock: clock.read)
        // Three network failures: the edit renders each time, the upload fails.
        sender.enqueue([ImmichError.transport("down"), ImmichError.transport("down"),
                        ImmichError.transport("down")])
        for pass in 1...3 {
            if pass > 1 { clock.advance(LibraryStore.immichRetryCeilingMilliseconds) }
            _ = try awaitAsync("budget-\(pass)") { try await uploader.uploadDue() }
        }
        checkEqual(try row(store, "DSCF0020")?.attempts, 3, "three failed uploads were charged")
        // Now one transient render failure: the edit must still be kept.
        try breakWorkDirectory(root)
        clock.advance(LibraryStore.immichRetryCeilingMilliseconds)
        let broken = try awaitAsync("budget-render") { try await uploader.uploadDue() }
        checkEqual(broken.retrying, 1, "one failed render after network trouble keeps the edit")
        try restoreWorkDirectory(root)
        clock.advance(LibraryStore.immichRetryCeilingMilliseconds)
        let done = try awaitAsync("budget-done") { try await uploader.uploadDue() }
        checkEqual(done.uploaded, 1, "the next pass uploads")
        let probe = sender.uploaded().last.map { try? ImageCore.probe($0.bytes) } ?? nil
        checkEqual(probe?.width, 16, "what went up is the rendered edit, not the original")
    }

    // MARK: a symlinked .photocull is refused, nothing outside is wiped

    do {
        let root = try tempLibrary("symlinked-state")
        let outside = try tempLibrary("symlinked-state-target")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { try? FileManager.default.removeItem(at: outside) }
        let state = root.appendingPathComponent(".photocull")
        try? FileManager.default.removeItem(at: state)
        let victim = outside.appendingPathComponent("immich-tmp/keep.txt")
        try FileManager.default.createDirectory(at: victim.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: victim)
        try FileManager.default.createSymbolicLink(at: state, withDestinationURL: outside)
        var refused = false
        do {
            _ = try ImmichUploader(root: root, origin: immichOrigin, sender: StubSender(),
                                   mode: .dev, clock: TestClock().read)
        } catch { refused = true }
        check(refused, "an uploader refuses a .photocull that is a symlink")
        check(FileManager.default.fileExists(atPath: victim.path),
              "nothing outside the library was wiped")
    }

    // MARK: a second pass while one is in flight does nothing

    do {
        let root = try tempLibrary("reentrant")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "DSCF0030.JPG", bytes: baselineJPEG)
        _ = try queue(root, [entry("DSCF0030", file: "DSCF0030.JPG")])
        let sender = StubSender()
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          sender: sender, mode: .dev, clock: TestClock().read)
        let inner = LockedBox<Int>(-1)
        sender.onUpload = { _ in
            let semaphore = DispatchSemaphore(value: 0)
            Task {
                let result = try? await uploader.uploadDue()
                inner.update { $0 = result?.claimed ?? -2 }
                semaphore.signal()
            }
            semaphore.wait()
        }
        let outer = try awaitAsync("reentrant") { try await uploader.uploadDue() }
        checkEqual(outer.uploaded, 1, "the outer pass uploads the row")
        checkEqual(inner.snapshot(), 0, "a pass started meanwhile claims nothing")
        checkEqual(sender.uploaded().count, 1, "the row went up exactly once")
    }

    // MARK: a settle publishes the queue's new depth on the host's bus

    do {
        let root = try tempLibrary("events")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "IMG_0009.JPG", bytes: baselineJPEG)
        _ = try queue(root, [entry("IMG_0009", file: "IMG_0009.JPG")])
        // `photocull-serve` builds the bus before the uploader and hands it to
        // both (main.swift): a settle must reach `/api/events`, not just the
        // store, or a connected UI only sees the depth when it polls.
        let bus = CullEventBus()
        let seen = LockedBox<[CullEvent]>([])
        let stream = bus.subscribe()
        let reader = Task.detached {
            for await event in stream { seen.update { $0.append(event) } }
        }
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          sender: StubSender(), mode: .dev,
                                          clock: TestClock().read, events: bus)
        let result = try awaitAsync("events") { try await uploader.uploadDue() }
        checkEqual(result.uploaded, 1, "the row uploaded")

        var published: CullEvent?
        let deadline = Date().addingTimeInterval(10)
        repeat {
            published = seen.snapshot().last { event in
                if case .immichUpdated = event { return true }
                return false
            }
            if published != nil { break }
            usleep(20_000)
        } while Date() < deadline
        reader.cancel()
        checkEqual(published, .immichUpdated(pending: 0, failed: 0),
                   "the settle published immich_updated with the drained depth")
    }

    // MARK: post-Immich archive retention (opt-in)

    do {
        // 1. Default (nil) keeps archived files forever.
        let root = try tempLibrary("archive-keep")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeArchive(root, "DSCF0100.JPG", bytes: baselineJPEG)
        _ = try queue(root, [entry("DSCF0100", file: "DSCF0100.JPG")])
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          sender: StubSender(), mode: .dev,
                                          clock: TestClock().read)
        _ = try awaitAsync("keep") { try await uploader.uploadDue() }
        let pruned = try awaitAsync("keep-prune") { await uploader.pruneArchived() }
        checkEqual(pruned, 0, "nil retention prunes nothing")
        check(FileManager.default.fileExists(atPath: file.path),
              "archived file stays when retention is nil")
    }

    do {
        // 2. Immediate pruning (days: 0) deletes confirmed files and removes the empty folder.
        let root = try tempLibrary("archive-prune-now")
        defer { try? FileManager.default.removeItem(at: root) }
        let jpg = try writeArchive(root, "DSCF0101.JPG", bytes: baselineJPEG)
        let raw = try writeArchive(root, "DSCF0101.RAF", bytes: Data("raf".utf8))
        let folder = jpg.deletingLastPathComponent()
        _ = try queue(root, [
            entry("DSCF0101", .jpg, file: "DSCF0101.JPG"),
            entry("DSCF0101", .raw, file: "DSCF0101.RAF"),
        ])
        let clock = TestClock()
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          sender: StubSender(), mode: .dev,
                                          archiveRetentionDays: 0, clock: clock.read)
        _ = try awaitAsync("prune-now-up") { try await uploader.uploadDue() }
        let pruned = try awaitAsync("prune-now") { await uploader.pruneArchived() }
        checkEqual(pruned, 2, "both JPG and RAW pruned immediately when days == 0")
        check(!FileManager.default.fileExists(atPath: jpg.path), "archived JPG removed")
        check(!FileManager.default.fileExists(atPath: raw.path), "archived RAW removed")
        check(!FileManager.default.fileExists(atPath: folder.path),
              "empty archive session folder removed")
        let store = try LibraryStore(root: root)
        defer { store.close() }
        let rows = try store.immichQueue(sessionID: queueSession)
        checkEqual(rows.count, 2, "queue rows stay for audit/status")
        check(rows.allSatisfy { $0.status == .done && $0.immichAssetID != nil && $0.prunedAt == clock.now },
              "pruned rows remain done with asset id and pruned_at recorded")
        let again = try awaitAsync("prune-now-again") { await uploader.pruneArchived() }
        checkEqual(again, 0, "second prune pass is a no-op")
    }

    do {
        // 3. Delayed pruning (days: 7) waits until 7 days after completed_at, and keeps
        //    non-empty session folders intact.
        let root = try tempLibrary("archive-prune-delay")
        defer { try? FileManager.default.removeItem(at: root) }
        let jpg = try writeArchive(root, "DSCF0102.JPG", bytes: baselineJPEG)
        let extra = try writeArchive(root, "NOTES.TXT", bytes: Data("keep me".utf8))
        _ = try queue(root, [entry("DSCF0102", file: "DSCF0102.JPG")])
        let clock = TestClock()
        let uploader = try ImmichUploader(root: root, origin: immichOrigin,
                                          sender: StubSender(), mode: .dev,
                                          archiveRetentionDays: 7, clock: clock.read)
        _ = try awaitAsync("delay-up") { try await uploader.uploadDue() }
        clock.advance(6 * 86_400_000)
        checkEqual(try awaitAsync("delay-6d") { await uploader.pruneArchived() }, 0,
                   "nothing pruned before retention window elapses")
        check(FileManager.default.fileExists(atPath: jpg.path), "JPG still kept at 6 days")
        clock.advance(86_400_000)
        checkEqual(try awaitAsync("delay-7d") { await uploader.pruneArchived() }, 1,
                   "JPG pruned once 7 days elapse")
        check(!FileManager.default.fileExists(atPath: jpg.path), "JPG removed at 7 days")
        check(FileManager.default.fileExists(atPath: extra.path),
              "untracked file and its non-empty folder stay untouched")
    }

    do {
        // 4. Missing asset id, live session folder, and symlinked file are all refused.
        let root = try tempLibrary("archive-prune-guards")
        defer { try? FileManager.default.removeItem(at: root) }
        let noIDFolder = root.appendingPathComponent("archive/2026-04-01", isDirectory: true)
        try FileManager.default.createDirectory(at: noIDFolder, withIntermediateDirectories: true)
        let noIDFile = noIDFolder.appendingPathComponent("NOID.JPG")
        try baselineJPEG.write(to: noIDFile)

        let liveFolder = root.appendingPathComponent("archive/2026-04-02", isDirectory: true)
        try FileManager.default.createDirectory(at: liveFolder, withIntermediateDirectories: true)
        let liveFile = liveFolder.appendingPathComponent("LIVE.JPG")
        try baselineJPEG.write(to: liveFile)

        let victim = root.appendingPathComponent("outside.jpg")
        try baselineJPEG.write(to: victim)
        let symFolder = root.appendingPathComponent("archive/2026-04-03", isDirectory: true)
        try FileManager.default.createDirectory(at: symFolder, withIntermediateDirectories: true)
        let symFile = symFolder.appendingPathComponent("SYM.JPG")
        try FileManager.default.createSymbolicLink(at: symFile, withDestinationURL: victim)

        let store = try LibraryStore(root: root)
        try store.createSession(id: "s-noid", date: "2026-04-01", folderName: "2026-04-01", now: 1)
        _ = try store.beginFinalize(sessionID: "s-noid")
        try store.stageImmichRows(sessionID: "s-noid",
                                  entries: [entry("NOID", file: "NOID.JPG")])
        _ = try store.finalize(sessionID: "s-noid", now: 2)
        let noIDRow = try store.nextDueImmichRow(now: 10)!
        _ = try store.markImmichUploaded(id: noIDRow.id, assetID: nil, now: 10)

        try store.createSession(id: "s-live-old", date: "2026-04-02", folderName: "2026-04-02", now: 1)
        _ = try store.beginFinalize(sessionID: "s-live-old")
        try store.stageImmichRows(sessionID: "s-live-old",
                                  entries: [entry("LIVE", file: "LIVE.JPG")])
        _ = try store.finalize(sessionID: "s-live-old", now: 2)
        let liveRow = try store.nextDueImmichRow(now: 10)!
        _ = try store.markImmichUploaded(id: liveRow.id, assetID: "asset-live", now: 10)
        // A new open session now owns folder_name 2026-04-02.
        try store.createSession(id: "s-live-new", date: "2026-04-02", folderName: "2026-04-02", now: 20)

        try store.createSession(id: "s-sym", date: "2026-04-03", folderName: "2026-04-03", now: 1)
        _ = try store.beginFinalize(sessionID: "s-sym")
        try store.stageImmichRows(sessionID: "s-sym",
                                  entries: [entry("SYM", file: "SYM.JPG")])
        _ = try store.finalize(sessionID: "s-sym", now: 2)
        let symRow = try store.nextDueImmichRow(now: 10)!
        _ = try store.markImmichUploaded(id: symRow.id, assetID: "asset-sym", now: 10)

        let pruned = ArchiveRetention.prune(store: store,
                                            archiveRoot: root.appendingPathComponent("archive"),
                                            days: 0, now: 100)
        store.close()
        checkEqual(pruned, 0, "none of the guarded rows are pruned")
        check(FileManager.default.fileExists(atPath: noIDFile.path), "row without asset id kept")
        check(FileManager.default.fileExists(atPath: liveFile.path), "live session folder kept")
        check(FileManager.default.fileExists(atPath: victim.path), "symlink target untouched")
    }
}
