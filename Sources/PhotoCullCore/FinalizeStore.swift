import Foundation

// FinalizeStore.swift — the store-authoritative half of a finalize, shared by
// both hosts (docs/ARCHITECTURE.md §2.4, §5; docs/SLICE-3-PLAN.md "Mac Finalize").
//
// The store owns the culling state, so a host hands Finalize the `Session`
// it reads from `state.db` after the session is claimed (no edit can arrive
// between the checks and the moves). Nothing is written to or merged from the
// folder's legacy `.photocull.json`: that file was imported once
// (`SidecarImport`) and is never a source again.
//
// What lives here is what both the Home Server's `CoreFinalizer` and the Mac's
// `LocalLibraryClient` must agree on:
//
//   * `stillArriving` — the declared-file check (§3.2): a declared slot
//     (`*_name` set) that is `missing` or `partial` is an upload in flight, and
//     moving the session now would strand it. A rejected photo's RAW is never
//     sent by a client (§4.2), so it is not waited for.
//   * `session` — the `Session` Finalize acts on, built from the store's
//     decision rows alone. A legacy value imported without a stamp (stamp 0)
//     is a value like any other here: the row holds it, so it is used.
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

    /// The culling state Finalize acts on, from the store's rows only. Every
    /// stored value is used whatever its stamp: an imported legacy decision
    /// carries stamp 0 and is still the photo's decision. Stamps are carried
    /// along for the fields that have one.
    public static func session(store: LibraryStore, sessionID: String) throws -> Session {
        guard let detail = try store.detail(sessionID: sessionID) else {
            throw LibraryStoreError.sessionNotFound(sessionID)
        }
        let session = Session.fresh()
        for row in detail.decisions {
            session.set(row.stem, row.decision, at: row.decisionAt)
            session.setQuarter(row.stem, row.rotation, at: row.rotationAt)
            session.setCrop(row.stem, row.crop, at: row.cropAt)
            session.setTilt(row.stem, row.tilt, at: row.tiltAt)
        }
        return session
    }

    /// What the Finalize sheet shows and consents to, from the store plus the
    /// session folder as it is now.
    public static func summary(cfg: PCConfig, date: String, store: LibraryStore,
                               sessionID: String) throws
        -> (stats: FinalizeStats, consent: FinalizeConsentSnapshot) {
        let session = try session(store: store, sessionID: sessionID)
        let (stats, snapshot) = try Finalize.summarySnapshot(cfg: cfg, date: date, session: session)
        return (stats, snapshot)
    }
}
