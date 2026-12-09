import Foundation
#if canImport(PhotoCullImmich)
import PhotoCullImmich
#endif

// ImmichArchive.swift — the address and mode gate for the Mac's Immich target
// (docs/REMOTE-CULL.md §10).
//
// Foundation only on purpose: no UI, no Keychain, no LibraryMode global and no
// reference to ImmichClient. `ImmichUploads` supplies the mode and keeps the
// settings; `ImmichReport` words the refusals. Slice 5 folds this gate into the
// unified Local vs. Home Server settings.
//
// The post-Finalize upload pass that used to live here is gone: Finalize stages
// `immich_queue` rows and the one `ImmichUploader` at the library root drains
// them (docs/ARCHITECTURE.md §5).

/// The parts of the Mac's Immich hand-off that decide whether an address may be
/// used at all, independent of the app shell.
enum ImmichArchive {
    /// Mirrors `LibraryMode.current`, kept separate so this file needs no Core
    /// import. `real` is the installed app; `dev` and `fixture` are throwaway.
    enum Mode: Sendable, Equatable {
        case real, dev, fixture
    }

    /// Why a mode may not upload to an origin. Fixture never uploads; any other
    /// non-REAL build may only reach a loopback server, so development runs
    /// cannot push the owner's test photos into a real Immich.
    enum Refusal: Error, Equatable, CustomStringConvertible, Sendable {
        case fixture
        case notLoopback(host: String)

        var description: String {
            switch self {
            case .fixture:
                return "Immich uploads are unavailable in disposable fixture mode."
            case .notLoopback(let host):
                return "In a development build, Immich must run on this Mac: "
                    + "\(host) is not a loopback address. Use 127.0.0.1, ::1 or localhost."
            }
        }
    }

    // MARK: - Addressing

    /// The server address typed in Settings: an http(s) origin without
    /// credentials, query, fragment or path. A trailing `/api` is accepted and
    /// dropped, the same normalization `ImmichClient` applies.
    static func origin(_ raw: String) -> URL? {
        #if canImport(PhotoCullImmich)
        return ImmichOrigin.parse(raw)
        #else
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, var components = URLComponents(string: text),
              let host = components.host, !host.isEmpty,
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true,
              ["", "/", "/api", "/api/"].contains(components.path) else { return nil }
        components.scheme = scheme
        components.path = ""
        return components.url
        #endif
    }

    static func isLoopback(_ host: String?) -> Bool {
        #if canImport(PhotoCullImmich)
        return ImmichOrigin.isLoopback(host)
        #else
        guard let host else { return false }
        return ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host.lowercased())
        #endif
    }

    /// The upload gate for one mode. REAL has no host restriction (the owner's
    /// server may be anywhere); DEV allows loopback only; fixture never uploads.
    static func refusal(origin: URL, mode: Mode) -> Refusal? {
        switch mode {
        case .fixture: return .fixture
        case .real: return nil
        case .dev:
            return isLoopback(origin.host)
                ? nil
                : .notLoopback(host: origin.host ?? "that address")
        }
    }
}
