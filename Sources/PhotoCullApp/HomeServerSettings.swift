import Foundation
import PhotoCullCore

// HomeServerSettings.swift — Settings ▸ Home Server: where the server is, its
// bearer token, the full-res JPG cache cap, and whether this Mac culls that
// server's library instead of its own (docs/ARCHITECTURE.md §4.2, §4.3).
//
// Everything is scoped by `LibraryMode`, exactly like the Immich and "Cull from
// phone" settings: the address and flags go to the mode's preferences suite and
// the token to the mode-scoped Keychain service, while a fixture run stores
// nothing and never offers the mode at all.
//
// This file compiles against `PhotoCullCore` only: the headless app checks
// compile every app source without `PhotoCullHost`, so the server itself (the
// health probe, the spool list, a resume) reaches this model through closures
// the app entry point installs. The plain values below are what crosses that
// seam, so the panel never names a Host type.

/// What the entry point's `GET /api/health` check answered. The panel shows the
/// message and offers the mode switch only once a saved target exists.
struct HomeServerProbe: Equatable {
    var ok: Bool
    var message: String
}

/// One spool session as Settings ▸ Home Server lists it (docs/ARCHITECTURE.md
/// §4.2, "Spool status"): what was copied off a card and how far it got.
struct HomeServerSpoolRow: Identifiable, Equatable {
    var id: String
    /// `YYYY-MM-DD` or `undated`, as the server will store it.
    var date: String
    /// Files the server verified.
    var uploaded: Int
    /// Files copied off the card.
    var files: Int
    /// Why uploads are paused (a missing or tampered spool file), else nil.
    var pausedReason: String?
}

@MainActor
final class HomeServerSettings: ObservableObject {
    static let shared = HomeServerSettings()

    private static let urlKey = "PhotoCull.homeServer.url"
    private static let enabledKey = "PhotoCull.homeServer.enabled"
    private static let cacheKey = "PhotoCull.homeServer.cacheGB"
    /// The bounded full-res JPG cache §4.2 specifies: 1–8 GB, 2 GB by default.
    static let cacheRange = 1...8
    static let defaultCacheGB = 2
    /// What Settings says in a fixture run, where nothing persists at all.
    static let fixtureNote = "Home Server mode is not available in a disposable fixture run: "
        + "this run stores no address, no token and no cache, and it never opens one."

    /// Keychain service for this library mode. Fixture runs never persist, so
    /// their service is nil and no token can be saved or read back.
    private static var service: String? {
        switch LibraryMode.current {
        case .real: return "local.photocull.homeserver.real"
        case .dev: return "local.photocull.homeserver.dev"
        case .fixture: return nil
        }
    }

    @Published private(set) var server = ""
    @Published private(set) var enabled = false
    @Published private(set) var cacheGB = HomeServerSettings.defaultCacheGB
    /// An address and a token are saved (this run or an earlier one), so the
    /// mode switch can be offered at all.
    @Published private(set) var configured = false
    /// The saved target answered "Save & Test" in this session.
    @Published private(set) var verified = false
    /// What the panel says under the buttons.
    @Published private(set) var status = "Not configured"
    /// The last "Save & Test" answer, kept apart from `status`.
    @Published private(set) var note: String?
    /// The spool as the last refresh saw it.
    @Published private(set) var spool: [HomeServerSpoolRow] = []

    /// Called after every change that may repoint the library (the mode switch,
    /// a new address or cache cap while enabled, a disconnect).
    var onChange: (() -> Void)?

    // MARK: - Installed by the entry point

    /// Checks one saved server and token, answering a message for the panel.
    var probe: ((_ server: String, _ token: String) async -> HomeServerProbe)?
    /// The spool sessions of the client this window culls through.
    var loadSpool: (() async -> [HomeServerSpoolRow])?
    /// Clears a paused spool session's tamper pause; answers an error to show.
    var resumeSpool: ((_ id: String) async -> String?)?

    private var token = ""

    private init() {
        guard LibraryMode.current != .fixture else { return }
        let defaults = AppDefaults.store
        server = defaults.string(forKey: Self.urlKey) ?? ""
        token = Self.service.flatMap { RemoteTokenStore.readKeychain(service: $0) } ?? ""
        // Strings only: the fixture startup checks compile this file against a
        // UserDefaults shadow without `bool(forKey:)`/`integer(forKey:)`.
        if let saved = defaults.string(forKey: Self.cacheKey), let gb = Int(saved) {
            cacheGB = min(Self.cacheRange.upperBound, max(Self.cacheRange.lowerBound, gb))
        }
        configured = !server.isEmpty && !token.isEmpty
        enabled = configured && defaults.string(forKey: Self.enabledKey) == "1"
        if configured {
            status = enabled ? "Enabled" : "Saved"
        } else if !server.isEmpty || !token.isEmpty {
            status = token.isEmpty ? "Enter the Home Server token again."
                : "Enter the Home Server address again."
        }
    }

    // MARK: - Derived

    /// What the entry point builds the library client from: non-nil only when
    /// the mode is on, an address and a token are saved, and this is not a
    /// fixture run.
    /// The server's short host name for labels: `udvarhomelab` for
    /// `https://udvarhomelab.example.ts.net:8446`.
    var hostName: String {
        let host = URL(string: server)?.host ?? "Home Server"
        return host.split(separator: ".").first.map(String.init) ?? host
    }

    var target: (server: String, token: String, cacheBytes: Int64)? {
        guard enabled, configured, LibraryMode.current != .fixture,
              !server.isEmpty, !token.isEmpty else { return nil }
        return (server, token, cacheBytes)
    }

    /// The `cache/originals/` LRU budget §4.2 documents.
    var cacheBytes: Int64 { Int64(cacheGB) * (1 << 30) }

    /// Whether the "Use the Home Server" switch may be offered: the target is
    /// saved ("Save & Test" is what saves it), and turning it off must always
    /// work. Typing into the fields is not enough — nothing is stored until
    /// Save, so the switch would have no server to point at.
    var canSwitch: Bool { configured }

    // MARK: - Settings

    /// Validates, gate-checks and stores the address and token. The token goes
    /// to the mode-scoped Keychain, never to the preferences or config.toml.
    @discardableResult
    func save(server rawServer: String, token rawToken: String) -> Bool {
        guard LibraryMode.current != .fixture, let service = Self.service else {
            status = "Unavailable in a disposable fixture run."
            return false
        }
        let text = rawServer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let origin = WireValidation.serverOrigin(text, mode: LibraryMode.current) else {
            status = LibraryMode.current == .real
                ? "Enter the server’s HTTPS address, without a path."
                : "Enter the server’s HTTPS address, or http://127.0.0.1:<port> for a DEV "
                    + "server on this Mac."
            return false
        }
        let key = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            status = "Enter the Home Server token."
            return false
        }
        guard RemoteTokenStore.writeKeychain(key, service: service) else {
            status = "Could not save the Home Server token to your Keychain."
            return false
        }
        AppDefaults.store.set(origin.absoluteString, forKey: Self.urlKey)
        server = origin.absoluteString
        token = key
        configured = true
        verified = false
        note = nil
        status = enabled ? "Enabled" : "Saved"
        // A running client has to pick up the new address or token.
        if enabled { onChange?() }
        return true
    }

    /// The mode switch. Off returns this Mac to its own library.
    func setEnabled(_ on: Bool) {
        guard LibraryMode.current != .fixture, on != enabled else { return }
        if on, !configured {
            status = "Save the Home Server address and token first."
            return
        }
        enabled = on
        AppDefaults.store.set(on ? "1" : "0", forKey: Self.enabledKey)
        status = on ? "Enabled" : "Use this Mac’s library"
        onChange?()
    }

    /// Puts the switch back after the app refused or failed to change library,
    /// without asking for another change.
    func restoreEnabled(_ on: Bool) {
        guard LibraryMode.current != .fixture, on != enabled else { return }
        enabled = on
        AppDefaults.store.set(on ? "1" : "0", forKey: Self.enabledKey)
        status = "The library did not change; finish the current operation and try again."
    }

    func setCacheGB(_ gb: Int) {
        let clamped = min(Self.cacheRange.upperBound, max(Self.cacheRange.lowerBound, gb))
        guard clamped != cacheGB else { return }
        cacheGB = clamped
        guard LibraryMode.current != .fixture else { return }
        AppDefaults.store.set(String(clamped), forKey: Self.cacheKey)
        // The running client's LRU budget is this number.
        if enabled { onChange?() }
    }

    /// "Save & Test": the entry point's health probe against the saved target.
    func test() async {
        guard LibraryMode.current != .fixture else {
            note = "Unavailable in a disposable fixture run."
            return
        }
        guard configured else {
            note = "Save the Home Server address and token first."
            return
        }
        guard let probe else {
            note = "Connection testing is unavailable in this build."
            return
        }
        note = "Checking \(server)…"
        let result = await probe(server, token)
        note = result.message
        verified = result.ok
        if result.ok { status = enabled ? "Enabled" : "Ready" }
    }

    func disconnect() {
        guard let service = Self.service else { return }
        let wasEnabled = enabled
        AppDefaults.store.removeObject(forKey: Self.urlKey)
        AppDefaults.store.removeObject(forKey: Self.enabledKey)
        let removed = RemoteTokenStore.deleteKeychain(service: service)
        server = ""
        token = ""
        enabled = false
        configured = false
        verified = false
        note = nil
        spool = []
        status = removed
            ? "Not configured"
            : "Disconnected; could not remove the Home Server token from your Keychain."
        // The window was culling a library it can no longer name: back to this Mac.
        if wasEnabled { onChange?() }
    }

    // MARK: - Spool

    /// Refetch the spool list for the panel.
    func refreshSpool() async {
        guard enabled, let loadSpool else { spool = []; return }
        spool = await loadSpool()
    }

    /// Clear a paused session's tamper pause; answers an error to show, if any.
    func resumeSpoolSession(id: String) async -> String? {
        guard let resumeSpool else { return "The Home Server client is not open." }
        let failure = await resumeSpool(id)
        await refreshSpool()
        return failure
    }
}
