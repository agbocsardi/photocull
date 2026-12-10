import Foundation
import PhotoCullCore

// ImmichUpload.swift — Settings state and Keychain scoping for the Mac's Immich
// target (docs/REMOTE-CULL.md §10, docs/ARCHITECTURE.md §5).
//
// Finalize stages `immich_queue` rows and the entry point's one
// `ImmichUploader` at the library root drains them; this file only holds what
// the Settings section edits: the address, the mode-scoped Keychain key, the
// "Test connection" probe and the target the uploader runs with. The address
// and mode gate live in ImmichArchive.swift, and how a failure is worded lives
// in ImmichReport.swift.
//
// Everything is scoped by `LibraryMode`: dev runs use the dev Keychain service
// and the dev preferences suite, fixture runs persist nothing and never upload,
// and only the installed app may reach a non-loopback Immich.

/// What the app entry point supplies: the ping for one saved server, created
/// outside this file so the check builds and the app shell need not link the
/// Immich module.
struct ImmichSender: Sendable {
    let ping: @Sendable () async throws -> Bool

    typealias Factory = (URL, String) -> ImmichSender?
}

@MainActor
final class ImmichUploads: ObservableObject {
    static let shared = ImmichUploads()
    private static let urlKey = "PhotoCull.immich.serverURL"

    /// Keychain service for this library mode. Fixture runs never persist, so
    /// their service is nil and nothing can be saved or read back.
    private static var service: String? {
        switch LibraryMode.current {
        case .real: return "local.photocull.immich.real"
        case .dev: return "local.photocull.immich.dev"
        case .fixture: return nil
        }
    }

    @Published private(set) var server = ""
    @Published private(set) var configured = false
    /// The last result: "Ready", the saved state, or why a save failed.
    @Published private(set) var status = "Not configured"
    /// Result of "Test connection", kept apart from `status`.
    @Published private(set) var testNote: String?

    private var cfg: PCConfig?
    private var makeSender: ImmichSender.Factory?
    private var origin: URL?
    /// The saved key, held only to scrub it out of any text shown to the owner.
    private var secret = ""

    private init() {}

    // MARK: - Wiring

    /// The app's current config and the first read of the persisted settings.
    func install(cfg: PCConfig, makeSender: @escaping ImmichSender.Factory) {
        self.cfg = cfg
        self.makeSender = makeSender
        server = AppDefaults.store.string(forKey: Self.urlKey) ?? ""
        let key = Self.service.flatMap { RemoteTokenStore.readKeychain(service: $0) } ?? ""
        origin = nil
        secret = key
        if Self.service != nil, !key.isEmpty, let saved = ImmichArchive.origin(server),
           ImmichArchive.refusal(origin: saved, mode: mode) == nil {
            origin = saved
        }
        configured = origin != nil
        if !configured, !server.isEmpty {
            status = key.isEmpty ? "Enter the Immich API key again." : "Enter the Immich server address again."
        }
        targetDidChange?()
    }

    func updateConfig(_ cfg: PCConfig) {
        self.cfg = cfg
    }

    /// The target the store-backed uploader at this library root uses (Slice
    /// 3b): Finalize stages `immich_queue` rows and the one `ImmichUploader`
    /// drains them (docs/ARCHITECTURE.md §5). Nil while nothing is configured
    /// or in fixture mode.
    var target: (origin: URL, apiKey: String)? {
        guard mode != .fixture, configured, let origin else { return nil }
        return (origin, secret)
    }

    /// Called whenever `target` may have changed (installed, saved,
    /// disconnected, config applied), so the entry point starts or stops the
    /// one uploader for this root.
    var targetDidChange: (() -> Void)?

    private var mode: ImmichArchive.Mode {
        switch LibraryMode.current {
        case .real: return .real
        case .dev: return .dev
        case .fixture: return .fixture
        }
    }

    // MARK: - Settings

    /// Validates, gate-checks and stores the address and API key. The key goes
    /// to the mode-scoped Keychain, never to config.toml or the preferences.
    @discardableResult
    func save(server rawServer: String, apiKey rawKey: String) -> Bool {
        guard let service = Self.service else { return false }
        guard let origin = ImmichArchive.origin(rawServer) else {
            status = "Enter the Immich server address, e.g. http://127.0.0.1:2283."
            return false
        }
        if let refusal = ImmichArchive.refusal(origin: origin, mode: mode) {
            status = refusal.description
            return false
        }
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            status = "Enter an Immich API key."
            return false
        }
        guard makeSender?(origin, key) != nil else {
            status = "That Immich address cannot be used."
            return false
        }
        guard RemoteTokenStore.writeKeychain(key, service: service) else {
            status = "Could not save the Immich API key to your Keychain."
            return false
        }
        AppDefaults.store.set(origin.absoluteString, forKey: Self.urlKey)
        server = origin.absoluteString
        self.origin = origin
        secret = key
        configured = true
        testNote = nil
        status = "Ready"
        targetDidChange?()
        return true
    }

    func disconnect() {
        guard let service = Self.service else { return }
        // Renders are PhotoCull's own derived data; disconnecting drops them.
        // Archive, dump, inbox and trash are never touched.
        if let cfg { try? ImmichEdits.removeAll(cfg: cfg) }
        AppDefaults.store.removeObject(forKey: Self.urlKey)
        let removed = RemoteTokenStore.deleteKeychain(service: service)
        server = ""
        origin = nil
        secret = ""
        configured = false
        testNote = nil
        status = removed
            ? "Not configured"
            : "Disconnected; could not remove the Immich API key from your Keychain."
        targetDidChange?()
    }

    /// `GET /api/server/ping` against the address in the field (or the saved
    /// one). Ping needs no credentials in Immich, so it proves the server is
    /// reachable, not that the key is valid; a wrong key surfaces on upload.
    func testConnection(_ rawServer: String) async {
        guard Self.service != nil else {
            testNote = ImmichArchive.Refusal.fixture.description
            return
        }
        let text = rawServer.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = text.isEmpty ? server : text
        guard let origin = ImmichArchive.origin(address) else {
            testNote = "Enter the Immich server address, e.g. http://127.0.0.1:2283."
            return
        }
        if let refusal = ImmichArchive.refusal(origin: origin, mode: mode) {
            testNote = refusal.description
            return
        }
        guard let probe = makeSender?(origin, "") else {
            testNote = "That Immich address cannot be used."
            return
        }
        testNote = "Checking \(origin.absoluteString)…"
        do {
            let alive = try await probe.ping()
            testNote = alive
                ? "Immich answered at \(origin.absoluteString). Uploading still needs a valid API key."
                : "That address answered, but not like an Immich server."
        } catch {
            testNote = ImmichReport.text(for: error, secret: secret)
        }
    }
}
