import Foundation

// SyncLedger.swift — what one Mac → server pass may claim, and what it must
// not (docs/REMOTE-CULL.md §7). Nothing here is persisted and nothing here is
// evidence: the server's own answer, read during the pass, is the only source
// of truth for "verified". The uploader's bookkeeping beside the inbox is its
// hash cache — about resuming uploads, never about what the server holds:
//
//   <parent of inbox>/.photocull-sync/<server + inbox digest>/<date>.json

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

/// Session-folder entries the uploader cannot send: every non-dot regular file
/// that is not one of the session's syncable photos, and every non-dot
/// subfolder. They are why such a session is never safe to wipe — a wipe would
/// lose files the server never received. Dot-prefixed entries (the sidecar,
/// `.DS_Store`, …) never count.
public struct SyncUnsyncable: Sendable, Equatable {
    /// File names, sorted by UTF-8 bytes.
    public var files: [String]
    /// Subfolder names, sorted by UTF-8 bytes.
    public var folders: [String]

    public init(files: [String] = [], folders: [String] = []) {
        self.files = files; self.folders = folders
    }

    public var isEmpty: Bool { files.isEmpty && folders.isEmpty }

    /// `nil` when nothing blocks the session, otherwise the reason shown in
    /// the Settings list, e.g. "1 file sync can’t upload".
    public var reason: String? {
        guard !isEmpty else { return nil }
        var parts: [String] = []
        if !files.isEmpty { parts.append(Self.count(files.count, "file")) }
        if !folders.isEmpty { parts.append(Self.count(folders.count, "folder")) }
        return parts.joined(separator: " and ") + " sync can’t upload"
    }

    private static func count(_ number: Int, _ noun: String) -> String {
        "\(number) \(noun)\(number == 1 ? "" : "s")"
    }

    /// `photos` must come from `localPhotos`, so "syncable" here means exactly
    /// "the uploader would send it".
    public static func scan(folder: URL, photos: [SyncLocalPhoto]) throws -> SyncUnsyncable {
        let syncable = Set(photos.flatMap {
            [$0.jpg?.lastPathComponent, $0.raw?.lastPathComponent].compactMap { $0 }
        })
        let entries = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey])
        var files: [String] = [], folders: [String] = []
        for entry in entries {
            let name = entry.lastPathComponent
            if name.utf8.first == UInt8(ascii: ".") { continue }
            if (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                folders.append(name)
            } else if !syncable.contains(name) {
                files.append(name)
            }
        }
        return SyncUnsyncable(files: files.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) },
                              folders: folders.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) })
    }
}

/// Per-session progress shown in the sidebar and the Settings panel.
public struct SyncSessionStatus: Sendable, Equatable {
    /// How long a pass's server answer counts as evidence. The uploader passes
    /// every 30 s, so a running uploader is always well inside this. Anything
    /// older is treated as unknown — a stalled pass or a slept machine is not
    /// evidence that a wipe is safe.
    public static let freshness: TimeInterval = 120

    public var date: String
    /// Required files the server reports `complete`.
    public var verified: Int
    /// Files that must be server-verified for the session to be safe to wipe:
    /// every JPG, plus every RAW except those of photos decided reject.
    public var required: Int
    /// When the server reported this state.
    public var checked: Date
    /// Why a wipe would lose something the sync cannot replace (files or
    /// folders in the session folder that it cannot upload); `nil` when
    /// nothing blocks the session.
    public var blocked: String?

    public init(date: String, verified: Int, required: Int, checked: Date, blocked: String? = nil) {
        self.date = date; self.verified = verified; self.required = required
        self.checked = checked; self.blocked = blocked
    }

    /// Every required file is `complete` on the server, there is at least one,
    /// and nothing in the folder is beyond the sync's reach. Says nothing
    /// about how old the answer is.
    public var serverVerified: Bool { blocked == nil && required > 0 && verified == required }

    public func isFresh(at now: Date = Date()) -> Bool {
        now.timeIntervalSince(checked) <= Self.freshness
    }

    /// The badge: the server verified every required file and that answer is
    /// still fresh. A stale or blocked session is unknown, never safe.
    public var safeToWipe: Bool { serverVerified && isFresh() }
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

    /// `<parent of inbox>/.photocull-sync/<digest of server + inbox>`.
    public static func destinationFolder(origin: URL, inbox: URL) -> URL {
        let digest = SyncHash.hex(Data((origin.absoluteString + "\n" + inbox.path).utf8))
        return inbox.deletingLastPathComponent()
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(digest, isDirectory: true)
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

    /// One session's wipe claim, from a pass that just ran.
    ///
    /// - `photos`: what the uploader would send from the folder as it is now.
    /// - `rejects`: photos decided reject on the Mac **or** on the server, read
    ///   fresh in that same pass. Their RAWs are the one deliberate exception:
    ///   the uploader never sends them, so they are not required. Undecided
    ///   photos count in full.
    /// - `states`: the server's per-file answer from the same pass. Anything
    ///   `missing`, `partial`, `present` or absent is unverified.
    /// - `unsyncable`: entries the uploader cannot send; any of them blocks.
    public static func status(date: String, photos: [SyncLocalPhoto], rejects: Set<String>,
                              states: [String: SyncFileState.State], checked: Date,
                              unsyncable: SyncUnsyncable) -> SyncSessionStatus {
        var required = Set<String>()
        for photo in photos {
            if let jpg = photo.jpg { required.insert(jpg.lastPathComponent) }
            if let raw = photo.raw, !rejects.contains(photo.stem) { required.insert(raw.lastPathComponent) }
        }
        let verified = required.lazy.filter { states[$0] == .complete }.count
        return SyncSessionStatus(date: date, verified: verified, required: required.count,
                                 checked: checked, blocked: unsyncable.reason)
    }
}
