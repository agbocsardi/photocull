import Foundation

// SyncLedger.swift — per-file upload state the Mac records for one server
// (docs/REMOTE-CULL.md §7). It lives beside the inbox like the rest of the
// upload bookkeeping:
//
//   <parent of inbox>/.photocull-sync/<server + inbox digest>/<date>.json   hash cache
//   <parent of inbox>/.photocull-sync/<server + inbox digest>/state/<date>.json
//
// The state file is the last per-file answer the server gave for a session.
// The server is the only source of truth for "verified": the uploader writes
// these states from a status response, never from what it uploaded itself.

/// One local photo the uploader would send: JPG, RAW, or both.
public struct SyncLocalPhoto: Sendable, Equatable {
    /// UPPERCASED stem.
    public var stem: String
    public var jpg: URL?
    public var raw: URL?

    public init(stem: String, jpg: URL?, raw: URL?) {
        self.stem = stem; self.jpg = jpg; self.raw = raw
    }
}

/// Which original a ledger entry describes.
public enum SyncFileKind: String, Codable, Sendable {
    case jpg, raw
}

/// One original and the state the server reported for it.
public struct SyncLedgerFile: Codable, Sendable, Equatable {
    public var name: String
    /// UPPERCASED stem this file belongs to.
    public var stem: String
    public var kind: SyncFileKind
    public var state: SyncFileState.State

    public init(name: String, stem: String, kind: SyncFileKind, state: SyncFileState.State) {
        self.name = name; self.stem = stem; self.kind = kind; self.state = state
    }
}

/// The server's last answer for one session.
public struct SyncLedgerSession: Codable, Sendable, Equatable {
    public var date: String
    /// Every file in the manifest, in manifest order.
    public var files: [SyncLedgerFile]
    /// When the Mac asked (this machine's clock).
    public var checked: Date

    public init(date: String, files: [SyncLedgerFile], checked: Date) {
        self.date = date; self.files = files; self.checked = checked
    }
}

/// Per-session progress shown in the sidebar and the Settings panel.
public struct SyncSessionStatus: Sendable, Equatable {
    public var date: String
    /// Required files the server reports `complete`.
    public var verified: Int
    /// Files that must be server-verified for the session to be safe to wipe:
    /// every JPG, plus every RAW except those of photos decided reject.
    public var required: Int
    /// When the server reported this state.
    public var checked: Date
    /// True when every required file is verified and there is at least one.
    public var safeToWipe: Bool

    public init(date: String, verified: Int, required: Int, checked: Date, safeToWipe: Bool) {
        self.date = date; self.verified = verified; self.required = required
        self.checked = checked; self.safeToWipe = safeToWipe
    }
}

/// What one Mac → server pass accomplished: its status line plus the fresh
/// per-session state the server reported during the pass.
public struct SyncRunResult: Sendable, Equatable {
    public var summary: String
    public var sessions: [SyncSessionStatus]

    public init(summary: String, sessions: [SyncSessionStatus]) {
        self.summary = summary; self.sessions = sessions
    }
}

public enum SyncLedger {
    /// `<parent of inbox>/.photocull-sync`.
    public static let folderName = ".photocull-sync"
    static let stateFolderName = "state"

    /// `<parent of inbox>/.photocull-sync/<digest of server + inbox>`.
    public static func destinationFolder(origin: URL, inbox: URL) -> URL {
        let digest = SyncHash.hex(Data((origin.absoluteString + "\n" + inbox.path).utf8))
        return inbox.deletingLastPathComponent()
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(digest, isDirectory: true)
    }

    static func stateFile(date: String, origin: URL, inbox: URL) -> URL {
        destinationFolder(origin: origin, inbox: inbox)
            .appendingPathComponent(stateFolderName, isDirectory: true)
            .appendingPathComponent(date + ".json")
    }

    /// Records the server's latest per-file answer for `session.date`.
    public static func save(_ session: SyncLedgerSession, origin: URL, inbox: URL) throws {
        let file = stateFile(date: session.date, origin: origin, inbox: inbox)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(session).write(to: file, options: .atomic)
    }

    /// The photos the uploader would send from `folder`, sorted by stem.
    /// Throws for unreadable folders; `nil` is never a valid answer.
    public static func localPhotos(folder: URL, cfg: PCConfig) throws -> [SyncLocalPhoto] {
        let scanned = try FilePairs.scan(folder: folder, jpgExts: cfg.jpgExtSet, rawExts: cfg.rawExtSet)
        var photos = scanned.pairs.map {
            SyncLocalPhoto(stem: $0.stem, jpg: $0.jpg, raw: $0.raw)
        }
        for raw in scanned.orphanRAWs {
            let stem = raw.deletingPathExtension().lastPathComponent.uppercased()
            photos.append(SyncLocalPhoto(stem: stem, jpg: nil, raw: raw))
        }
        return photos.sorted { $0.stem < $1.stem }
    }

    /// A session is safe to wipe when every file the sync would upload is
    /// server-verified, except the RAW of a photo currently decided reject
    /// (deliberately never uploaded). Undecided photos count in full. Required
    /// files are the folder's current files plus the recorded manifest's, so a
    /// name the server never verified keeps blocking it.
    public static func status(date: String, photos: [SyncLocalPhoto], rejects: Set<String>,
                              ledger: SyncLedgerSession?) -> SyncSessionStatus? {
        guard !photos.isEmpty else { return nil }
        // Required: everything the uploader would send, from the folder as it is
        // now and from the recorded manifest (a declared file keeps counting
        // even if its Mac copy vanished). Rejected RAWs are the one exception.
        var required = Set<String>()
        var rejectedRAWs = Set<String>()
        for photo in photos {
            if let jpg = photo.jpg { required.insert(jpg.lastPathComponent) }
            if let raw = photo.raw {
                if rejects.contains(photo.stem) { rejectedRAWs.insert(raw.lastPathComponent) }
                else { required.insert(raw.lastPathComponent) }
            }
        }
        for file in ledger?.files ?? [] {
            if file.kind == .raw, rejects.contains(file.stem) { rejectedRAWs.insert(file.name) }
            else { required.insert(file.name) }
        }
        required.subtract(rejectedRAWs)
        let verified = Set((ledger?.files ?? []).lazy.filter { $0.state == .complete }.map(\.name))
        let count = required.lazy.filter { verified.contains($0) }.count
        return SyncSessionStatus(date: date, verified: count, required: required.count,
                                 checked: ledger?.checked ?? .distantPast,
                                 safeToWipe: !required.isEmpty && count == required.count)
    }
}
