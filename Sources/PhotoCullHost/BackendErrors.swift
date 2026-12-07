import Foundation
import PhotoCullCore
import PhotoCullServer

// BackendErrors.swift — a 500's message goes to the phone over HTTP, so it never
// carries the host's absolute folder layout.

extension CullBackendError {
    /// `.failure` with every configured library root (and the home folder)
    /// replaced by a placeholder, so a POSIX or Foundation error that embeds a
    /// full path tells the client what failed without mapping the host's disk.
    static func scrubbedFailure(_ message: String, cfg: PCConfig) -> CullBackendError {
        .failure(scrub(message, cfg: cfg))
    }

    static func scrub(_ message: String, cfg: PCConfig) -> String {
        let inbox = PCConfig.expandHome(cfg.paths.inbox)
        let roots: [(String, String)] = [
            (inbox, "<inbox>"),
            (PCConfig.expandHome(cfg.paths.archive), "<archive>"),
            (PCConfig.expandHome(cfg.paths.dump), "<dump>"),
            ((inbox as NSString).deletingLastPathComponent, "<library>"),
            (NSHomeDirectory(), "~"),
        ]
        var out = message
        // Longest first, so a root never half-replaces one nested inside it;
        // also the canonical spelling macOS reports for /tmp and /var.
        let spelled = roots.flatMap { root, label in
            [(root, label), ("/private" + root, label)]
        }.filter { $0.0.count > 1 }
        for (root, label) in spelled.sorted(by: { $0.0.count > $1.0.count }) {
            out = out.replacingOccurrences(of: root, with: label)
        }
        return out
    }
}
