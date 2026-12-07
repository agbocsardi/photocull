import Foundation
import PhotoCullCore
import PhotoCullServer

// DecisionSync.swift — two-way decision, rotation, crop and tilt sync between
// the Mac and a home-server host (docs/REMOTE-CULL.md §7).
//
// The server is a peer holding the same session sidecar, not a queue. Both
// sides already merge per (stem, field) by stamp (§2), so a pass simply
// compares the stamps each side carries and lets only the strictly-newer side
// write. An offline edit is therefore just a newer stamp: nothing is queued on
// the Mac, and the next reachable pass reconciles it. Every request is
// idempotent, so an interrupted pass costs a retry, never a lost decision.

extension SyncClient {
    /// Reconcile one date's `decision`, `rotation`, `crop` and `tilt` fields.
    ///
    /// Runs after the manifest `PUT` — by then the server session exists — and
    /// before any RAW is sent, so a reject the phone made is already in the Mac
    /// sidecar when this same pass decides which RAWs it still has to upload,
    /// and before its safe-to-wipe claim is computed. Pulling first also means
    /// the push below only carries fields the server did not just out-stamp.
    ///
    /// Nothing is written on either side when the two agree: only strictly
    /// newer fields move, and a request is sent only when there are any. Stems
    /// this Mac does not have locally are ignored, never created.
    func reconcileDecisions(date: String, photos: [SyncLocalPhoto], folder: URL) async throws {
        let route = ["api", "sessions", date]
        let known = Set(photos.map(\.stem))
        var detail: SessionDetail = try await decode(route)
        guard detail.date == date else { throw Issue("The server returned a different session.") }
        do {
            try pull(from: detail, known: known, date: date, folder: folder)

            var pushes = try pushes(to: detail, known: known, folder: folder)
            guard !pushes.isEmpty else { return }
            // At most `CullServer.maxChanges` per request (§3), so a Mac that culled
            // a whole session while offline still reconciles in a few batches.
            var hostAcceptsCropTilt = true
            while !pushes.isEmpty {
                let batch: [Push]
                if hostAcceptsCropTilt {
                    let slice = Array(pushes.prefix(CullServer.maxChanges))
                    pushes.removeFirst(slice.count)
                    batch = slice
                } else {
                    pushes.removeAll { $0.isCropOrTilt }
                    guard !pushes.isEmpty else { break }
                    let slice = Array(pushes.prefix(CullServer.maxChanges))
                    pushes.removeFirst(slice.count)
                    batch = slice
                }
                let sent: [Push]
                do {
                    let body = try JSONEncoder().encode(ChangesBody(changes: batch))
                    detail = try await decode(route + ["changes"], body: body,
                                              type: "application/json", method: "POST")
                    sent = batch
                } catch let issue as Issue where issue.statusCode == 400
                    && hostAcceptsCropTilt && batch.contains(where: \.isCropOrTilt)
                    && Self.rejectsCropTiltField(issue) {
                    // Older servers accept only `decision` and `rotation` (§7):
                    // drop `crop`/`tilt` for this pass and retry the batch with
                    // the two fields they know so the date still converges.
                    hostAcceptsCropTilt = false
                    let fallback = batch.filter { !$0.isCropOrTilt }
                    guard !fallback.isEmpty else { continue }
                    let body = try JSONEncoder().encode(ChangesBody(changes: fallback))
                    detail = try await decode(route + ["changes"], body: body,
                                              type: "application/json", method: "POST")
                    sent = fallback
                }
                // The host clamps `at` to its own now + 60 s (§3), so a Mac clock
                // that runs ahead lands a *smaller* stamp than it sent. Adopting the
                // host's stamp for a value it reports as ours keeps the next pass
                // from sending the same field again.
                try adopt(from: detail, pushed: sent, date: date, folder: folder)
            }
            // A value that came back different was overruled by a newer write while
            // the push was in flight; that writer's stamp wins, so pull it.
            try pull(from: detail, known: known, date: date, folder: folder)
        } catch is SessionLockedError {
            // A raw `SessionLockedError` carries the session folder's absolute
            // path; the owner only needs to know the date and that it is busy.
            // Nothing is lost: the next pass retries the same stamps.
            throw Issue("Session \(date) is locked by another writer; its decisions were not merged.")
        }
    }

    // MARK: - Wire

    /// Body of `POST /api/sessions/{date}/changes` (§3).
    private struct ChangesBody: Encodable {
        var changes: [Push]
    }

    /// One field the Mac stamped later than the server, in wire form.
    private struct Push: Encodable {
        var stem: String
        /// `decision`, `rotation`, `crop` or `tilt` (§3).
        var field: String
        var value: Value
        /// Unix milliseconds of the Mac's change; the host clamps it (§3).
        var at: Int64

        /// A decision's string, a rotation's integer, a tilt's number, or a crop
        /// rectangle / null.
        enum Value: Encodable {
            case decision(DecisionValue)
            case rotation(Int)
            case crop(PhotoCullServer.CropRect?)
            case tilt(Double)

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case .decision(let decision): try container.encode(decision.rawValue)
                case .rotation(let turns): try container.encode(turns)
                case .crop(let rect):
                    if let rect { try container.encode(rect) } else { try container.encodeNil() }
                case .tilt(let degrees): try container.encode(degrees)
                }
            }
        }

        /// The same field as a sidecar change, stamped with `stamp`.
        var isCropOrTilt: Bool {
            switch value {
            case .crop, .tilt: return true
            case .decision, .rotation: return false
            }
        }

        func change(at stamp: Int64) -> PhotoCullCore.SessionChange {
            switch value {
            case .decision(let decision):
                return .init(stem: stem, field: .decision,
                             value: .decision(SyncClient.decision(decision)), at: stamp)
            case .rotation(let turns):
                return .init(stem: stem, field: .rotation, value: .rotation(turns), at: stamp)
            case .crop(let rect):
                return .init(stem: stem, field: .crop,
                             value: .crop(rect.map {
                                 PhotoCullCore.CropRect(x: $0.x, y: $0.y, w: $0.w, h: $0.h)
                             }),
                             at: stamp)
            case .tilt(let degrees):
                return .init(stem: stem, field: .tilt, value: .tilt(degrees), at: stamp)
            }
        }
    }

    // MARK: - Pull

    /// Apply every field the server stamped later than this Mac.
    ///
    /// Goes through `SessionStore.applyWithBytes`, the same locked read→merge→write
    /// path the embedded API uses, so an open session picks the change up through
    /// the app's own sidecar watcher and no writer can clobber the other.
    private func pull(from detail: SessionDetail, known: Set<String>, date: String, folder: URL) throws {
        let local = try Session.load(folder: folder, strict: true)
        var changes: [PhotoCullCore.SessionChange] = []
        for photo in detail.photos where known.contains(photo.stem) {
            // Strictly newer moves; an equal non-zero stamp with a different
            // value is offered too, and `Session.apply`'s deterministic
            // tie-break decides, so both peers converge on one value.
            func newer(_ at: Int64, _ field: SessionField) -> Bool {
                let mine = local.stamp(photo.stem, field)
                return at > mine || (at == mine && at > 0 && !Self.holds(Self.push(local, photo.stem, field), photo))
            }
            if let at = photo.stamps?.decision, newer(at, .decision) {
                try checkClock(at, date: date, stem: photo.stem)
                changes.append(.init(stem: photo.stem, field: .decision,
                                     value: .decision(Self.decision(photo.decision)), at: at))
            }
            if let at = photo.stamps?.rotation, newer(at, .rotation) {
                try checkClock(at, date: date, stem: photo.stem)
                changes.append(.init(stem: photo.stem, field: .rotation,
                                     value: .rotation(photo.rotation), at: at))
            }
            if let at = photo.stamps?.crop, newer(at, .crop) {
                try checkClock(at, date: date, stem: photo.stem)
                changes.append(.init(stem: photo.stem, field: .crop,
                                     value: .crop(photo.crop.map {
                                         PhotoCullCore.CropRect(x: $0.x, y: $0.y, w: $0.w, h: $0.h)
                                     }),
                                     at: at))
            }
            if let at = photo.stamps?.tilt, newer(at, .tilt) {
                try checkClock(at, date: date, stem: photo.stem)
                changes.append(.init(stem: photo.stem, field: .tilt,
                                     value: .tilt(photo.tilt), at: at))
            }
        }
        guard !changes.isEmpty else { return }
        // A batch another writer already applied changes nothing on disk; then
        // there is no row to refresh either.
        guard try SessionStore.applyWithBytes(changes, folder: folder).changed else { return }
        // The same notice the embedded API posts: a sidebar row for a session the
        // app does not have open has to be re-derived from disk, while the open
        // one reloads through its ~1 s sidecar poll.
        NotificationCenter.default.post(name: RemoteSessionNotice.applied, object: nil,
                                        userInfo: [RemoteSessionNotice.dateKey: date])
    }

    /// How far past this Mac's clock a host stamp may sit before the 60 s clamp
    /// window (§3) is treated as broken: the host's own `now + 60 s` plus a few
    /// seconds of round-trip slack.
    private static let clockSkewLimitMs: Int64 = 65_000

    /// Refuse a host stamp this Mac's clock could never out-stamp (§7). Pulling
    /// it would put an unbeatable stamp on a field, so the owner's next decision
    /// there would lose the merge and silently revert; name the clock instead.
    private func checkClock(_ at: Int64, date: String, stem: String) throws {
        guard at > Session.nowStamp() + Self.clockSkewLimitMs else { return }
        throw Issue("Session \(date): the host stamped \(stem) more than 65 s ahead of this Mac. "
                    + "The two clocks disagree; fix this Mac's clock and sync again.")
    }

    // MARK: - Push

    /// Fields this Mac stamped later than the server, in the server's photo order.
    private func pushes(to detail: SessionDetail, known: Set<String>, folder: URL) throws -> [Push] {
        let local = try Session.load(folder: folder, strict: true)
        var out: [Push] = []
        for photo in detail.photos where known.contains(photo.stem) {
            let theirs: [SessionField: Int64] = [.decision: photo.stamps?.decision ?? 0,
                                                 .rotation: photo.stamps?.rotation ?? 0,
                                                 .crop: photo.stamps?.crop ?? 0,
                                                 .tilt: photo.stamps?.tilt ?? 0]
            for field in [SessionField.decision, .rotation, .crop, .tilt] {
                let push = Self.push(local, photo.stem, field)
                let server = theirs[field] ?? 0
                // Equal non-zero stamps with differing values go too: the
                // pull before this already adopted the server's value when it
                // wins the tie-break, so what is left here wins on the host.
                if push.at > server || (push.at == server && push.at > 0 && !Self.holds(push, photo)) {
                    out.append(push)
                }
            }
        }
        return out
    }

    /// The local value and stamp of one field, in wire form.
    private static func push(_ local: Session, _ stem: String, _ field: SessionField) -> Push {
        let at = local.stamp(stem, field)
        switch field {
        case .decision:
            return Push(stem: stem, field: "decision", value: .decision(wire(local.get(stem))), at: at)
        case .rotation:
            return Push(stem: stem, field: "rotation", value: .rotation(local.quarterTurns(for: stem)), at: at)
        case .crop:
            let normalized = Session.normalizedCrop(local.crop(for: stem))
            return Push(stem: stem, field: "crop",
                        value: .crop(normalized.map { PhotoCullServer.CropRect(x: $0.x, y: $0.y, w: $0.w, h: $0.h) }),
                        at: at)
        case .tilt:
            return Push(stem: stem, field: "tilt", value: .tilt(Session.normalizedTilt(local.tilt(for: stem))), at: at)
        }
    }

    /// An older host's decoder rejects the unknown `crop`/`tilt` field name
    /// itself ("Cannot initialize Field from invalid String value crop"). Any
    /// other 400 — a bad value, a missing key — is a real error and is thrown.
    private static func rejectsCropTiltField(_ issue: Issue) -> Bool {
        let message = issue.message
        return message.contains("Field") && (message.contains("crop") || message.contains("tilt"))
    }

    /// Record the host's stamp for every pushed field it reports with the value
    /// that was sent. A field reported with another value lost to a newer write
    /// and is left alone — the pull after the last batch applies it.
    private func adopt(from detail: SessionDetail, pushed: [Push], date: String, folder: URL) throws {
        let byStem = Dictionary(detail.photos.map { ($0.stem, $0) }, uniquingKeysWith: { first, _ in first })
        var alignments: [SessionStampAlignment] = []
        for push in pushed {
            guard let photo = byStem[push.stem], Self.holds(push, photo) else { continue }
            let stamp: Int64
            switch push.value {
            case .decision: stamp = photo.stamps?.decision ?? 0
            case .rotation: stamp = photo.stamps?.rotation ?? 0
            case .crop: stamp = photo.stamps?.crop ?? 0
            case .tilt: stamp = photo.stamps?.tilt ?? 0
            }
            guard stamp > 0 else { continue }
            alignments.append(.init(change: push.change(at: stamp), pushedAt: push.at))
        }
        guard !alignments.isEmpty else { return }
        let adopted = try SessionStore.alignStamps(alignments, folder: folder)
        // An open session keeps its own copy of the sidecar: it has to lower the
        // same stamps or its next save writes the pre-clamp stamp back and the
        // next pass pushes the field again. Values do not change, so this is a
        // stamp notice, not a change notice.
        guard !adopted.isEmpty else { return }
        NotificationCenter.default.post(name: RemoteSessionNotice.aligned, object: nil,
                                        userInfo: [RemoteSessionNotice.dateKey: date,
                                                   RemoteSessionNotice.alignedStampsKey: adopted])
    }

    /// True when the server reports exactly the value that was pushed.
    private static func holds(_ push: Push, _ photo: SessionPhoto) -> Bool {
        switch push.value {
        case .decision(let decision): return photo.decision == decision
        case .rotation(let turns): return photo.rotation == ((turns % 4) + 4) % 4
        case .crop(let rect):
            guard let rect else { return photo.crop == nil }
            guard let mine = photo.crop else { return false }
            return abs(mine.x - rect.x) < 1e-9 && abs(mine.y - rect.y) < 1e-9
                && abs(mine.w - rect.w) < 1e-9 && abs(mine.h - rect.h) < 1e-9
        case .tilt(let degrees):
            // The host stores the tilt on the Mac's 0.25° grid (§3).
            return abs(photo.tilt - Session.normalizedTilt(degrees)) < 1e-9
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
