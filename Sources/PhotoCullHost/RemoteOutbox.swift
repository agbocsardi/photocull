#if canImport(Darwin)
import Darwin
import Foundation
import PhotoCullCore
import PhotoCullImage
import PhotoCullServer

// RemoteOutbox.swift — the Home Server client's change outbox
// (docs/ARCHITECTURE.md §4.2): durable queued edits in `client.db`, flushed via
// `POST /api/sessions/{id}/changes`, retried in the background, and laid over
// every snapshot until the host has them.
extension RemoteLibraryClient {
    // MARK: - Outbox

    enum FlushOutcome {
        /// The host accepted the batch and answered with the authoritative detail.
        case accepted(SessionDetail)
        /// The host will never accept these rows: they are gone from the outbox.
        case refused(String)
        /// The host was unreachable: the rows stay queued for the retry task.
        case transient
    }

    /// Sends one session's queued rows. The rows were read before the request,
    /// so a row written while it was in flight is not among them and stays
    /// queued — `deleteChanges` only deletes the exact stamps and values it is
    /// given.
    func flush(rows: [RemoteOutboxChange], sessionID: String) async -> FlushOutcome {
        guard !rows.isEmpty else { return .transient }
        let body: Data
        do {
            body = try Self.changesBody(rows)
        } catch {
            log("outbox: could not encode changes for \(sessionID): \(error.localizedDescription)")
            return .transient
        }
        let reply: HTTPReply
        do {
            reply = try await send("POST",
                                   path: "/api/sessions/\(try Self.component(sessionID))/changes",
                                   body: body)
        } catch is URLError {
            return .transient
        } catch {
            log("outbox: \(sessionID): \(error.localizedDescription)")
            return .transient
        }
        switch reply.status {
        case 200:
            guard commit({ () -> Void in deleteFlushed(rows) }) != nil else { return .transient }
            do {
                return .accepted(try JSONDecoder().decode(SessionDetail.self, from: reply.body))
            } catch {
                log("outbox: \(sessionID): the host's answer could not be read: "
                    + error.localizedDescription)
                return .transient
            }
        case 400, 409, 410:
            if reply.status == 410 { sessionGone(sessionID) }
            // The host will never accept these rows (the session is finalizing
            // or gone, or a change is invalid): keeping them would retry for
            // ever, so they are dropped and the caller rolls back.
            commit { deleteFlushed(rows) }
            return .refused(Self.message(reply)
                ?? "The host refused the change (HTTP \(reply.status)).")
        case 404 where isSpoolSession(sessionID):
            // The host has not registered this spool session yet: the uploader
            // declares it before it flushes, so the rows are still owed and stay
            // queued instead of being thrown away as refused.
            log("outbox: \(sessionID) is not on the host yet; kept \(rows.count) row(s) queued")
            return .transient
        default:
            // 5xx and the like: a transient host problem, not the outbox's
            // fault. Everything stays queued.
            log("outbox: \(sessionID): host answered HTTP \(reply.status); kept queued")
            return .transient
        }
    }

    func deleteFlushed(_ rows: [RemoteOutboxChange]) {
        do {
            try store.deleteChanges(rows)
        } catch {
            log("outbox: could not delete \(rows.count) flushed row(s): \(error.localizedDescription)")
        }
    }

    /// The one background task per client: flush every session with pending
    /// rows, waiting 2 s → 60 s between attempts, and stop when the outbox is
    /// empty. The rows are already durable, so the only thing a wait costs is
    /// how soon the host hears about them.
    func scheduleOutboxRetry() {
        // The task is created under the lock and does its own locking through
        // the synchronous helper: an `NSLock` taken from an async context is a
        // Swift 6 error, and none of these critical sections ever awaits.
        let alreadyRunning: Bool = withStateLock { () -> Bool in
            guard retryTask == nil, !stopped else { return true }
            // Weak between attempts: a client nobody holds any more is not
            // kept alive by its own retry loop.
            retryTask = Task { [weak self] in
                var delay = Self.initialRetryDelay
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard !Task.isCancelled, let self else { return }
                    await self.flushAllPending()
                    if self.flushableSessions().isEmpty { break }
                    delay = min(delay * 2, Self.maxRetryDelay)
                }
                guard let self else { return }
                let more: Bool = self.withStateLock { () -> Bool in
                    self.retryTask = nil
                    return !self.stopped
                }
                let pending = more && !self.flushableSessions().isEmpty
                // A row queued exactly as this task stopped still needs a drain.
                if pending, !Task.isCancelled { self.scheduleOutboxRetry() }
            }
            return false
        }
        _ = alreadyRunning
    }

    func flushAllPending() async {
        for sessionID in flushableSessions() {
            guard let rows = try? store.pendingChanges(sessionID: sessionID), !rows.isEmpty else {
                continue
            }
            if case let .accepted(detail) = await flush(rows: rows, sessionID: sessionID) {
                remember(detail)
            }
        }
    }

    /// The sessions whose queued rows may be sent now: everything except a spool
    /// session the host has not been told about, whose edits only mean something
    /// after the uploader's declaration (and which the uploader flushes itself,
    /// in that order, so an offline reject skips its RAW).
    func flushableSessions() -> [String] {
        guard let pending = try? store.pendingChanges() else { return [] }
        let unregistered = Set(((try? store.spoolSessions()) ?? [])
            .filter { !$0.registered }.map(\.id))
        var sessions: [String] = []
        for row in pending where !unregistered.contains(row.sessionID)
            && !sessions.contains(row.sessionID) {
            sessions.append(row.sessionID)
        }
        return sessions
    }

    func isSpoolSession(_ id: String) -> Bool { spoolSession(id: id) != nil }

    /// A connect (or reconnect) is the natural moment to drain the outbox: the
    /// host is obviously reachable, and the bus replays nothing.
    func kickOutboxFlush() {
        withStateLock { () -> Void in
            guard !stopped, flushTask == nil else { return }
            flushTask = Task { [weak self] in
                await self?.flushAllPending()
                self?.withStateLock { () -> Void in self?.flushTask = nil }
            }
        }
    }

    /// The `POST /api/sessions/{id}/changes` body: the same `{changes:[…]}` the
    /// PWA sends, with each queued `value_json` embedded verbatim so the server
    /// sees exactly the value the client stored.
    static func changesBody(_ rows: [RemoteOutboxChange]) throws -> Data {
        let changes: [[String: Any]] = rows.map { row in
            let value = (try? JSONSerialization.jsonObject(with: Data(row.valueJSON.utf8),
                                                          options: [.fragmentsAllowed]))
                ?? NSNull()
            return ["stem": row.stem, "field": row.field.rawValue,
                    "value": value, "at": row.at]
        }
        return try JSONSerialization.data(withJSONObject: ["changes": changes])
    }

    /// One Core change as the JSON the outbox and the host's `ChangePayload`
    /// both expect: a string for the decision, a number for the rotation and the
    /// tilt, the rectangle (or `null`) for the crop.
    static func jsonValue(for value: PhotoCullCore.SessionChange.Value) throws -> String {
        let encoder = JSONEncoder()
        let data: Data
        switch value {
        case let .decision(decision):
            data = try encoder.encode(decision)
        case let .rotation(turns):
            data = try encoder.encode(turns)
        case let .crop(rect):
            data = try encoder.encode(rect)
        case let .tilt(degrees):
            data = try encoder.encode(degrees)
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Outbox overlay

    /// The server snapshot with this session's queued rows laid over it, field
    /// by field: a row wins when its stamp is at least the snapshot's for that
    /// field. The counts are then recomputed from the overlaid decisions, so an
    /// edit made offline still shows after a refetch of the host's older state.
    func overlay(_ snapshot: LibrarySessionSnapshot) -> LibrarySessionSnapshot {
        let rows = (try? store.pendingChanges(sessionID: snapshot.session.id)) ?? []
        guard !rows.isEmpty else { return snapshot }
        let known = Set(snapshot.photos.map(\.stem))
        var byStem: [String: DecisionRecord] = [:]
        for row in snapshot.decisions { byStem[row.stem] = row }
        for row in rows where known.contains(row.stem) {
            var record = byStem[row.stem] ?? DecisionRecord(stem: row.stem)
            switch row.field {
            case .decision:
                guard let decision = Self.decode(String.self, row.valueJSON),
                      let value = Decision(rawValue: decision),
                      row.at >= record.decisionAt else { continue }
                record.decision = value
                record.decisionAt = row.at
            case .rotation:
                guard let turns = Self.decode(Double.self, row.valueJSON),
                      row.at >= record.rotationAt else { continue }
                record.rotation = Int(turns)
                record.rotationAt = row.at
            case .crop:
                guard row.at >= record.cropAt else { continue }
                if let rect = Self.decode(PhotoCullCore.CropRect.self, row.valueJSON) {
                    record.crop = rect
                } else {
                    record.crop = nil
                }
                record.cropAt = row.at
            case .tilt:
                guard let tilt = Self.decode(Double.self, row.valueJSON),
                      row.at >= record.tiltAt else { continue }
                record.tilt = tilt
                record.tiltAt = row.at
            }
            byStem[row.stem] = record
        }
        let decisions = snapshot.photos.map { byStem[$0.stem] ?? DecisionRecord(stem: $0.stem) }
        var overlaid = snapshot
        overlaid.decisions = decisions
        overlaid.counts = Self.counts(photos: snapshot.photos, decisions: decisions)
        return overlaid
    }

    /// A row exists only while the session is open. Rows for a stem the snapshot
    /// no longer has are left alone (the host decides) and simply not shown.
    static func decode<T: Decodable>(_ type: T.Type, _ text: String) -> T? {
        try? JSONDecoder().decode(type, from: Data(text.utf8))
    }
}
#endif
