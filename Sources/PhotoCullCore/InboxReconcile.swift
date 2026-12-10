import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// InboxReconcile.swift — disk reconciliation between one session's inbox folder
// and its `photos` rows (docs/ARCHITECTURE.md §2.4).
//
// Plain files on disk are truth for *which photos exist*; `state.db` is truth
// for decisions, edits, EXIF caches and queues. One pass therefore:
//
//   • inserts a row for a stem that only exists on disk (JPG-only, JPG+RAW, or
//     a RAW whose JPG was removed → RAW-only),
//   • rewrites a row only when a file's name, size or mtime actually differs,
//   • deletes a row whose files are gone from the folder,
//   • never touches `decisions` (a stem that disappears and comes back keeps its
//     culling and edit state),
//   • clears `preview_etag`, `exif_json` and the affected `*_sha256` when a file
//     changed, because the cached preview/EXIF/hash described the old bytes.
//
// The disk is scanned first; the merge then runs in one `BEGIN IMMEDIATE`
// transaction (`LibraryStore.updatePhotos`) against rows read under the lock, so
// a pass is all-or-nothing, bumps `rev` at most once, and cannot overwrite an
// upload that changed a row after the scan. Only disk-derived (`complete`)
// file slots are ever cleared: a slot an upload is still filling is left alone.
// A file that cannot be inspected makes its stem "uncertain", and an uncertain
// stem is never changed or deleted — an unclear scan is never destructive.

/// What one reconciliation pass did. Stems are UPPERCASED and sorted.
public struct InboxReconcileSummary: Sendable, Equatable {
    /// Stems that had no row and got one.
    public var inserted: [String]
    /// Stems whose row changed because a file's name, size or mtime changed
    /// (including a file appearing or disappearing next to its pair).
    public var changed: [String]
    /// Stems whose row was dropped because every one of its files is gone.
    public var removed: [String]
    /// Stems the folder and the database already agree on; nothing was written.
    public var unchanged: [String]
    /// The folder is not there (removed in Finder, volume unmounted). Nothing
    /// was written and nothing was deleted: the session is reported absent
    /// instead of being destroyed.
    public var folderMissing: Bool
    /// The session after the pass, i.e. its authoritative `rev`.
    public var session: SessionRecord

    public init(session: SessionRecord, inserted: [String] = [], changed: [String] = [],
                removed: [String] = [], unchanged: [String] = [],
                folderMissing: Bool = false) {
        self.session = session
        self.inserted = inserted
        self.changed = changed
        self.removed = removed
        self.unchanged = unchanged
        self.folderMissing = folderMissing
    }

    /// True when the pass wrote at least one row (and so bumped `rev`).
    public var didWrite: Bool { !inserted.isEmpty || !changed.isEmpty || !removed.isEmpty }
}

public enum InboxReconcile {
    // MARK: - Public entry points

    /// `<root>/inbox/<folderName>`, the folder a session's files live in.
    public static func inboxFolder(store: LibraryStore, folderName: String) -> URL {
        inboxFolder(inbox: store.inboxURL(), folderName: folderName)
    }

    /// `inbox/<folderName>` for a host whose configured inbox is not
    /// `<root>/inbox` (see `LibraryStore.inboxURL(_:)`).
    public static func inboxFolder(inbox: URL, folderName: String) -> URL {
        inbox.appendingPathComponent(folderName, isDirectory: true)
    }

    /// Reconciles the folder of an existing session, using the extension sets of
    /// the running configuration (read from memory; no config file is touched).
    /// `inbox` is the host's configured inbox folder; the default is
    /// `<root>/inbox`.
    @discardableResult
    public static func reconcile(store: LibraryStore, sessionID: String,
                                 config: PCConfig, inbox: URL? = nil) throws -> InboxReconcileSummary {
        let session = try store.requireWritable(sessionID: sessionID)
        return try reconcile(store: store, sessionID: sessionID,
                             folder: inboxFolder(inbox: store.inboxURL(inbox),
                                                 folderName: session.folderName),
                             jpgExtensions: config.jpgExtSet, rawExtensions: config.rawExtSet)
    }

    /// One reconciliation pass over `folder` for `sessionID`.
    ///
    /// Throws `LibraryStoreError.sessionNotWritable`/`.sessionFinalized` before
    /// writing anything when the session is not `open`: a finalize in flight owns
    /// the files and must not have rows rewritten under it.
    @discardableResult
    public static func reconcile(store: LibraryStore, sessionID: String, folder: URL,
                                 jpgExtensions: Set<String>,
                                 rawExtensions: Set<String>) throws -> InboxReconcileSummary {
        let current = try store.requireWritable(sessionID: sessionID)

        guard isDirectory(folder) else {
            return InboxReconcileSummary(session: current, folderMissing: true)
        }

        // A folder that vanishes mid-listing throws here, before any write.
        let (disk, uncertain) = try scanDisk(folder: folder, jpgExtensions: jpgExtensions,
                                             rawExtensions: rawExtensions)

        var summary = InboxReconcileSummary(session: current)
        let session = try store.updatePhotos(sessionID: sessionID) { rows in
            summary = InboxReconcileSummary(session: current)
            var upserts: [PhotoRecord] = []
            var deletes: [String] = []
            for stem in Set(disk.keys).union(rows.keys).sorted() {
                let existing = rows[stem]
                // The scan ran before the lock. A recorded file the scan missed
                // but which is there now landed after the scan: this pass knows
                // nothing true about the stem, so it leaves it for the next one.
                if uncertain.contains(stem)
                    || landedAfterScan(existing, scanned: disk[stem], folder: folder) {
                    if existing != nil { summary.unchanged.append(stem) }
                    continue
                }
                let files = disk[stem] ?? DiskStem(stem: stem, jpg: nil, raw: nil)
                let merged = mergedRecord(sessionID: sessionID, stem: stem, files: files,
                                          existing: existing)
                if merged.jpgState == .missing, merged.rawState == .missing {
                    // Nothing on disk and no upload in flight. Only a row a pass
                    // once saw on disk is dropped; a declared upload that has not
                    // sent a byte yet is someone else's to manage.
                    if let existing, existing.jpgState == .complete || existing.rawState == .complete {
                        deletes.append(stem)
                        summary.removed.append(stem)
                    } else if existing != nil {
                        summary.unchanged.append(stem)
                    }
                } else if let existing, existing == merged {
                    summary.unchanged.append(stem)
                } else {
                    upserts.append(merged)
                    if existing == nil {
                        summary.inserted.append(stem)
                    } else {
                        summary.changed.append(stem)
                    }
                }
            }
            return (upserts, deletes)
        }
        summary.session = session
        return summary
    }

    // MARK: - Disk side

    private struct Stamp: Equatable {
        var size: Int64
        var mtimeNS: Int64
    }

    private struct DiskFile: Equatable {
        var name: String
        var stamp: Stamp
    }

    private struct DiskStem: Equatable {
        var stem: String
        var jpg: DiskFile?
        var raw: DiskFile?
    }

    /// The files of one folder, paired exactly the way the app pairs them
    /// (`FilePairs.scan`): same stem, uppercased, JPG subset of the configured
    /// extensions, orphan RAWs kept as RAW-only stems.
    /// Also returns the "uncertain" stems: a chosen file that could not be
    /// inspected (vanished mid-scan, I/O error) or is not a regular file (a
    /// symlink may shadow a real same-stem file in `FilePairs`' pick).
    private static func scanDisk(folder: URL, jpgExtensions: Set<String>,
                                 rawExtensions: Set<String>) throws
        -> (stems: [String: DiskStem], uncertain: Set<String>) {
        let scanned = try FilePairs.scan(folder: folder, jpgExts: jpgExtensions,
                                         rawExts: rawExtensions)
        var byStem: [String: DiskStem] = [:]
        var uncertain = Set<String>()
        func inspect(_ url: URL?, _ stem: String) -> DiskFile? {
            guard let url else { return nil }
            guard let file = diskFile(at: url) else {
                uncertain.insert(stem)
                return nil
            }
            return file
        }
        for pair in scanned.pairs {
            byStem[pair.stem] = DiskStem(stem: pair.stem, jpg: inspect(pair.jpg, pair.stem),
                                         raw: inspect(pair.raw, pair.stem))
        }
        for raw in scanned.orphanRAWs {
            let stem = raw.deletingPathExtension().lastPathComponent.uppercased()
            byStem[stem] = DiskStem(stem: stem, jpg: nil, raw: inspect(raw, stem))
        }
        return (byStem, uncertain)
    }

    /// `(size, mtime_ns)` of a regular file, or nil when it cannot be read or
    /// is not one (a symlink or a folder named `X.JPG` is not a photo file).
    private static func diskFile(at url: URL) -> DiskFile? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        #if canImport(Darwin)
        let isRegular = st.st_mode & UInt16(S_IFMT) == UInt16(S_IFREG)
        let seconds = Int64(st.st_mtimespec.tv_sec)
        let nanos = Int64(st.st_mtimespec.tv_nsec)
        #else
        let isRegular = st.st_mode & UInt32(S_IFMT) == UInt32(S_IFREG)
        let seconds = Int64(st.st_mtim.tv_sec)
        let nanos = Int64(st.st_mtim.tv_nsec)
        #endif
        guard isRegular else { return nil }
        return DiskFile(name: url.lastPathComponent,
                        stamp: Stamp(size: Int64(st.st_size),
                                     mtimeNS: seconds * 1_000_000_000 + nanos))
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        #if canImport(Darwin)
        return st.st_mode & UInt16(S_IFMT) == UInt16(S_IFDIR)
        #else
        return st.st_mode & UInt32(S_IFMT) == UInt32(S_IFDIR)
        #endif
    }

    // MARK: - Whole inbox

    /// Every inbox folder gets its session (a one-time `.photocull.json` import
    /// the first time) and is then reconciled against `photos`. Writes nothing
    /// when disk and database already agree, so this is cheap on every request;
    /// a `finalizing`/`recovering` session owns its files and is left alone.
    ///
    /// Shared by the HTTP host's list (`LibraryCullBackend`) and the Mac's
    /// `LocalLibraryClient`, so both hosts see the same library the same way.
    /// A folder that cannot be opened (a vanished or unreadable entry) is
    /// skipped; any other store failure is reported.
    ///
    /// - Returns: the reconciled session of every folder, in directory order.
    @discardableResult
    public static func syncInbox(store: LibraryStore, config: PCConfig,
                                 inbox: URL? = nil) throws -> [SessionRecord] {
        var sessions: [SessionRecord] = []
        for folder in inboxFolders(inbox: store.inboxURL(inbox)) {
            let name = folder.lastPathComponent
            guard let opened = try? store.openInboxFolder(name, inbox: inbox) else { continue }
            do {
                sessions.append(try reconcile(store: store, sessionID: opened.session.id,
                                              config: config, inbox: inbox).session)
            } catch let error as LibraryStoreError {
                // A `finalizing`/`recovering` session owns its files: leave its
                // rows alone and report the session it is.
                switch error {
                case .sessionNotWritable, .sessionFinalized:
                    sessions.append(opened.session)
                default:
                    throw error
                }
            }
        }
        return sessions
    }

    /// The inbox's child folders, minus dot entries, in directory order. A
    /// missing inbox is an empty library, not an error (docs/REMOTE-CULL.md §6).
    /// Only real directories count (lstat): a symlink in the inbox is never a
    /// session folder, so it cannot lead a scan out of the library.
    public static func inboxFolders(inbox: URL) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: inbox, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { entry in
            guard entry.lastPathComponent.utf8.first != UInt8(ascii: ".") else { return false }
            return isDirectory(entry)
        }
    }

    // MARK: - Merge

    /// True when the row names a file the scan did not see but which exists
    /// now, i.e. it appeared between the scan and the write lock.
    private static func landedAfterScan(_ row: PhotoRecord?, scanned: DiskStem?,
                                        folder: URL) -> Bool {
        guard let row else { return false }
        let recent: [(String?, String?)] = [(row.jpgName, scanned?.jpg?.name),
                                            (row.rawName, scanned?.raw?.name)]
        return recent.contains { name, seen in
            guard let name, name != seen else { return false }
            var st = stat()
            return lstat(folder.appendingPathComponent(name).path, &st) == 0
        }
    }

    /// A slot an upload owns: declared (named) but not complete. Its bytes are
    /// still in staging, so a same-named file in the inbox is an older copy,
    /// not the upload, and the slot is left exactly as the uploader wrote it.
    private static func uploadOwns(name: String?, state: PhotoFileState) -> Bool {
        name != nil && state != .complete
    }

    /// The row the folder describes, built from `existing` so every field the
    /// disk does not own (queue progress of uploaded bytes, untouched caches,
    /// `received` of the file that did not change) survives.
    private static func mergedRecord(sessionID: String, stem: String, files: DiskStem,
                                     existing: PhotoRecord?) -> PhotoRecord {
        var record = existing ?? PhotoRecord(sessionID: sessionID, stem: stem)
        var previewSourceChanged = false

        if uploadOwns(name: record.jpgName, state: record.jpgState) {
            // Leave the upload's slot alone.
        } else if let jpg = files.jpg {
            let changed = record.jpgName != jpg.name
                || record.jpgSize != jpg.stamp.size
                || record.jpgMTimeNS != jpg.stamp.mtimeNS
            if changed { record.jpgSHA256 = nil }   // the old hash described other bytes
            record.jpgName = jpg.name
            record.jpgSize = jpg.stamp.size
            record.jpgMTimeNS = jpg.stamp.mtimeNS
            record.jpgState = .complete
            record.jpgReceived = jpg.stamp.size
            previewSourceChanged = previewSourceChanged || changed
        } else if record.jpgState == .complete {
            // Was on disk, now gone. A `partial`/`missing` slot belongs to an
            // upload still in flight and is left as it is.
            record.jpgName = nil
            record.jpgSize = nil
            record.jpgMTimeNS = nil
            record.jpgSHA256 = nil
            record.jpgState = .missing
            record.jpgReceived = 0
            previewSourceChanged = true
        }

        if uploadOwns(name: record.rawName, state: record.rawState) {
            // Leave the upload's slot alone.
        } else if let raw = files.raw {
            let changed = record.rawName != raw.name
                || record.rawSize != raw.stamp.size
                || record.rawMTimeNS != raw.stamp.mtimeNS
            if changed { record.rawSHA256 = nil }
            record.rawName = raw.name
            record.rawSize = raw.stamp.size
            record.rawMTimeNS = raw.stamp.mtimeNS
            record.rawState = .complete
            record.rawReceived = raw.stamp.size
            previewSourceChanged = previewSourceChanged || changed
        } else if record.rawState == .complete {
            // Was on disk, now gone. A `partial`/`missing` slot belongs to an
            // upload still in flight and is left as it is.
            record.rawName = nil
            record.rawSize = nil
            record.rawMTimeNS = nil
            record.rawSHA256 = nil
            record.rawState = .missing
            record.rawReceived = 0
            previewSourceChanged = true
        }

        // The preview and the EXIF summary describe the bytes of the stem's
        // source file (the JPG, or the RAW's embedded JPEG when there is none),
        // so either member changing invalidates them. They are regenerated on
        // demand, which is why dropping them is always safe.
        if previewSourceChanged {
            record.previewETag = nil
            record.exifJSON = nil
        }
        return record
    }

}
