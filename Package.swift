// swift-tools-version:6.0
import PackageDescription

// The SwiftUI/AppKit app exists only on macOS. Core, Server and Host (and the
// tests) must also build on Linux, where a headless home server will use them.
#if os(macOS)
let appProducts: [Product] = [.executable(name: "PhotoCull", targets: ["PhotoCullApp"])]
let appTargets: [Target] = [
    .executableTarget(name: "PhotoCullApp",
                      dependencies: ["PhotoCullCore", "PhotoCullHost", "PhotoCullImmich", "PhotoCullImage"],
                      swiftSettings: [.swiftLanguageMode(.v5)]),
]
#else
let appProducts: [Product] = []
let appTargets: [Target] = []
#endif

// image-core is a Rust staticlib (docs/IMAGE-PIPELINE.md §4). A fixed path
// relative to the package root keeps the manifest free of absolute paths, so
// the Mac app, the Linux server and the Docker build all link the same library.
// scripts/build-image-core.sh produces it; a bare `swift build` on a fresh
// checkout fails at link time with "library 'photocull_image' not found".
let imageCoreDirectory = Context.packageDirectory + "/.build/image-core/lib"

// Rust's std staticlib needs libpthread/dl/m on Linux; macOS gets -lSystem -lc
// -lm, which Swift links anyway (cargo ... --print native-static-libs).
#if os(Linux)
let imageCoreLinuxLibraries: [LinkerSetting] = [
    .linkedLibrary("pthread"), .linkedLibrary("dl"), .linkedLibrary("m"),
]
// What SQLite's amalgamation needs on Linux: pthread for its mutexes, dl and m
// for the rest. macOS gets them from libSystem.
let sqliteLinuxLibraries: [LinkerSetting] = [
    .linkedLibrary("pthread"), .linkedLibrary("dl"), .linkedLibrary("m"),
]
#else
let imageCoreLinuxLibraries: [LinkerSetting] = []
let sqliteLinuxLibraries: [LinkerSetting] = []
#endif

let package = Package(
    name: "PhotoCull",
    platforms: [.macOS(.v14)],
    products: appProducts + [
        .library(name: "PhotoCullCore", targets: ["PhotoCullCore"]),
        .library(name: "PhotoCullServer", targets: ["PhotoCullServer"]),
        // The host behind the HTTP API: PhotoCullCore answers CullServer's questions.
        .library(name: "PhotoCullHost", targets: ["PhotoCullHost"]),
        // Immich upload client (docs/REMOTE-CULL.md §9). The Mac app sends a
        // finalized session's keepers through it (§10); photocull-serve owns the
        // durable post-Finalize hand-off with the same client.
        .library(name: "PhotoCullImmich", targets: ["PhotoCullImmich"]),
        // Headless host for a home server: the same API and PWA, own data root.
        .executable(name: "photocull-serve", targets: ["PhotoCullServe"]),
        .executable(name: "PhotoCullTests", targets: ["PhotoCullTests"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hummingbird-project/hummingbird", from: "2.0.0"),
        // Embedded lifecycle for the HTTP listener: start it, stop it programmatically.
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", from: "2.0.0"),
        // SHA-256 for sync uploads on Linux (macOS uses CryptoKit). Already in
        // the graph through Hummingbird; the range matches its other users.
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"6.0.0"),
    ],
    targets: [
        // The C ABI of image-core as a Swift module. Its header is a symlink to
        // image-core/include/photocull_image.h, so there is one source of truth
        // and no copy to keep in sync. Unsafe flags are allowed in a root package.
        .target(name: "CPhotoCullImage",
                linkerSettings: [
                    .unsafeFlags(["-L", imageCoreDirectory]),
                    .linkedLibrary("photocull_image"),
                ] + imageCoreLinuxLibraries),
        // The official SQLite amalgamation, vendored (docs/ARCHITECTURE.md §2.2,
        // Sources/CSQLite/README.md). Every platform links this copy, so macOS,
        // the Linux tests and the static Docker image share one SQLite and the
        // server needs no system libsqlite3. The module name avoids Apple's
        // system `SQLite3` module, which would link the OS library instead.
        .target(name: "CSQLite",
                cSettings: [
                    .define("SQLITE_THREADSAFE", to: "1"),
                    .define("SQLITE_DEFAULT_WAL_SYNCHRONOUS", to: "1"),
                    .define("SQLITE_DQS", to: "0"),
                    .define("SQLITE_OMIT_DEPRECATED"),
                    .define("SQLITE_OMIT_LOAD_EXTENSION"),
                    .define("SQLITE_DEFAULT_FOREIGN_KEYS", to: "1"),
                    .define("SQLITE_ENABLE_API_ARMOR"),
                    // The amalgamation redefines MIN/MAX, which clang reports as
                    // ambiguous against sys/param.h's own macros (39 notes per
                    // build). The file is vendored unmodified, so the noise is
                    // suppressed here rather than patched there.
                    .unsafeFlags(["-Wno-ambiguous-macro"]),
                ],
                linkerSettings: sqliteLinuxLibraries),
        // Swift wrapper over the C ABI: Data in, Data out, typed errors.
        .target(name: "PhotoCullImage", dependencies: ["CPhotoCullImage"],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "PhotoCullCore",
                dependencies: [
                    "PhotoCullImage",
                    "CSQLite",
                    .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
                ],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        // Remote-culling HTTP API. Independent of PhotoCullCore and of ImageIO,
        // so it builds everywhere.
        .target(name: "PhotoCullServer",
                dependencies: [
                    .product(name: "Hummingbird", package: "hummingbird"),
                    .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
                ],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        // The host: a library behind the HTTP API. Kept out of PhotoCullServer so
        // the server stays usable by a headless host. Also owns the one
        // `ImmichUploader` both hosts run (docs/ARCHITECTURE.md §5), which is why
        // it depends on the Immich client.
        .target(name: "PhotoCullHost",
                dependencies: ["PhotoCullCore", "PhotoCullServer", "PhotoCullImmich",
                               // The uploaded 2048 px previews are rendered with
                               // the same image-core call the host uses (§3.2).
                               "PhotoCullImage"],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        // Immich's upload API for the later server-side Finalize hand-off:
        // ping and one streamed multipart upload. Deliberately free of
        // PhotoCullCore: it needs no library, decoding or stacking logic.
        .target(name: "PhotoCullImmich",
                dependencies: [
                    // SHA-1 (Immich's checksum) on Linux; macOS uses CryptoKit.
                    .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
                ],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        // The home-server host: PhotoCullCore's library behind CullServer, with its
        // own mode gate and data root instead of the Mac app's config. Built on
        // Linux and macOS; no AppKit, no SwiftUI.
        .executableTarget(name: "PhotoCullServe",
                          dependencies: ["PhotoCullCore", "PhotoCullHost", "PhotoCullServer",
                                         "PhotoCullImmich"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        // Host, Server and Immich are here for the host-side suites: the culling
        // backend, the finalize route and the unified Immich uploader.
        .executableTarget(name: "PhotoCullTests",
                          dependencies: ["PhotoCullCore", "PhotoCullImage", "PhotoCullHost",
                                         "PhotoCullServer", "PhotoCullImmich"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
    ] + appTargets
)
