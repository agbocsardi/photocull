import Foundation
import PhotoCullCore
import PhotoCullServer

// ServeOptions.swift — the photocull-serve command line.
//
// Hand-rolled: five flags do not justify a dependency, and the deployment side
// (docs/REMOTE-CULL.md §6) needs a stable, tiny contract more than a parser.

struct ServeOptions {
    var real = false
    var dataRoot: String?
    var port = CullServer.defaultPort
    var tokenFile: String?
    var pwa: String?
    var trashRetentionDays = 30
    /// `--archive-retention-days`: opt-in post-Immich archive pruning
    /// (docs/HOME-SERVER.md §10). Nil keeps archived keepers forever; `0`
    /// prunes as soon as Immich confirms; `N > 0` waits `N` days after
    /// confirmation. Requires `--immich-url` and `--immich-key-file`.
    var archiveRetentionDays: Int?
    var immichURL: String?
    var immichKeyFile: String?
    /// `--immich-requeue-archive-date`: a one-shot repair that enqueues an
    /// archived date's files and exits (docs/HOME-SERVER.md §10).
    var immichRequeueDate: String?
    var help = false

    /// A malformed command line: message plus usage on stderr, exit 2.
    enum UsageError: Error, CustomStringConvertible {
        case message(String)

        var description: String {
            switch self {
            case .message(let text): return text
            }
        }
    }

    static let usage = """
    usage: photocull-serve [--real --data-root PATH] [--port N] --token-file PATH [--pwa DIR]
                            [--trash-retention-days N]
                            [--immich-url URL --immich-key-file PATH [--archive-retention-days N]]
                            [--real --data-root PATH --immich-requeue-archive-date YYYY-MM-DD]

    Serve the PhotoCull HTTP API v2 and the phone web app on 127.0.0.1.

      --real              serve a real library (requires --data-root)
      --data-root PATH    library folder: inbox/, archive/ and dump/ live under it,
                          and it must hold the owner-created .photocull-serve-root
                          marker
      --port N            listen port (default \(CullServer.defaultPort))
      --token-file PATH   file holding the bearer token: a regular file (not a
                          symlink), not accessible by group or others, at least 32
                          characters (not needed with
                          --immich-requeue-archive-date)
      --pwa DIR           phone web app folder (default: bundled or repository pwa/)
      --trash-retention-days N
                          delete trash folders older than N days at startup: the
                          legacy <date>/ folders and those of finalized sessions;
                          0 keeps them forever (default 30)
      --immich-url URL    upload a finalized date's archived keepers to Immich:
                          an http(s) origin, no credentials/query/fragment/path
                          (a trailing /api is accepted). Requires
                          --immich-key-file, and in DEV the host must be loopback
      --immich-key-file PATH
                          file holding the Immich API key: a regular file (not a
                          symlink), not accessible by group or others. The key
                          is never logged
      --archive-retention-days N
                          delete archived keepers N days after Immich confirms
                          them (0 prunes immediately after confirmation; omit to
                          keep archived keepers forever). Requires --immich-url
                          and --immich-key-file
      --immich-requeue-archive-date YYYY-MM-DD
                          queue every JPG/RAW under archive/<date>/ as pending
                          Immich uploads and exit (a repair for a date the
                          retired .photocull-immich/ queue had dropped).
                          Idempotent; needs --real --data-root, never a token
      -h, --help          show this help and exit

    Without --real this is a DEV host: it serves the throwaway library under
    \(PCConfig.abbreviateHome(LibraryMode.devRoot)), exactly like a dev build of
    the app. A DEV host never takes an arbitrary folder.
    """

    static func parse(_ arguments: [String]) throws -> ServeOptions {
        var options = ServeOptions()
        var index = 1

        func value(for flag: String) throws -> String {
            guard index + 1 < arguments.count else {
                throw UsageError.message("\(flag) requires a value")
            }
            index += 1
            return arguments[index]
        }

        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "-h", "--help":
                options.help = true
            case "--real":
                options.real = true
            case "--data-root":
                options.dataRoot = try value(for: argument)
            case "--port":
                let raw = try value(for: argument)
                guard let port = Int(raw), (1...65535).contains(port) else {
                    throw UsageError.message("--port needs a number between 1 and 65535, got \(raw)")
                }
                options.port = port
            case "--token-file":
                options.tokenFile = try value(for: argument)
            case "--trash-retention-days":
                let raw = try value(for: argument)
                guard let days = Int(raw), days >= 0 else {
                    throw UsageError.message("--trash-retention-days needs a number of days (0 keeps "
                        + "everything), got \(raw)")
                }
                options.trashRetentionDays = days
            case "--archive-retention-days":
                let raw = try value(for: argument)
                guard let days = Int(raw), days >= 0 else {
                    throw UsageError.message("--archive-retention-days needs a non-negative number of days "
                        + "(0 prunes immediately after Immich confirms), got \(raw)")
                }
                options.archiveRetentionDays = days
            case "--pwa":
                options.pwa = try value(for: argument)
            case "--immich-url":
                options.immichURL = try value(for: argument)
            case "--immich-key-file":
                options.immichKeyFile = try value(for: argument)
            case "--immich-requeue-archive-date":
                options.immichRequeueDate = try value(for: argument)
            default:
                throw UsageError.message("unknown argument \(argument)")
            }
            index += 1
        }

        guard !options.help else { return options }
        // The re-queue repair writes queue rows and exits: it serves nothing, so
        // it needs neither a bearer token nor an Immich origin.
        if options.immichRequeueDate == nil {
            guard options.tokenFile != nil else {
                throw UsageError.message("--token-file is required")
            }
        }
        if options.dataRoot != nil && !options.real {
            throw UsageError.message("--data-root is only for --real; a DEV host always uses "
                + PCConfig.abbreviateHome(LibraryMode.devRoot))
        }
        if options.real && options.dataRoot == nil {
            throw UsageError.message("--real requires --data-root PATH")
        }
        // The hand-off is one feature: half of its configuration is a typo, not
        // a host that uploads somewhere.
        if (options.immichURL == nil) != (options.immichKeyFile == nil) {
            throw UsageError.message("--immich-url and --immich-key-file go together; give both or neither")
        }
        if options.archiveRetentionDays != nil && options.immichURL == nil {
            throw UsageError.message("--archive-retention-days requires --immich-url and --immich-key-file")
        }
        return options
    }
}
