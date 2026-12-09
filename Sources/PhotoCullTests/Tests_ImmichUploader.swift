import Foundation
import PhotoCullCore
import PhotoCullHost
import PhotoCullImage
import PhotoCullImmich
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Covers the unified Immich hand-off (docs/ARCHITECTURE.md §2.3, §5):
//
//   * `LibraryStore+ImmichQueue.swift` — claiming, settling, backoff and the
//     status counts on the SQLite queue;
//   * `PhotoCullHost/ImmichUploader.swift` — the actor that drives those rows,
//     its safety gates, the on-demand render of a JPG-only edited keeper, and
//     per-file failure classification.
//
// Every library is a throwaway directory under the harness temp root, every
// upload goes to a stub sender, and no test names or reads a real library path.
// Nothing here talks to an Immich server.

/// A real baseline JPEG, 32×24, encoded once and embedded so the render path is
/// exercised the same way on macOS and Linux (image-core decodes it in both).
private let baselineJPEG = Data(base64Encoded: """
/9j/4AAQSkZJRgABAQAASABIAAD/4QBARXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAAIKADAAQAAAABAAAAGAAAAAD/7QA4UGhvdG9zaG9wIDMuMAA4QklNBAQAAAAAAAA4QklNBCUAAAAAABDUHYzZjwCyBOmACZjs+EJ+/8AAEQgAGAAgAwEiAAIRAQMRAf/EAB8AAAEFAQEBAQEBAAAAAAAAAAABAgMEBQYHCAkKC//EALUQAAIBAwMCBAMFBQQEAAABfQECAwAEEQUSITFBBhNRYQcicRQygZGhCCNCscEVUtHwJDNicoIJChYXGBkaJSYnKCkqNDU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6g4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2drh4uPk5ebn6Onq8fLz9PX29/j5+v/EAB8BAAMBAQEBAQEBAQEAAAAAAAABAgMEBQYHCAkKC//EALURAAIBAgQEAwQHBQQEAAECdwABAgMRBAUhMQYSQVEHYXETIjKBCBRCkaGxwQkjM1LwFWJy0QoWJDThJfEXGBkaJicoKSo1Njc4OTpDREVGR0hJSlNUVVZXWFlaY2RlZmdoaWpzdHV2d3h5eoKDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uLj5OXm5+jp6vLz9PX29/j5+v/bAEMAAQEBAQEBAgEBAgMCAgIDBAMDAwMEBQQEBAQEBQYFBQUFBQUGBgYGBgYGBgcHBwcHBwgICAgICQkJCQkJCQkJCf/bAEMBAQEBAgICBAICBAkGBQYJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCf/dAAQAAv/aAAwDAQACEQMRAD8A+2KK/nP/AOH/AJ/1Sb/yvf8A3uo/4f8An/VJv/K9/wDe6v5P/wCJMfEr/oW/+VaH/wAsP+VH/in54u/9Cj/yvhv/AJcf6UFFfgf/AMPwf+qYf+Vr/wC4KP8Ah+D/ANUw/wDK1/8AcFf5E/8AEp3iB/0L/wDyrR/+WH/ex/xI14pf9Cv/AMrYf/5af//Q/h3ooor/AEwPy8/rwooor/Ec/wC5A//Z
""")!

private let queueDate = "2024-05-03"
private let queueSession = "session-1"
/// Fixed clock for the backoff checks: 2024-05-03T00:00:00Z.
private let queueNow: Int64 = 1_714_694_400_000

// MARK: - Fixtures

private func tempLibrary(_ tag: String) throws -> URL {
    try makeTempDir("immich-\(tag)")
}

/// Creates one open session, finalizes it and enqueues `entries` — the real
/// path Finalize uses, so the queue rows are whatever the schema allows.
private func queue(_ root: URL, _ entries: [ImmichQueueEntry]) throws -> LibraryStore {
    let store = try LibraryStore(root: root)
    try store.createSession(id: queueSession, date: queueDate, folderName: "2024-05-03-shoot")
    try store.beginFinalize(sessionID: queueSession)
    try store.finalize(sessionID: queueSession, immich: entries)
    return store
}

private func archiveURL(_ root: URL, _ name: String) -> URL {
    root.appendingPathComponent("archive", isDirectory: true)
        .appendingPathComponent(queueDate, isDirectory: true)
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

private func tempRootEntries(_ root: URL) throws -> [String] {
    let path = root.appendingPathComponent(".photocull/immich-tmp").path
    return (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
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
    /// Called before recording, so a test can hold an upload in flight.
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
                fileModifiedAt: Date, filename: String?) async throws {
        onUpload?(deviceAssetId)
        // Read the bytes while the file exists: the uploader deletes its render
        // as soon as the call returns, and a test wants what was sent.
        let bytes = (try? Data(contentsOf: file)) ?? Data()
        let error = record(Call(path: file.lastPathComponent, deviceAssetId: deviceAssetId,
                               fileCreatedAt: fileCreatedAt, fileModifiedAt: fileModifiedAt,
                               filename: filename, bytes: bytes))
        if let error { throw error }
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
    // MARK: claim

    do {
        let root = try tempLibrary("claim")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try queue(root, [entry("A", file: "A.JPG"),
                                     entry("B", .raw, file: "B.RAF")])
        checkEqual(try store.immichQueueCounts(), ImmichQueueCounts(pending: 2),
                   "finalize enqueues two pending rows")

        let claimed = try store.claimImmichRows(now: queueNow, limit: 1)
        checkEqual(claimed.count, 1, "a claim takes at most `limit` rows")
        checkEqual(claimed.first?.stem, "A", "oldest row (by id) first")
        checkEqual(claimed.first?.attempts, 1, "a claim charges one attempt")
        checkEqual(claimed.first?.status, .pending, "a claimed row is still pending")
        checkEqual(claimed.first?.nextRetryAt,
                   queueNow + LibraryStore.immichClaimLeaseMilliseconds,
                   "a claim writes the lease into next_retry_at")

        let again = try store.claimImmichRows(now: queueNow, limit: 10)
        checkEqual(again.map(\.stem), ["B"], "a second claim skips the leased row")
        checkEqual(try store.claimImmichRows(now: queueNow + 1, limit: 10).count, 0,
                   "nothing is claimable while both rows are leased")

        // A lease expires: the row comes back on its own, so a crashed uploader
        // costs a delay, not a photo.
        let later = queueNow + LibraryStore.immichClaimLeaseMilliseconds + 1
        checkEqual(try store.claimImmichRows(now: later, limit: 10).map(\.stem), ["A", "B"],
                   "rows become claimable again when their lease runs out")
        checkEqual(try row(store, "A")?.attempts, 2, "the retry charges a second attempt")
    }

    // MARK: two connections never claim the same row

    do {
        let root = try tempLibrary("two-connections")
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try queue(root, [entry("A", file: "A.JPG"), entry("B", file: "B.JPG")])
        let other = try LibraryStore(root: root)

        let first = try writer.claimImmichRows(now: queueNow, limit: 5, lease: 1)
        let second = try other.claimImmichRows(now: queueNow, limit: 5)
        checkEqual(first.count, 2, "the first connection claims both rows")
        checkEqual(second.count, 0, "a second connection claims none of them")
        checkEqual(Set(first.map(\.id)).intersection(second.map(\.id)), [],
                   "no row is claimed twice")
        checkEqual(try pendingRows(writer), 2, "both rows are still pending")

        // A lease expires: another connection can take over. The row is still
        // pending throughout, so nothing is lost to a dead uploader.
        checkEqual(try other.claimImmichRows(now: queueNow, limit: 1).count, 0,
                   "a row is not taken before its lease ends")
        let taken = try other.claimImmichRows(now: queueNow + 1, limit: 1, lease: 1)
        checkEqual(taken.count, 1, "an expired lease is claimable by another connection")
        checkEqual(taken.first?.attempts, 2, "the takeover charges its own attempt")

        var zeroLeaseRefused = false
        do { _ = try writer.claimImmichRows(now: queueNow, limit: 1, lease: 0) }
        catch { zeroLeaseRefused = true }
        check(zeroLeaseRefused, "a claim without a lease is refused")
    }

    // MARK: settling

    do {
        let root = try tempLibrary("settle")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try queue(root, [entry("A", file: "A.JPG"), entry("B", file: "B.JPG"),
                                     entry("C", file: "C.JPG")])
        let claimed = try store.claimImmichRows(now: queueNow, limit: 3)
        checkEqual(claimed.count, 3, "three rows claimed")

        check(try store.markImmichUploaded(id: claimed[0].id, assetID: "asset-1"),
              "a claimed row can be marked uploaded")
        let done = try row(store, "A")
        checkEqual(done?.status, .done, "the row is done")
        checkEqual(done?.immichAssetID, "asset-1", "the Immich asset id is recorded")
        check(!(try store.markImmichUploaded(id: claimed[0].id)),
              "marking a settled row uploaded again is a no-op")

        check(try store.markImmichFailedPermanently(id: claimed[1].id, lastError: "gone"),
              "a claimed row can be marked failed")
        let failed = try row(store, "B")
        checkEqual(failed?.status, .failed, "the row is failed")
        checkEqual(failed?.lastError, "gone", "the reason is recorded")
        checkEqual(failed?.nextRetryAt, 0, "a failed row has no retry time")

        checkEqual(try store.immichQueueCounts(), ImmichQueueCounts(pending: 1, done: 1, failed: 1),
                   "counts follow the three states")
        checkEqual(try store.nextImmichRetryAt(),
                   queueNow + LibraryStore.immichClaimLeaseMilliseconds,
                   "only the pending row's retry time counts")

        // Long errors are clipped: `last_error` is a diagnostic, not a log.
        let long = String(repeating: "x", count: 900)
        check(try store.markImmichFailedPermanently(id: claimed[2].id, lastError: long),
              "a row can fail with a long reason")
        checkEqual(try row(store, "C")?.lastError?.count, LibraryStore.immichLastErrorLimit,
                   "last_error is clipped to its limit")

        // Retry is what the API's "retry failed" does: both failed rows become
        // pending and due, with the backoff starting over.
        checkEqual(try store.retryFailedImmichRows(now: queueNow + 5), 2, "both failed rows requeued")
        checkEqual(try row(store, "B")?.status, .pending, "a requeued row is pending")
        checkEqual(try row(store, "B")?.attempts, 0, "a requeued row starts its attempts over")
        checkEqual(try row(store, "B")?.nextRetryAt, queueNow + 5, "a requeued row is due at once")
        checkEqual(try row(store, "B")?.lastError, "gone",
                   "the previous reason survives until the row succeeds")
        checkEqual(try store.retryFailedImmichRows(), 0, "retrying with nothing failed is a no-op")
        checkEqual(try store.claimImmichRows(now: queueNow + 5, limit: 10).count, 2,
                   "the two requeued rows are claimable again")
    }

    // MARK: backoff and release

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
        let claimed = try store.claimImmichRows(now: queueNow, limit: 1)
        let at = try store.scheduleImmichRetry(id: claimed[0].id, lastError: "timed out", now: queueNow)
        checkEqual(at, queueNow + 60_000, "a retry is scheduled 1 min out")
        checkEqual(try row(store, "A")?.status, .pending, "a retried row stays pending")
        checkEqual(try row(store, "A")?.lastError, "timed out", "the reason is recorded")
        checkEqual(try store.claimImmichRows(now: queueNow + 59_999, limit: 1).count, 0,
                   "a scheduled retry is not due a millisecond early")
        let second = try store.claimImmichRows(now: queueNow + 60_000, limit: 1)
        checkEqual(second.count, 1, "a scheduled retry is due at its time")
        checkEqual(try store.scheduleImmichRetry(id: second[0].id, lastError: "again", now: queueNow),
                   queueNow + 120_000, "the next failure doubles the delay")

        // Releasing a claim charges nothing: a cancelled run never pushes a
        // photo back a whole lease.
        check(try store.releaseImmichClaim(id: second[0].id, now: queueNow + 70_000),
              "a claim can be released")
        checkEqual(try row(store, "A")?.nextRetryAt, queueNow + 70_000, "a released row is due now")
        checkEqual(try row(store, "A")?.attempts, 2, "releasing does not touch the attempt count")
        checkEqual(try store.claimImmichRows(now: queueNow + 70_000, limit: 1).count, 1,
                   "a released row is claimable at once")
        check(!(try store.releaseImmichClaim(id: 9_999)), "releasing an unknown row does nothing")

        checkEqual(try store.nextImmichRetryAt(), queueNow + 70_000 + LibraryStore.immichClaimLeaseMilliseconds,
                   "the next retry time comes from the leased row")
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
        checkEqual(try store.claimImmichRows(now: queueNow).count, 0, "nothing to claim")
        check(try store.immichQueueCounts().isIdle, "an empty queue is idle")
    }
}

/// Pending rows of the one session in a test library.
private func pendingRows(_ store: LibraryStore) throws -> Int64 {
    try store.immichQueueCounts().pending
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
        check(FileManager.default.fileExists(
            atPath: root.appendingPathComponent(".photocull/immich-tmp").path),
            "the uploader prepares its disposable spool folder")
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
        let sender = StubSender()
        let uploader = try ImmichUploader(root: root, origin: URL(string: "http://127.0.0.1:2283")!,
                                          apiKey: "secret-key", sender: sender, mode: .dev)

        let result = try awaitAsync("pass") { try await uploader.uploadDue(now: queueNow) }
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
        checkEqual(try row(store, "IMG_0001")?.attempts, 1, "each row records its attempt")
        check(try store.nextImmichRetryAt() == nil, "a drained queue has nothing pending")

        let second = try awaitAsync("pass-again") { try await uploader.uploadDue(now: queueNow) }
        check(second.nothingDue, "a done row is never claimed again")
        checkEqual(sender.uploaded().count, 2, "and never uploaded again")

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
        let sender = StubSender()
        sender.failAlways(ImmichError.http(status: 400, message: "unacceptable"), stem: "TERMINAL")
        sender.failAlways(ImmichError.http(status: 503, message: "busy"), stem: "TRANSIENT")
        let uploader = try ImmichUploader(root: root, origin: URL(string: "http://127.0.0.1:2283")!,
                                          apiKey: "", sender: sender, mode: .dev)

        let result = try awaitAsync("failures") { try await uploader.uploadDue(now: queueNow) }
        checkEqual(result.claimed, 4, "every due row was claimed")
        checkEqual(result.uploaded, 1, "the readable row still went up")
        checkEqual(result.failed, 2, "the missing file and the 400 are terminal")
        checkEqual(result.retrying, 1, "a 503 is worth retrying")

        let gone = try row(store, "GONE")
        checkEqual(gone?.status, .failed, "a missing archived file fails its row")
        check(gone?.lastError?.contains("archive/\(queueDate)/GONE.JPG") == true,
              "the failure names the missing file")
        checkEqual(try row(store, "TERMINAL")?.status, .failed, "a 400 fails the row for good")
        check(try row(store, "TERMINAL")?.lastError?.contains("400") == true,
              "the failure keeps Immich's status")

        let transient = try row(store, "TRANSIENT")
        checkEqual(transient?.status, .pending, "a 503 keeps the row pending")
        checkEqual(transient?.nextRetryAt, queueNow + 60_000, "and backs off one minute")
        checkEqual(transient?.attempts, 1, "the retry is the second attempt")
        check(try row(store, "MISSING_NEXT")?.status == .done,
              "a bad row never blocks the rows behind it")

        checkEqual(try store.immichQueueCounts(),
                   ImmichQueueCounts(pending: 1, done: 1, failed: 2), "counts reflect the pass")

        // Not due yet, then due: the backoff is enforced by the queue itself.
        let idle = try awaitAsync("not-due") { try await uploader.uploadDue(now: queueNow + 59_999) }
        check(idle.nothingDue, "a backed-off row is not retried early")
        let retried = try awaitAsync("due") { try await uploader.uploadDue(now: queueNow + 60_000) }
        checkEqual(retried.claimed, 1, "the backed-off row is claimed when due")
        checkEqual(retried.retrying, 1, "still failing, so it backs off again")
        checkEqual(try row(store, "TRANSIENT")?.nextRetryAt, queueNow + 60_000 + 120_000,
                   "the second failure waits two minutes")

        // A single 401/403/408/429 is transient: the key or the server can be fixed.
        for status in [401, 403, 408, 429] {
            let other = try tempLibrary("transient-\(status)")
            defer { try? FileManager.default.removeItem(at: other) }
            try writeArchive(other, "A.JPG", bytes: baselineJPEG)
            let otherStore = try queue(other, [entry("A", file: "A.JPG")])
            let otherSender = StubSender()
            otherSender.failAlways(ImmichError.http(status: status, message: "later"), stem: "A")
            let otherUploader = try ImmichUploader(
                root: other, origin: URL(string: "http://127.0.0.1:2283")!,
                sender: otherSender, mode: .dev)
            let outcome = try awaitAsync("transient-\(status)") {
                try await otherUploader.uploadDue(now: queueNow)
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
            root: transportRoot, origin: URL(string: "http://127.0.0.1:2283")!,
            sender: transportSender, mode: .dev)
        let transportOutcome = try awaitAsync("transport") {
            try await transportUploader.uploadDue(now: queueNow)
        }
        checkEqual(transportOutcome.retrying, 1, "a transport error is retried")
        checkEqual(try row(transportStore, "A")?.status, .pending, "the row stays pending")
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
        let uploader = try ImmichUploader(root: root, origin: URL(string: "http://127.0.0.1:2283")!,
                                          apiKey: secret, sender: sender, mode: .dev)
        _ = try awaitAsync("scrub") { try await uploader.uploadDue(now: queueNow) }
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
        let uploader = try ImmichUploader(root: root, origin: URL(string: "http://127.0.0.1:2283")!,
                                          sender: sender, mode: .dev)
        let result = try awaitAsync("render") { try await uploader.uploadDue(now: queueNow) }
        checkEqual(result.uploaded, 1, "the edited keeper uploaded")

        let call = sender.uploaded().first
        checkEqual(call?.filename, "DSCF0001.JPG",
                   "the render goes up under the archived JPG's name")
        checkEqual(call?.deviceAssetId, "DSCF0001", "and keeps the photo's id")
        let probe = call.map { try? ImageCore.probe($0.bytes) } ?? nil
        checkEqual(probe?.width, 16, "the uploaded image is the cropped width")
        checkEqual(probe?.height, 12, "the uploaded image is the cropped height")
        checkEqual(try tempRootEntries(root), [], "the render is cleaned up after uploading")
        checkEqual(try row(store, "DSCF0001")?.status, .done, "the row is done")

        // An identity edit is not a render: those bytes are the archived file.
        let plainRoot = try tempLibrary("render-identity")
        defer { try? FileManager.default.removeItem(at: plainRoot) }
        try writeArchive(plainRoot, "A.JPG", bytes: baselineJPEG)
        let identity = ImmichEdit(crop: nil, tilt: 0, quarterTurns: 0).json
        _ = try queue(plainRoot, [entry("A", file: "A.JPG", edit: identity)])
        let plainSender = StubSender()
        let plainUploader = try ImmichUploader(
            root: plainRoot, origin: URL(string: "http://127.0.0.1:2283")!,
            sender: plainSender, mode: .dev)
        _ = try awaitAsync("identity") { try await plainUploader.uploadDue(now: queueNow) }
        checkEqual(plainSender.uploaded().first?.bytes, baselineJPEG,
                   "an identity edit uploads the archived bytes unchanged")
        checkEqual(plainSender.uploaded().first?.filename, nil,
                   "and keeps the archived name")
        checkEqual(try tempRootEntries(plainRoot), [], "no render folder was left behind")
    }

    // MARK: a render that cannot succeed falls back to the archived JPG

    do {
        let root = try tempLibrary("render-fallback")
        defer { try? FileManager.default.removeItem(at: root) }
        // Readable, but not a decodable image: the render can never succeed.
        let garbage = Data(repeating: 0x37, count: 128)
        try writeArchive(root, "DSCF0002.JPG", bytes: garbage)
        let edit = ImmichEdit(crop: CropRect(x: 0, y: 0, w: 0.5, h: 0.5), tilt: 3,
                              quarterTurns: 1)
        let store = try queue(root, [entry("DSCF0002", file: "DSCF0002.JPG", edit: edit.json)])
        let sender = StubSender()
        let uploader = try ImmichUploader(root: root, origin: URL(string: "http://127.0.0.1:2283")!,
                                          sender: sender, mode: .dev)
        let result = try awaitAsync("fallback") { try await uploader.uploadDue(now: queueNow) }
        checkEqual(result.uploaded, 1, "the photo still reaches Immich")
        checkEqual(sender.uploaded().first?.bytes, garbage,
                   "the archived JPG is sent when the edit cannot be rendered")
        checkEqual(sender.uploaded().first?.filename, nil,
                   "the fallback keeps the archived name")
        checkEqual(try row(store, "DSCF0002")?.status, .done, "the row is done")
        checkEqual(try tempRootEntries(root), [], "the failed render left nothing behind")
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
        let uploader = try ImmichUploader(root: root, origin: URL(string: "http://127.0.0.1:2283")!,
                                          sender: sender, mode: .dev)
        let result = try awaitAsync("unsafe") { try await uploader.uploadDue(now: queueNow) }
        checkEqual(result.failed, 1, "a path outside the archive fails its row")
        checkEqual(sender.uploaded().count, 0, "and nothing is read or uploaded")
        check(try row(store, "ESCAPE")?.lastError?.contains("inside the archive") == true,
              "the reason names the bad path")
    }

    // MARK: a cancelled run gives its claims back

    do {
        let root = try tempLibrary("cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "A.JPG", bytes: baselineJPEG)
        try writeArchive(root, "B.JPG", bytes: baselineJPEG)
        let store = try queue(root, [entry("A", file: "A.JPG"), entry("B", file: "B.JPG")])
        let sender = StubSender()
        sender.enqueue([CancellationError()])
        let uploader = try ImmichUploader(root: root, origin: URL(string: "http://127.0.0.1:2283")!,
                                          sender: sender, mode: .dev)
        var cancelled = false
        do { _ = try awaitAsync("cancel") { try await uploader.uploadDue(now: queueNow) } }
        catch is CancellationError { cancelled = true }
        catch {}
        check(cancelled, "a cancelled upload stops the pass")
        checkEqual(try store.immichQueueCounts(), ImmichQueueCounts(pending: 2),
                   "both rows are still pending")
        let released = try store.immichQueue(sessionID: queueSession)
        check(released.allSatisfy { $0.status == .pending },
              "both rows are still pending after the cancellation")
        let nowMS = LibraryStore.nowMilliseconds() + 1
        check(released.allSatisfy { $0.nextRetryAt <= nowMS },
              "a cancelled run releases its claims immediately")
        let due = try store.claimImmichRows(now: nowMS, limit: 5)
        checkEqual(due.count, 2, "both released rows are claimable at once")
        checkEqual(due.map(\.attempts), [2, 2],
                   "the release charged no extra attempt (one claim each, plus this probe)")
        checkEqual(sender.uploaded().count, 1, "exactly one upload was attempted")
    }

    // MARK: two uploaders never upload the same row

    do {
        let root = try tempLibrary("two-uploaders")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "A.JPG", bytes: baselineJPEG)
        let store = try queue(root, [entry("A", file: "A.JPG")])

        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let slow = StubSender()
        slow.onUpload = { _ in
            started.signal()
            // Bounded: a stuck test must fail, not hang the suite.
            _ = release.wait(timeout: .now() + 20)
        }
        let fast = StubSender()
        let first = try ImmichUploader(root: root, origin: URL(string: "http://127.0.0.1:2283")!,
                                       sender: slow, mode: .dev)
        let second = try ImmichUploader(root: root, origin: URL(string: "http://127.0.0.1:2283")!,
                                        sender: fast, mode: .dev)

        let firstResult = LockedBox<ImmichUploader.PassResult?>(nil)
        let finished = DispatchSemaphore(value: 0)
        Task.detached {
            let result = try? await first.uploadDue(now: queueNow)
            firstResult.update { $0 = result }
            finished.signal()
        }
        started.wait()
        let other = try awaitAsync("second-uploader") { try await second.uploadDue(now: queueNow) }
        check(other.nothingDue, "the second uploader claims nothing while the row is leased")
        release.signal()
        finished.wait()
        checkEqual(firstResult.snapshot()?.uploaded, 1, "the first uploader finished the row")
        checkEqual(fast.uploaded().count, 0, "the second uploader never sent a byte")
        checkEqual(slow.uploaded().count, 1, "the row was uploaded exactly once")
        checkEqual(try store.immichQueueCounts(), ImmichQueueCounts(done: 1), "one done row")
    }

    // MARK: the background worker and the retry API

    do {
        let root = try tempLibrary("worker")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeArchive(root, "A.JPG", bytes: baselineJPEG)
        let store = try queue(root, [entry("A", file: "A.JPG")])
        let sender = StubSender()
        sender.enqueue([ImmichError.http(status: 500, message: "later")])
        let uploader = try ImmichUploader(root: root, origin: URL(string: "http://127.0.0.1:2283")!,
                                          sender: sender, mode: .dev)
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
        try store.markImmichFailedPermanently(id: try row(store, "A")!.id, lastError: "gave up")
        checkEqual(try awaitAsync("retry-2") { try await uploader.retryFailed() }, 1,
                   "retry requeues the failed row")
        checkEqual(try row(store, "A")?.status, .pending, "the row is pending again")
        let afterRetry = LibraryStore.nowMilliseconds() + 1
        checkEqual(try awaitAsync("pass-after-retry") {
            try await uploader.uploadDue(now: afterRetry)
        }.uploaded, 1, "the requeued row uploads")
        checkEqual(try store.immichQueueCounts(), ImmichQueueCounts(done: 1), "and is done")
    }
}
