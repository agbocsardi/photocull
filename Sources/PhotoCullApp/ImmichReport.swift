import Foundation
#if canImport(PhotoCullImmich)
import PhotoCullImmich
#endif

// ImmichReport.swift — the one place an Immich failure becomes text for the
// owner and a retry decision for the pass (docs/REMOTE-CULL.md §10).
//
// Split from ImmichUpload.swift on purpose: it needs no UI, no Keychain and no
// LibraryMode, so a headless harness can compile it beside `ImmichArchive.swift`
// and check both the shown text and the classification without the app shell.
//
// The client module is linked by the app and by that harness, but
// scripts/lib/check-build.sh compiles every app source into a module that has
// only Core, so the client's own errors are behind `canImport`. In that module
// nothing ever throws one; the app and the harness take the branch above.

enum ImmichReport {
    /// Shown text for a failed upload or probe.
    ///
    /// `ImmichError` and the gate's `Refusal` describe themselves usefully;
    /// `localizedDescription` on a bare Swift enum is only "The operation
    /// couldn't be completed. (… error 1.)". Any occurrence of the API key is
    /// scrubbed too, so no line the owner reads can carry it, whatever a server
    /// echoes back.
    static func text(for error: Error, secret: String = "") -> String {
        let text: String
        #if canImport(PhotoCullImmich)
        if let immich = error as? ImmichError {
            text = immich.description
        } else if let refusal = error as? ImmichArchive.Refusal {
            text = refusal.description
        } else {
            text = error.localizedDescription
        }
        #else
        text = (error as? ImmichArchive.Refusal)?.description ?? error.localizedDescription
        #endif
        #if canImport(PhotoCullImmich)
        return ImmichSecret.scrub(text, secret: secret)
        #else
        guard !secret.isEmpty else { return text }
        return text.replacingOccurrences(of: secret, with: "••••")
        #endif
    }

    /// What the pass needs to know about a failure. Anything the Immich client
    /// did not produce is a local folder scan or read error: the client wraps
    /// every transport, HTTP and file problem in `ImmichError`.
    static func kind(of error: Error) -> ImmichArchive.FailureKind {
        #if canImport(PhotoCullImmich)
        if let immich = error as? ImmichError {
            switch immich {
            case .file:
                return .localFile
            case .http(let status, _):
                return .http(status)
            case .transport:
                return .transport
            case .unexpectedResponse:
                return .unexpected
            }
        }
        #endif
        return .localFile
    }
}
