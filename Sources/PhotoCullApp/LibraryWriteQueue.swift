import Foundation
import PhotoCullCore

// LibraryWriteQueue.swift — the window's writes, in order, merged field by field.
//
// AppState writes the library one stamped batch per action (`LibraryClient.apply`).
// Three things go wrong when that is just a chained `Task`:
//
//   * a batch queued behind another reaches whatever client is configured when
//     it finally runs, so a Settings change mid-queue sends it to the wrong
//     library;
//   * its answer is folded into whatever session the window shows by then, so a
//     write to session A lands in the view of session B;
//   * a refetch that was already on its way overwrites an edit the owner has
//     made since (and the "did I already have this rev?" echo test is the only
//     thing standing between the two).
//
// This object keeps the queue and the record of what is still unacknowledged in
// one place, which makes all three a single rule each:
//
//   * a batch captures its `client` and `sessionID` when it is enqueued, so it
//     lands in the library it was written against;
//   * batches are applied strictly in order (one drain, first in first out);
//   * for every (stem, field) a pending batch set, the queue holds the local
//     value, and `merge(_:sessionID:)` lays those back over any snapshot — a
//     pending local value always wins, every other field takes the snapshot. No
//     echo detection is needed for that to be correct;
//   * per (session, stem, field) the queue also keeps the last value and stamp
//     the store confirmed (every successful write's snapshot, and every
//     snapshot the owner reads, via `confirm(_:)`);
//   * a refused batch reports exactly its own fields that no later batch owns,
//     each with that last *confirmed* value (`Outcome.released`): the only
//     thing that goes back. Not the value the view held when the batch was
//     enqueued — that may itself have been a write the store later refused.
//
// There is no UI in it: the headless checks drive it with the store-backed
// `TestLibraryClient` and read its outcomes, so the races are deterministic.

@MainActor
final class LibraryWriteQueue {

    /// One (stem, field) of one session: the unit a local write owns until the
    /// store answers for it.
    struct Field: Hashable {
        let stem: String
        let field: SessionField

        init(stem: String, field: SessionField) {
            self.stem = stem.uppercased()
            self.field = field
        }

        init(_ change: SessionChange) {
            self.init(stem: change.stem, field: change.field)
        }
    }

    /// What one finished batch tells its owner.
    struct Outcome {
        /// The session the batch was written for, as captured at enqueue time.
        let sessionID: String
        /// The owner's token for the batch (an edit's undo entry, or a replay's).
        let token: Int
        let result: Result<LibrarySessionSnapshot, Error>
        /// The batch's own fields that no later batch owns, each carrying the
        /// last value and stamp the store confirmed for it: what a refusal puts
        /// back, and nothing else.
        let released: [SessionChange]
    }

    /// Called on the main actor after every batch, in enqueue order.
    var onOutcome: ((Outcome) -> Void)?

    private struct Entry {
        let client: LibraryClient
        let sessionID: String
        let changes: [SessionChange]
        let token: Int
    }

    /// A field some enqueued batch has set and the store has not answered for.
    private struct Held {
        /// How many enqueued or in-flight batches own this field.
        var batches: Int
        /// The newest local value, which a snapshot must not undo.
        var change: SessionChange
    }

    /// Batches waiting for their turn, in the order the owner made them.
    private var entries: [Entry] = []
    private var held: [String: [Field: Held]] = [:]
    /// Per session, the last value and stamp the store confirmed for each field.
    private var confirmed: [String: [Field: SessionChange]] = [:]
    /// The drain, kept strongly until it ends: `deinit` of the owner must not
    /// cancel a write that is already on its way.
    private var drain: Task<Void, Never>?

    // MARK: - Enqueue

    /// Put one batch on the queue. `client` is captured here on purpose: the
    /// batch must land in the library it was written against even if the window
    /// is repointed while it waits.
    func enqueue(client: LibraryClient, sessionID: String, changes: [SessionChange],
                 token: Int) {
        guard !changes.isEmpty else { return }
        entries.append(Entry(client: client, sessionID: sessionID, changes: changes,
                             token: token))
        for change in changes {
            let field = Field(change)
            var fields = held[sessionID] ?? [:]
            if var local = fields[field] {
                local.batches += 1
                local.change = change
                fields[field] = local
            } else {
                fields[field] = Held(batches: 1, change: change)
            }
            held[sessionID] = fields
        }
        guard drain == nil else { return }
        drain = Task { await self.run() }
    }

    private func run() async {
        while !entries.isEmpty {
            let entry = entries.removeFirst()
            let result: Result<LibrarySessionSnapshot, Error>
            do {
                result = .success(try await entry.client.apply(changes: entry.changes,
                                                              sessionID: entry.sessionID))
            } catch {
                result = .failure(error)
            }
            if case .success(let snapshot) = result { confirm(snapshot) }
            let released = release(entry)
            onOutcome?(Outcome(sessionID: entry.sessionID, token: entry.token,
                              result: result, released: released))
        }
        drain = nil
    }

    /// Drop this batch's claim on its fields. The fields no later batch owns any
    /// more come back with their last confirmed values: what a refusal restores.
    private func release(_ entry: Entry) -> [SessionChange] {
        var released: [SessionChange] = []
        for change in entry.changes {
            let field = Field(change)
            guard var fields = held[entry.sessionID], var local = fields[field] else { continue }
            local.batches -= 1
            if local.batches > 0 {
                fields[field] = local
            } else {
                fields.removeValue(forKey: field)
                released.append(confirmed[entry.sessionID]?[field]
                                ?? Self.unset(change.stem, change.field))
            }
            held[entry.sessionID] = fields
        }
        return released
    }

    // MARK: - What the store confirmed

    /// Record a snapshot's values and stamps as confirmed. A field keeps the
    /// newer of what it had and what the snapshot says, so a stale read cannot
    /// regress it.
    func confirm(_ snapshot: LibrarySessionSnapshot) {
        let id = snapshot.session.id
        var fields = confirmed[id] ?? [:]
        for row in snapshot.decisions {
            let stem = row.stem
            for change in [
                SessionChange(stem: stem, field: .decision, value: .decision(row.decision),
                              at: row.decisionAt),
                SessionChange(stem: stem, field: .crop, value: .crop(row.crop), at: row.cropAt),
                SessionChange(stem: stem, field: .tilt, value: .tilt(row.tilt), at: row.tiltAt),
                SessionChange(stem: stem, field: .rotation, value: .rotation(row.rotation),
                              at: row.rotationAt),
            ] {
                let key = Field(change)
                if let known = fields[key], known.at > change.at { continue }
                fields[key] = change
            }
        }
        confirmed[id] = fields
    }

    /// A field the store holds no row for: its default value, never stamped.
    private static func unset(_ stem: String, _ field: SessionField) -> SessionChange {
        let value: SessionChange.Value
        switch field {
        case .decision: value = .decision(.undecided)
        case .crop: value = .crop(nil)
        case .tilt: value = .tilt(0)
        case .rotation: value = .rotation(0)
        }
        return SessionChange(stem: stem, field: field, value: value, at: 0)
    }

    // MARK: - What the view must keep

    /// The local values the store has not acknowledged for one session, newest
    /// per field.
    func pending(sessionID: String) -> [Field: SessionChange] {
        (held[sessionID] ?? [:]).mapValues(\.change)
    }

    /// Fold this window's unacknowledged local values back over a view built
    /// from a snapshot: a field with a pending write keeps its optimistic value,
    /// every other field takes the snapshot's. This is the whole merge rule —
    /// there is no echo detection in it, so a refetch cannot drop a newer local
    /// edit and a write's own echo costs nothing.
    func merge(_ view: Session, sessionID: String) -> Session {
        for (_, local) in held[sessionID] ?? [:] {
            Self.apply(local.change, to: view)
        }
        return view
    }

    /// Put one change's value and stamp on a view. Also how a refusal restores a
    /// field: the change carries its last confirmed value and stamp.
    static func apply(_ change: SessionChange, to session: Session) {
        switch change.value {
        case .decision(let value): session.set(change.stem, value, at: change.at)
        case .crop(let value): session.setCrop(change.stem, value, at: change.at)
        case .tilt(let value): session.setTilt(change.stem, value, at: change.at)
        case .rotation(let value): session.setQuarter(change.stem, value, at: change.at)
        }
    }

    // MARK: - Flush

    /// Await every batch enqueued so far, including the ones that arrive while
    /// waiting. Returns false when `timeout` seconds pass first: quitting must
    /// never hang on a store that stopped answering.
    @discardableResult
    func flush(timeout: Double? = nil) async -> Bool {
        guard let timeout else {
            await settle()
            return true
        }
        return await withCheckedContinuation { continuation in
            let done = Finish(continuation)
            let timer = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                _ = done.finish(false)
            }
            // Not a task-group child: the group would wait for the drain anyway,
            // and a bounded quit is the whole point of the timer.
            Task { [weak self] in
                await self?.settle()
                if done.finish(true) { timer.cancel() }
            }
        }
    }

    private func settle() async {
        while let drain { await drain.value }
    }

    /// Answers one `flush` exactly once: whichever of "the queue emptied" and
    /// "the timeout passed" got there first.
    private final class Finish: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?

        init(_ continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = continuation
        }

        func finish(_ value: Bool) -> Bool {
            lock.lock()
            guard let continuation else { lock.unlock(); return false }
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: value)
            return true
        }
    }
}
