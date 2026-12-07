import Foundation

// SessionStore.swift — the only sidecar write path outside Finalize.
// Read → merge → write under the session folder's cooperative lock, so the Mac
// app, the embedded HTTP API and (later) a server never clobber each other.
// The lock is the same `flock` Finalize holds for its whole run (see
// FinalizeSafety.swift). Writer/writer collisions last about a millisecond
// (both sides lock, merge, write), so the short retry below absorbs them;
// Finalize keeps the lock for its whole run, so contention with it still ends
// in `SessionLockedError` after the retry window.

/// The session folder lock is held elsewhere (Finalize, or another writer in
/// the middle of its own merge). The HTTP layer maps this to 409: retry later.
public struct SessionLockedError: Error, LocalizedError, Sendable {
    public let path: String
    public init(path: String) { self.path = path }
    public var errorDescription: String? {
        "Session is locked by another writer or by Finalize: \(path)"
    }
}

public enum SessionStore {
    /// How long `update` keeps retrying the session folder lock before
    /// reporting `SessionLockedError`. Long enough for the other writer's
    /// merge to finish, short enough that a running Finalize (which owns the
    /// lock for minutes) is reported promptly.
    public static let lockRetryWindow: TimeInterval = 0.25
    static let lockRetryInterval: TimeInterval = 0.005

    /// Merge `incoming` (the writer's session) into `folder`'s on-disk sidecar
    /// and return exactly what was written. Per (stem, field) the larger stamp
    /// wins and an equal stamp keeps the on-disk value; `incoming`'s
    /// `last_index` is written as the writer's own cursor.
    @discardableResult
    /// `retryFor` bounds the lock wait; main-thread callers pass a short one.
    public static func merge(_ incoming: Session, folder: URL,
                             retryFor window: TimeInterval = lockRetryWindow) throws -> Session {
        try update(folder, retryFor: window) { disk in disk.merged(with: incoming) }
    }

    /// Apply remote changes to the on-disk sidecar with the same rule and
    /// return the written session. Replaying a queue is idempotent.
    @discardableResult
    public static func apply(_ changes: [SessionChange], folder: URL) throws -> Session {
        try applyWithBytes(changes, folder: folder).session
    }

    /// Apply remote changes and return both the merged session and the exact
    /// JSON bytes written, so callers can hash the exact state they return.
    /// `changed` is false when the result equals what was already on disk (a
    /// replayed or racing batch), so a caller can skip announcing a non-change.
    public static func applyWithBytes(_ changes: [SessionChange], folder: URL) throws
        -> (session: Session, bytes: Data, changed: Bool) {
        try updateWithBytes(folder, retryFor: lockRetryWindow) { disk in
            for change in changes { disk.apply(change) }
            return disk
        }
    }

    /// Adopt a host's stamps for fields the sidecar still holds at the stamp that
    /// was pushed (see `Session.alignStamp`), returning the ones adopted. Writes
    /// only when a stamp actually moved, so a pass with nothing to adopt leaves
    /// the file — and the host's `rev`, which hashes these bytes — untouched.
    @discardableResult
    public static func alignStamps(_ alignments: [SessionStampAlignment],
                                   folder: URL) throws -> [SessionStampAlignment] {
        let directory = try lock(folder, retryFor: lockRetryWindow)
        defer { directory.releaseLock() }
        let disk = try FinalizeSidecar.capture(directory).session()
        let adopted = alignments.filter { disk.alignStamp($0) }
        guard !adopted.isEmpty else { return [] }
        // The lock pins the original inode; refuse if the path now names another folder.
        try directory.verifyVisible()
        try disk.encodedData().write(to: directory.url.appendingPathComponent(Session.fileName), options: .atomic)
        return adopted
    }

    /// Read → merge → atomic write while holding the session folder lock.
    /// The sidecar is read through the pinned directory descriptor (never a
    /// swapped symlink), and a strictly unreadable one throws instead of
    /// being replaced.
    private static func update(_ folder: URL, retryFor window: TimeInterval,
                               _ merge: (Session) throws -> Session) throws -> Session {
        try updateWithBytes(folder, retryFor: window, merge).session
    }

    private static func updateWithBytes(_ folder: URL, retryFor window: TimeInterval,
                                        _ merge: (Session) throws -> Session) throws
        -> (session: Session, bytes: Data, changed: Bool) {
        let directory = try lock(folder, retryFor: window)
        defer { directory.releaseLock() }
        let disk = try FinalizeSidecar.capture(directory).session()
        let before = disk.encodedData()
        let merged = try merge(disk)
        let bytes = merged.encodedData()
        let changed = bytes != before
        // The lock pins the original inode; refuse if the path now names another folder.
        try directory.verifyVisible()
        try bytes.write(to: directory.url.appendingPathComponent(Session.fileName), options: .atomic)
        return (merged, bytes, changed)
    }

    /// Take the session folder lock, retrying briefly while another writer
    /// holds it. Anything else (not a directory, I/O failure) is thrown as is.
    private static func lock(_ folder: URL, retryFor window: TimeInterval) throws -> FinalizeDirectory {
        let deadline = Date().addingTimeInterval(window)
        while true {
            do {
                return try FinalizeDirectory(folder, lock: true)
            } catch let error as FinalizeSafetyError where error.lockContention {
                guard Date() < deadline else { throw SessionLockedError(path: folder.path) }
                Thread.sleep(forTimeInterval: lockRetryInterval)
            }
        }
    }
}

/// Posted after the embedded HTTP API applied changes to a session, so the Mac
/// UI can refresh a sidebar row it did not itself change. Posted on the writing
/// thread; observers hop to the main actor.
public enum RemoteSessionNotice {
    public static let applied = Notification.Name("PhotoCull.remoteSessionChangesApplied")
    /// `userInfo` key carrying the session `date`.
    public static let dateKey = "date"
    /// Stamp-only notice: a pass adopted a host's stamps (§7) without changing
    /// any value. Carries `dateKey` and `alignedStampsKey`. An open session has
    /// to lower the same stamps: otherwise its next save writes the pre-clamp
    /// stamp back to disk and the next pass sends that field again.
    public static let aligned = Notification.Name("PhotoCull.remoteSessionStampsAligned")
    /// `userInfo` key carrying `[SessionStampAlignment]` on an `aligned` notice.
    public static let alignedStampsKey = "alignedStamps"
}
