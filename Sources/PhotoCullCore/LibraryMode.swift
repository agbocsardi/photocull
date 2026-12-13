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
// /Applications/Picnick.app or ~/Applications/Picnick.app (or the legacy
// PhotoCull.app name), and the bundle identifier must be local.photocull.swift.
// Everything else — `swift run`, .build/debug/PhotoCull, .build/release/PhotoCull,
// dist/Picnick.app, an app running from a mounted DMG, any other location — is
// DEV and uses the throwaway library under ~/Library/Caches/PhotoCull-Dev, never
// the real ~/Pictures/PhotoCull library or ~/.config/photocull config.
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

    /// Canonical (realpath) spellings of the installed-bundle locations.
    static func realBundlePaths() -> [String] {
        let userApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications")
        let candidates = [
            "/Applications/Picnick.app",
            userApps.appendingPathComponent("Picnick.app").path,
            "/Applications/PhotoCull.app",
            userApps.appendingPathComponent("PhotoCull.app").path,
        ]
        return candidates.compactMap(canonical)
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
        realDataRoots().contains {
            contains(path, root: canonical($0) ?? $0) || nominallyUnder(path, $0)
        }
    }

    /// `<parent of inbox>`: the library root that holds `.photocull/state.db`,
    /// `trash/`, the preview cache and the upload staging folders.
    ///
    /// This is the one derivation of "the database root of a config": the store
    /// and everything that has to sit beside the inbox live in the inbox's
    /// parent, so an inbox that is its own parent (`/`) has no library root at
    /// all. `requireLibraryRoots` uses it, and `PCConfig.validate` reports the
    /// same root the client opens.
    /// The uploader's data root for a config: `<parent of inbox>`, the same
    /// derivation the root gate uses, as a URL for a host that builds one client
    /// per library (docs/ARCHITECTURE.md §5). Read-only: the mode gate is still
    /// `requireLibraryRoots`.
    public static func uploaderRoot(forInbox inbox: String) -> URL {
        URL(fileURLWithPath: libraryRoot(forInbox: PCConfig.expandHome(inbox)))
    }

    public static func libraryRoot(forInbox inbox: String) -> String {
        var path = PCConfig.expandHome(inbox)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return (path as NSString).deletingLastPathComponent
    }

    /// The two folders one library spans: the inbox whose subfolders are the
    /// sessions, and the root that holds `.photocull/` beside it.
    public struct LibraryRoots: Sendable, Equatable {
        public var inbox: String
        public var root: String

        public init(inbox: String, root: String) {
            self.inbox = inbox
            self.root = root
        }
    }

    /// Whether a config's library may be opened in this mode, throwing instead
    /// of returning a Bool so a caller cannot forget the check.
    ///
    /// This is the gate every store-opening client calls *before* it touches
    /// the disk — `LibraryStore(root:)` creates `<root>/.photocull/`, so a folder
    /// checked too late would already have written there. It derives the root
    /// with `libraryRoot(forInbox:)` and then judges **both** folders, each after
    /// realpath, so a symlink cannot smuggle either one out of the folders this
    /// mode may open:
    ///
    ///   * DEV opens only the throwaway dev library: the inbox *and* the root
    ///     must resolve inside `devRoot` (the rule `PCConfig.validate` and the
    ///     DEV loader apply). Checking only the root missed an inbox that is a
    ///     symlink out of the dev library.
    ///   * REAL opens anything except the dev library: neither folder may
    ///     resolve into it, so an installed app can never cull the throwaway
    ///     one.
    ///   * FIXTURE opens only the generated fixture root `PCConfig.loadFixture`
    ///     accepts, with the inbox inside it, and never real data or the dev
    ///     library.
    ///
    /// `path` is a configured folder (`paths.inbox`), `~`-expanded here.
    public static func requireLibraryRoots(inbox path: String,
                                           mode: LibraryMode = current) throws -> LibraryRoots {
        var inbox = PCConfig.expandHome(path)
        while inbox.count > 1, inbox.hasSuffix("/") { inbox.removeLast() }
        guard inbox.utf8.first == UInt8(ascii: "/") else {
            throw LibraryClientError.refusedRoot(
                path: inbox, reason: "the inbox needs an absolute path: \(inbox)")
        }
        let root = libraryRoot(forInbox: inbox)
        func refuse(_ path: String, _ reason: String) -> LibraryClientError {
            LibraryClientError.refusedRoot(path: path, reason: reason)
        }
        // The store, its trash and its staging folders are the inbox's siblings,
        // never the inbox itself: there is nowhere to put them.
        guard root != inbox else {
            throw refuse(inbox, "the inbox cannot be the library root itself: \(inbox)")
        }
        let dev = canonical(devRoot) ?? devRoot
        switch mode {
        case .dev:
            // An inbox that *is* the dev root lands here too: its database root
            // would be `~/Library/Caches`, outside the dev library.
            guard contains(root, root: dev) else {
                throw refuse(root, "development runs only open a library inside \(devRoot): "
                    + "the inbox \(inbox) would put its database root at \(root)")
            }
            guard contains(inbox, root: dev) else {
                throw refuse(inbox, "development runs only open an inbox inside \(devRoot): "
                    + "\(inbox) resolves outside it")
            }
        case .real:
            // Refusals also match the nominal path: when the dev library does
            // not exist yet, realpath can't resolve it and a resolved-only check
            // would let REAL open a library inside it.
            guard !contains(inbox, root: dev), !nominallyUnder(inbox, devRoot) else {
                throw refuse(inbox, "the installed app (REAL) never opens the development library: \(inbox)")
            }
            guard !contains(root, root: dev), !nominallyUnder(root, devRoot) else {
                throw refuse(root, "the installed app (REAL) never opens the development library: \(root)")
            }
        case .fixture:
            let resolved = canonical(root) ?? root
            guard PCConfig.isGeneratedFixtureRoot(resolved) else {
                throw refuse(root, "fixture runs only open a generated fixture root under "
                    + "/private/tmp, not \(root)")
            }
            guard contains(inbox, root: resolved) else {
                throw refuse(inbox, "the fixture inbox must be inside its generated root "
                    + "\(resolved): \(inbox)")
            }
            for folder in [root, inbox] {
                guard !realDataContains(folder) else {
                    throw refuse(folder, "fixture runs never open real data: \(folder)")
                }
                guard !devContains(folder) else {
                    throw refuse(folder, "fixture runs never open the development library: \(folder)")
                }
            }
        }
        return LibraryRoots(inbox: inbox, root: root)
    }

    /// Plain path-string containment, without resolving anything. Only ever
    /// used to *refuse*: it catches a path under a folder that does not exist
    /// yet, which the resolved check cannot see.
    private static func nominallyUnder(_ path: String, _ root: String) -> Bool {
        let p = (PCConfig.expandHome(path) as NSString).standardizingPath
        let r = (PCConfig.expandHome(root) as NSString).standardizingPath
        return p == r || p.hasPrefix(r + "/")
    }

    /// Canonical containment of `path` in `root`, for an existing or not-yet
    /// existing path: realpath resolves only what exists, so containment is
    /// judged from the deepest existing ancestor. The missing suffix is never
    /// resolved, so it may not contain `..` (or `.`): `<root>/missing/../../x`
    /// would otherwise be judged by `<root>` while the kernel opens `x`.
    private static func contains(_ path: String, root: String) -> Bool {
        var candidate = PCConfig.expandHome(path)
        var resolved = canonical(candidate)
        while resolved == nil {
            let name = (candidate as NSString).lastPathComponent
            guard name != "..", name != "." else { return false }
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
        // Judge overlap before anything is created: `createDirectory` follows a
        // symlinked ancestor, so a check after it would come too late. Both
        // sides are spelled from their deepest existing ancestor, so legitimate
        // aliases (/var vs /private/var, a relocated ~/Library/Caches) resolve
        // the same way and pass. Re-checked once the folders exist.
        func requireNoOverlap() {
            precondition(!mayOverlapRealData(devRoot), "PhotoCull dev root overlaps real data: \(devRoot)")
        }
        requireNoOverlap()
        let fm = FileManager.default
        for dir in [devRoot, devRoot + "/config"] {
            if !fm.fileExists(atPath: dir) { try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true) }
            var st = stat()
            precondition(lstat(dir, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR,
                         "PhotoCull dev root is not a real directory: \(dir)")
        }
        // Refuse symlinked data subfolders under the dev root so a planted link
        // cannot redirect DEV Finalize/Ingest, the store (`.photocull/state.db`)
        // or the trash into real data.
        for sub in ["inbox", "archive", "dump", "export", ".photocull", "trash"] {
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
        requireNoOverlap()
    }

    /// Whether `path`, once created, could land in (or contain) the real
    /// library or config. Judged before anything is created, from each side's
    /// `resolvedSpelling`; fails closed (true) when either side cannot be
    /// resolved, and compares case-insensitively (APFS default), which can
    /// only refuse more.
    public static func mayOverlapRealData(_ path: String) -> Bool {
        guard let mine = resolvedSpelling(path)?.lowercased() else { return true }
        return realDataRoots().contains { real in
            guard let r = resolvedSpelling(real)?.lowercased() else { return true }
            return mine == r || mine.hasPrefix(r + "/") || r.hasPrefix(mine + "/")
        }
    }

    /// Where `path` lands once created: realpath of its deepest existing
    /// ancestor plus the missing suffix. A dangling symlink on the way is
    /// followed by hand (creating through it lands at its target). Nil when
    /// that cannot be judged: a missing suffix with `.` or `..`, a link loop,
    /// or an entry that exists but neither resolves nor is a readable link.
    static func resolvedSpelling(_ path: String, hops: Int = 0) -> String? {
        guard hops < 32 else { return nil }
        var candidate = PCConfig.expandHome(path)
        var suffix: [String] = []
        func appendingSuffix(_ base: String) -> String {
            suffix.reversed().reduce(base) { ($0 as NSString).appendingPathComponent($1) }
        }
        while true {
            if let base = canonical(candidate) { return appendingSuffix(base) }
            var st = stat()
            if lstat(candidate, &st) == 0 {
                guard st.st_mode & S_IFMT == S_IFLNK,
                      let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate)
                else { return nil }
                let parent = (candidate as NSString).deletingLastPathComponent
                let next = target.hasPrefix("/") ? target : parent + "/" + target
                return resolvedSpelling(appendingSuffix(next), hops: hops + 1)
            }
            // Only a missing entry is a suffix to append; any other failure
            // (EACCES, ELOOP, ...) cannot be judged.
            guard errno == ENOENT || errno == ENOTDIR else { return nil }
            let name = (candidate as NSString).lastPathComponent
            let parent = (candidate as NSString).deletingLastPathComponent
            guard name != "..", name != ".", parent != candidate else { return nil }
            suffix.append(name)
            candidate = parent
        }
    }

    static func canonical(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
