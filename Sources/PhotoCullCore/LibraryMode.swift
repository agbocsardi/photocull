import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// LibraryMode.swift — the data-safety gate, decided once at process start,
// before any config is read or AppState exists.
//
// REAL is reachable only from the installed app bundle: the executable must
// live inside an app bundle whose *canonical* (symlink-resolved) bundle path is
// /Applications/PhotoCull.app or ~/Applications/PhotoCull.app, and the bundle
// identifier must be local.photocull.swift. Everything else — `swift run`,
// .build/debug/PhotoCull, .build/release/PhotoCull, dist/PhotoCull.app, an
// app running from a mounted DMG, any other location — is DEV and uses the
// throwaway library under ~/Library/Caches/PhotoCull-Dev, never the real
// ~/Pictures/PhotoCull library or ~/.config/photocull config.
//
// Fixture mode (StartupConfiguration's disposable-fixture flow) takes
// precedence over both and is decided before this gate is consulted.

public enum LibraryMode: Equatable, Sendable {
    case real, dev, fixture

    /// The one process-wide mode. Set once at startup (PhotoCullMain), after
    /// fixture resolution. The safe default is DEV: any entry point that never
    /// ran the detection — test harnesses, check binaries, bare executables —
    /// can only ever reach the throwaway dev library.
    public static var current: LibraryMode = .dev

    /// Bundle identifier of the real, installed app.
    static let realBundleIdentifier = "local.photocull.swift"

    /// `~/Library/Caches/PhotoCull-Dev` — the DEV-mode library root.
    public static var devRoot: String {
        NSHomeDirectory() + "/Library/Caches/PhotoCull-Dev"
    }

    /// Mode for a given bundle identity + bundle path (`*.app` directory the
    /// executable lives in). Symlinks are resolved on both sides; only an
    /// exact canonical match against the installed locations yields REAL.
    public static func detect(bundleIdentifier: String?, bundlePath: String?) -> LibraryMode {
        guard bundleIdentifier == realBundleIdentifier,
              let bundlePath, !bundlePath.isEmpty,
              let resolved = canonical(bundlePath) else { return .dev }
        return realBundlePaths().contains(resolved) ? .real : .dev
    }

    /// Canonical (realpath) spellings of the two installed-bundle locations.
    static func realBundlePaths() -> [String] {
        let userApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/PhotoCull.app").path
        return ["/Applications/PhotoCull.app", userApps].compactMap(canonical)
    }

    /// Whether `path` (absolute or `~`-relative, existing or not) is contained
    /// in the DEV root once symlinks are resolved. Symlink escapes out of the
    /// dev root fail this test. Used to reject dev configs or Settings saves
    /// that would point at real (or any outside) folders.
    public static func devContains(_ path: String) -> Bool {
        contains(path, root: canonical(devRoot) ?? devRoot)
    }

    /// The real library (`~/Pictures/PhotoCull`) and the real config folder
    /// (`~/.config/photocull`): the two places a disposable run never opens.
    static func realDataRoots() -> [String] {
        [NSHomeDirectory() + "/Pictures/PhotoCull", NSHomeDirectory() + "/.config/photocull"]
    }

    /// Whether `path` is (or resolves into) the real library or the real config
    /// folder. Read-only: it stats ancestors, it never creates anything.
    public static func realDataContains(_ path: String) -> Bool {
        realDataRoots().contains { contains(path, root: canonical($0) ?? $0) }
    }

    /// Whether a library root may be opened in this mode, throwing instead of
    /// returning a Bool so a caller cannot forget the check.
    ///
    /// This is the gate every store-opening client calls *before* it touches
    /// the disk — `LibraryStore(root:)` creates `<root>/.photocull/`, so a root
    /// checked too late would already have written there:
    ///
    ///   * DEV opens only the throwaway dev library (`devContains`, the same
    ///     rule `PCConfig.validate` and the DEV loader apply).
    ///   * REAL opens any root *except* the dev library, so an installed app can
    ///     never cull the throwaway one.
    ///   * FIXTURE opens any root except the dev library and the real
    ///     library/config: a disposable run reads and writes only its own
    ///     generated folders.
    ///
    /// `path` is a configured folder that a caller has already expanded
    /// (`PCConfig.expandHome` + `URL(fileURLWithPath:)`), which is how the app
    /// reads `paths.inbox` everywhere.
    public static func requireLibraryRoot(_ path: String, mode: LibraryMode = current) throws {
        let reason: String?
        switch mode {
        case .dev:
            reason = devContains(path)
                ? nil
                : "development runs only open a library inside \(devRoot), not \(path)"
        case .real:
            reason = devContains(path)
                ? "the installed app (REAL) never opens the development library: \(path)"
                : nil
        case .fixture:
            reason = realDataContains(path)
                ? "fixture runs never open real data: \(path)"
                : (devContains(path)
                    ? "fixture runs never open the development library: \(path)"
                    : nil)
        }
        if let reason { throw LibraryClientError.refusedRoot(path: path, reason: reason) }
    }

    /// Canonical containment of `path` in `root`, for an existing or not-yet
    /// existing path: realpath resolves only what exists, so containment is
    /// judged from the deepest existing ancestor.
    private static func contains(_ path: String, root: String) -> Bool {
        var candidate = PCConfig.expandHome(path)
        var resolved = canonical(candidate)
        while resolved == nil {
            let parent = (candidate as NSString).deletingLastPathComponent
            guard parent != candidate else { return false }
            candidate = parent
            resolved = canonical(candidate)
        }
        guard let base = resolved else { return false }
        return base == root || base.hasPrefix(root + "/")
    }

    /// Throws when `path` nominally lives under the DEV root but resolves
    /// outside it (a planted symlink in a default/fallback path). Paths that do
    /// not claim the dev root are left to their own validation.
    public static func requireDevContainment(_ path: String, _ label: String) throws {
        guard current == .dev else { return }
        let expanded = PCConfig.expandHome(path)
        guard expanded == devRoot || expanded.hasPrefix(devRoot + "/") else { return }
        guard devContains(expanded) else {
            throw FinalizeSafetyError("Development \(label) folder resolves outside the dev library")
        }
    }

    /// Traps unless the dev root and its config folder are real directories
    /// (not symlinks) and the config file, if present, is a regular file, and
    /// the dev root does not resolve into the real library or config. A
    /// symlink planted there could otherwise route dev reads/writes — or the
    /// regeneration of a bad dev config — into real data. Dev builds only.
    public static func requireSafeDevRoot() {
        let fm = FileManager.default
        for dir in [devRoot, devRoot + "/config"] {
            if !fm.fileExists(atPath: dir) { try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true) }
            var st = stat()
            precondition(lstat(dir, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR,
                         "PhotoCull dev root is not a real directory: \(dir)")
        }
        // Refuse symlinked data subfolders under the dev root so a planted link
        // cannot redirect DEV Finalize/Ingest into real data.
        for sub in ["inbox", "archive", "dump", "export"] {
            var st = stat()
            let path = devRoot + "/" + sub
            if lstat(path, &st) == 0 {
                precondition(st.st_mode & S_IFMT == S_IFDIR,
                             "PhotoCull dev subfolder is not a real directory: \(path)")
            }
        }
        var st = stat()
        if lstat(devRoot + "/config/config.toml", &st) == 0 {
            precondition(st.st_mode & S_IFMT == S_IFREG, "PhotoCull dev config is not a regular file")
        }
        let root = canonical(devRoot) ?? devRoot
        for real in ["Pictures/PhotoCull", ".config/photocull"] {
            if let r = canonical(NSHomeDirectory() + "/" + real) {
                precondition(root != r && !root.hasPrefix(r + "/") && !r.hasPrefix(root + "/"),
                             "PhotoCull dev root overlaps real data: \(root)")
            }
        }
    }

    static func canonical(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
