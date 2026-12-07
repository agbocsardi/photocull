import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Shared Immich origin validation and loopback safety gate, used by both the
/// Mac app and `photocull-serve` so DEV/REAL rules cannot drift.
public enum ImmichOrigin {
    /// Strict http(s) origin without credentials, query, fragment, or path
    /// (optional trailing `/api` is accepted and stripped).
    public static func parse(_ raw: String) -> URL? {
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
    }

    /// True for loopback hosts (`127.0.0.1`, `::1`, `[::1]`, `localhost`).
    public static func isLoopback(_ host: String?) -> Bool {
        guard let host else { return false }
        return ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host.lowercased())
    }
}

/// Shared HTTP failure classification for Immich uploads.
public enum ImmichFailure {
    /// True for permanent 4xx statuses (excluding 401, 403, 408, 429 which are retryable).
    public static func isTerminal(status: Int) -> Bool {
        guard (400..<500).contains(status) else { return false }
        return ![401, 403, 408, 429].contains(status)
    }
}

/// Shared `O_NOFOLLOW` source readability probe for Immich uploads.
public enum ImmichSourceProbe {
    public enum State: Equatable, Sendable {
        /// Opened as a regular non-symlink file, with its modification timestamp.
        case readable(Date)
        /// `ENOENT`, `ELOOP`, `ENOTDIR`, or not a regular file: permanently unreadable.
        case permanent
        /// `EMFILE`, `EIO`, `EACCES`, etc.: may succeed on a later pass.
        case transient
    }

    public static func inspect(_ file: URL) -> State {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            switch errno {
            case ENOENT, ELOOP, ENOTDIR: return .permanent
            default: return .transient
            }
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .transient }
        guard info.st_mode & S_IFMT == S_IFREG else { return .permanent }
        #if canImport(Darwin)
        return .readable(Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
            + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000))
        #else
        return .readable(Date(timeIntervalSince1970: TimeInterval(info.st_mtim.tv_sec)
            + TimeInterval(info.st_mtim.tv_nsec) / 1_000_000_000))
        #endif
    }
}

/// Shared API-key redaction for logs and error records.
public enum ImmichSecret {
    public static func scrub(_ text: String, secret: String) -> String {
        guard !secret.isEmpty else { return text }
        return text.replacingOccurrences(of: secret, with: "••••")
    }
}
