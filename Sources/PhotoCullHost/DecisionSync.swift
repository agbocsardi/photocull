import Foundation
import PhotoCullCore
import PhotoCullServer

// DecisionSync.swift — two-way decision and rotation sync between the Mac and a
// home-server host (docs/REMOTE-CULL.md §7).
//
// The server is a peer holding the same session sidecar, not a queue. Both
// sides already merge per (stem, field) by stamp (§2), so a pass simply
// compares the stamps each side carries and lets only the strictly-newer side
// write. An offline edit is therefore just a newer stamp: nothing is queued on
// the Mac, and the next reachable pass reconciles it. Every request is
// idempotent, so an interrupted pass costs a retry, never a lost decision.

extension SyncClient {
    /// Reconcile one date's `decision` and `rotation` fields.
    ///
    /// Runs after the manifest `PUT` — by then the server session exists — and
    /// before any RAW is sent, so a reject the phone made is already in the Mac
    /// sidecar when this same pass decides which RAWs it still has to upload,
    /// and before its safe-to-wipe claim is computed. Pulling first also means
    /// the push below only carries fields the server did not just out-stamp.
    ///
    /// Nothing is written on either side when the two agree: only strictly
    /// newer fields move, and a request is sent only when there are any. Stems
    /// this Mac does not have locally are ignored, never created, and crop/tilt
    /// stay Mac-only (§3) — not sent, not applied.
    func reconcileDecisions(date: String, photos: [SyncLocalPhoto], folder: URL) async throws {
        let route = ["api", "sessions", date]
        let known = Set(photos.map(\.stem))
        var detail: SessionDetail = try await decode(route)
        guard detail.date == date else { throw Issue("The server returned a different session.") }
        try pull(from: detail, known: known, date: date, folder: folder)

        var pushes = try pushes(to: detail, known: known, folder: folder)
        guard !pushes.isEmpty else { return }
        // At most `CullServer.maxChanges` per request (§3), so a Mac that culled
        // a whole session while offline still reconciles in a few batches.
        while !pushes.isEmpty {
            let batch = Array(pushes.prefix(CullServer.maxChanges))
            pushes.removeFirst(batch.count)
            let body = try JSONEncoder().encode(ChangesBody(changes: batch))
            detail = try await decode(route + ["changes"], body: body,
                                      type: "application/json", method: "POST")
            // The host clamps `at` to its own now + 60 s (§3), so a Mac clock
            // that runs ahead lands a *smaller* stamp than it sent. Adopting the
            // host's stamp for a value it reports as ours keeps the next pass
            // from sending the same field again.
            try adopt(from: detail, pushed: batch, folder: folder)
        }
        // A value that came back different was overruled by a newer write while
        // the push was in flight; that writer's stamp wins, so pull it.
        try pull(from: detail, known: known, date: date, folder: folder)
    }

    // MARK: - Wire

    /// Body of `POST /api/sessions/{date}/changes` (§3).
    private struct ChangesBody: Encodable {
        var changes: [Push]
    }

    /// One field the Mac stamped later than the server, in wire form.
    private struct Push: Encodable {
        var stem: String
        /// `decision` or `rotation` — the only fields API v1 accepts (§3).
        var field: String
        var value: Value
        /// Unix milliseconds of the Mac's change; the host clamps it (§3).
        var at: Int64

        /// A decision's string or a rotation's integer.
        enum Value: Encodable {
            case decision(DecisionValue)
            case rotation(Int)

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case .decision(let decision): try container.encode(decision.rawValue)
                case .rotation(let turns): try container.encode(turns)
                }
            }
        }

        /// The same field as a sidecar change, stamped with `stamp`.
        func change(at stamp: Int64) -> PhotoCullCore.SessionChange {
            switch value {
            case .decision(let decision):
                return .init(stem: stem, field: .decision,
                             value: .decision(Self.decision(decision)), at: stamp)
            case .rotation(let turns):
                return .init(stem: stem, field: .rotation, value: .rotation(turns), at: stamp)
            }
        }

        static func decision(_ value: PhotoCullServer.DecisionValue) -> PhotoCullCore.Decision {
            switch value {
            case .keep: return .keep
            case .reject: return .reject
            case .undecided: return .undecided
            }
        }
    }

    // MARK: - Pull

    /// Apply every field the server stamped later than this Mac.
    ///
    /// Goes through `SessionStore.apply`, the same locked read→merge→write path
    /// the embedded API uses, so an open session picks the change up through the
    /// app's own sidecar watcher and no writer can clobber the other.
    private func pull(from detail: SessionDetail, known: Set<String>, date: String, folder: URL) throws {
        let local = try Session.load(folder: folder, strict: true)
        var changes: [PhotoCullCore.SessionChange] = []
        for photo in detail.photos where known.contains(photo.stem) {
            if let at = photo.stamps?.decision, at > local.stamp(photo.stem, .decision) {
                changes.append(.init(stem: photo.stem, field: .decision,
                                     value: .decision(Self.decision(photo.decision)), at: at))
            }
            if let at = photo.stamps?.rotation, at > local.stamp(photo.stem, .rotation) {
                changes.append(.init(stem: photo.stem, field: .rotation,
                                     value: .rotation(photo.rotation), at: at))
            }
        }
        guard !changes.isEmpty else { return }
        do {
            try SessionStore.apply(changes, folder: folder)
        } catch is SessionLockedError {
            throw Issue("Session \(date) is locked by another writer; its decisions were not merged.")
        }
        // The same notice the embedded API posts: a sidebar row for a session the
        // app does not have open has to be re-derived from disk, while the open
        // one reloads through its ~1 s sidecar poll.
        NotificationCenter.default.post(name: RemoteSessionNotice.applied, object: nil,
                                        userInfo: [RemoteSessionNotice.dateKey: date])
    }

    // MARK: - Push

    /// Fields this Mac stamped later than the server, in the server's photo order.
    private func pushes(to detail: SessionDetail, known: Set<String>, folder: URL) throws -> [Push] {
        let local = try Session.load(folder: folder, strict: true)
        var out: [Push] = []
        for photo in detail.photos where known.contains(photo.stem) {
            let decision = local.stamp(photo.stem, .decision)
            if decision > (photo.stamps?.decision ?? 0) {
                out.append(Push(stem: photo.stem, field: "decision",
                                value: .decision(Self.wire(local.get(photo.stem))), at: decision))
            }
            let rotation = local.stamp(photo.stem, .rotation)
            if rotation > (photo.stamps?.rotation ?? 0) {
                out.append(Push(stem: photo.stem, field: "rotation",
                                value: .rotation(local.quarterTurns(for: photo.stem)), at: rotation))
            }
        }
        return out
    }

    /// Record the host's stamp for every pushed field it reports with the value
    /// that was sent. A field reported with another value lost to a newer write
    /// and is left alone — the pull after the last batch applies it.
    private func adopt(from detail: SessionDetail, pushed: [Push], folder: URL) throws {
        var changes: [PhotoCullCore.SessionChange] = []
        for push in pushed {
            guard let photo = detail.photos.first(where: { $0.stem == push.stem }),
                  Self.holds(push, photo) else { continue }
            let stamp: Int64
            switch push.value {
            case .decision: stamp = photo.stamps?.decision ?? 0
            case .rotation: stamp = photo.stamps?.rotation ?? 0
            }
            guard stamp > 0 else { continue }
            changes.append(push.change(at: stamp))
        }
        guard !changes.isEmpty else { return }
        try SessionStore.alignStamps(changes, folder: folder)
    }

    /// True when the server reports exactly the value that was pushed.
    private static func holds(_ push: Push, _ photo: SessionPhoto) -> Bool {
        switch push.value {
        case .decision(let decision): return photo.decision == decision
        case .rotation(let turns): return photo.rotation == ((turns % 4) + 4) % 4
        }
    }

    private static func wire(_ decision: PhotoCullCore.Decision) -> PhotoCullServer.DecisionValue {
        switch decision {
        case .keep: return .keep
        case .reject: return .reject
        case .undecided: return .undecided
        }
    }

    private static func decision(_ value: PhotoCullServer.DecisionValue) -> PhotoCullCore.Decision {
        switch value {
        case .keep: return .keep
        case .reject: return .reject
        case .undecided: return .undecided
        }
    }
}
