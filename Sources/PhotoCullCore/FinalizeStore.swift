import Foundation

// FinalizeStore.swift — the store-authoritative half of a finalize, shared by
// both hosts (docs/ARCHITECTURE.md §2.4, §5; docs/SLICE-3-PLAN.md "Mac Finalize").
//
// Finalize's own machinery still moves files from a `.photocull.json` sidecar,
// while the store owns the culling state. A host therefore derives the state
// Finalize acts on **from the store** and writes it through as a sidecar of that
// state — never the other way round — after the session is claimed, so no edit
// can arrive between the checks and the moves.
//
// What lives here is what both the Home Server's `CoreFinalizer` and the Mac's
// `LocalLibraryClient` must agree on:
//
//   * `stillArriving` — the declared-file check (§3.2): a declared slot
//     (`*_name` set) that is `missing` or `partial` is an upload in flight, and
//     moving the session now would strand it. A rejected photo's RAW is never
//     sent by a client (§4.2), so it is not waited for.
//   * `sidecar` — the `Session` built from the store's decisions and edit
//     stamps, leaving every field the store never stamped exactly as the file on
//     disk has it (a legacy, unstamped value it never saw must stand — including
//     `last_index`).
//   * `summary` — the Finalize sheet's stats and consent baseline from the
//     store, so opening the sheet never reads a stale sidecar.

public enum FinalizeStorePolicy {
    /// How many declared files of `sessionID` have not landed yet. Zero means
    /// every file that must arrive is `complete`.
    public static func stillArriving(store: LibraryStore, sessionID: String) throws -> Int {
        let rows = try store.photos(sessionID: sessionID)
        let rejected = Set(try store.decisions(sessionID: sessionID)
            .filter { $0.decision == .reject }.map(\.stem))
        // A rejected photo's RAW is never sent (the client skips it, §4.2), so
        // it is not waited for; the legacy readiness check excuses it the same way.
        return rows.reduce(0) { count, row in
            count + (row.jpgName != nil && row.jpgState != .complete ? 1 : 0)
                + (row.rawName != nil && row.rawState != .complete
                   && !rejected.contains(row.stem) ? 1 : 0)
        }
    }

    /// The refusal every host reports for a session that is still arriving.
    public static func stillArrivingMessage(sessionID: String, count: Int) -> String {
        "session \(sessionID) has \(count) file(s) still arriving; "
            + "finish the upload before finalizing"
    }

    /// The sidecar Finalize reads: the file on disk with every field the store
    /// stamps at least as recently as the sidecar replaced by the store's value.
    /// Fields the store has no stamp for stay exactly as the file has them, and
    /// every write carries the winning stamp, so a stamp is never lowered.
    public static func sidecar(store: LibraryStore, sessionID: String, folder: URL) throws -> Session {
        guard let detail = try store.detail(sessionID: sessionID) else {
            throw LibraryStoreError.sessionNotFound(sessionID)
        }
        // Read-only, and a corrupt or absent sidecar is simply no cursor and no
        // fields to keep: only a real I/O error should refuse the finalize.
        let session = (try? Session.load(folder: folder)) ?? Session(version: 1, decisions: [:],
                                                                     lastIndex: 0, crops: [:])
        // Every stem the store knows, field by field. Only fields the store has
        // stamped are written; an unstamped sidecar value is left as it is.
        var rows: [String: DecisionRecord] = [:]
        for row in detail.decisions { rows[row.stem] = row }
        for photo in detail.photos {
            let row = rows[photo.stem]
            for field in SessionField.allCases {
                let storeAt = storeStamp(row, field)
                // The store never stamped this field: it has no value to assert,
                // and an unstamped (legacy) sidecar value it never saw must stand.
                guard storeAt > 0 else { continue }
                // A field the sidecar stamped later is not ours to write: the
                // host pushed it into the store before this call.
                guard storeAt >= session.stamp(photo.stem, field) else { continue }
                switch field {
                case .decision:
                    session.set(photo.stem, row?.decision ?? .undecided, at: storeAt)
                case .rotation:
                    session.setQuarter(photo.stem, row?.rotation ?? 0, at: storeAt)
                case .crop:
                    session.setCrop(photo.stem, row?.crop, at: storeAt)
                case .tilt:
                    let tilt = row?.tilt ?? 0
                    session.setTilt(photo.stem, abs(tilt) < 0.05 ? nil : tilt, at: storeAt)
                }
            }
        }
        return session
    }

    /// What the Finalize sheet shows and consents to, from the store plus the
    /// session folder as it is now.
    public static func summary(cfg: PCConfig, date: String, store: LibraryStore,
                               sessionID: String, folder: URL) throws
        -> (stats: FinalizeStats, consent: FinalizeConsentSnapshot) {
        let session = try sidecar(store: store, sessionID: sessionID, folder: folder)
        let (stats, snapshot) = try Finalize.summarySnapshot(cfg: cfg, date: date, session: session)
        return (stats, snapshot)
    }

    /// One store stamp per field, 0 when the store never stamped it.
    package static func storeStamp(_ row: DecisionRecord?, _ field: SessionField) -> Int64 {
        guard let row else { return 0 }
        switch field {
        case .decision: return row.decisionAt
        case .rotation: return row.rotationAt
        case .crop: return row.cropAt
        case .tilt: return row.tiltAt
        }
    }
}
