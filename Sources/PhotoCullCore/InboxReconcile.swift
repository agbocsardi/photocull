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
// A stem whose files are byte-for-byte where they were causes no write at all,
// so it costs no `rev` bump and cannot clobber a concurrent uploader's row. All
// writes go through `LibraryStore.upsertPhoto`/`deletePhoto`, each of which is
// its own `BEGIN IMMEDIATE` transaction that re-reads the row, re-checks the
// session is still `open` and skips an identical row; two connections
// reconciling the same folder at once therefore converge instead of racing.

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
        store.rootURL.appendingPathComponent("inbox", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
    }

    /// Reconciles the folder of an existing session, using the extension sets of
    /// the running configuration (read from memory; no config file is touched).
    @discardableResult
    public static func reconcile(store: LibraryStore, sessionID: String,
                                 config: PCConfig) throws -> InboxReconcileSummary {
        let session = try store.requireWritable(sessionID: sessionID)
        return try reconcile(store: store, sessionID: sessionID,
                             folder: inboxFolder(store: store, folderName: session.folderName),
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

        let disk = try scanDisk(folder: folder, jpgExtensions: jpgExtensions,
                                rawExtensions: rawExtensions)
        var rows: [String: PhotoRecord] = [:]
        for row in try store.photos(sessionID: sessionID) { rows[row.stem] = row }

        var summary = InboxReconcileSummary(session: current)
        for stem in disk.keys.sorted() {
            guard let files = disk[stem] else { continue }
            let existing = rows[stem]
            let merged = mergedRecord(sessionID: sessionID, stem: stem, files: files,
                                      existing: existing)
            if let existing, existing == merged {
                summary.unchanged.append(stem)
                continue
            }
            _ = try store.upsertPhoto(merged)
            if existing == nil {
                summary.inserted.append(stem)
            } else {
                summary.changed.append(stem)
            }
        }

        for stem in rows.keys.sorted() where disk[stem] == nil {
            guard let row = rows[stem], wasOnDisk(row) else { continue }
            _ = try store.deletePhoto(sessionID: sessionID, stem: stem)
            summary.removed.append(stem)
        }

        // Re-read: a concurrent writer may have bumped rev further.
        summary.session = try store.session(id: sessionID) ?? summary.session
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
    private static func scanDisk(folder: URL, jpgExtensions: Set<String>,
                                 rawExtensions: Set<String>) throws -> [String: DiskStem] {
        let scanned = try FilePairs.scan(folder: folder, jpgExts: jpgExtensions,
                                         rawExts: rawExtensions)
        var byStem: [String: DiskStem] = [:]
        for pair in scanned.pairs {
            let entry = DiskStem(stem: pair.stem, jpg: diskFile(at: pair.jpg),
                                 raw: pair.raw.flatMap { diskFile(at: $0) })
            if entry.jpg != nil || entry.raw != nil { byStem[pair.stem] = entry }
        }
        for raw in scanned.orphanRAWs {
            let stem = raw.deletingPathExtension().lastPathComponent.uppercased()
            guard byStem[stem] == nil, let file = diskFile(at: raw) else { continue }
            byStem[stem] = DiskStem(stem: stem, jpg: nil, raw: file)
        }
        return byStem
    }

    /// `(size, mtime_ns)` of a regular file, or nil when `url` is not one (a
    /// symlink or a folder named `X.JPG` is not a photo file).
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

    // MARK: - Merge

    /// The row the folder describes, built from `existing` so every field the
    /// disk does not own (queue progress of uploaded bytes, untouched caches,
    /// `received` of the file that did not change) survives.
    private static func mergedRecord(sessionID: String, stem: String, files: DiskStem,
                                     existing: PhotoRecord?) -> PhotoRecord {
        var record = existing ?? PhotoRecord(sessionID: sessionID, stem: stem)
        var previewSourceChanged = false

        if let jpg = files.jpg {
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
        } else {
            let changed = record.jpgName != nil || record.jpgState != .missing
                || record.jpgReceived != 0
            record.jpgName = nil
            record.jpgSize = nil
            record.jpgMTimeNS = nil
            record.jpgSHA256 = nil
            record.jpgState = .missing
            record.jpgReceived = 0
            previewSourceChanged = previewSourceChanged || changed
        }

        if let raw = files.raw {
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
        } else {
            let changed = record.rawName != nil || record.rawState != .missing
                || record.rawReceived != 0
            record.rawName = nil
            record.rawSize = nil
            record.rawMTimeNS = nil
            record.rawSHA256 = nil
            record.rawState = .missing
            record.rawReceived = 0
            previewSourceChanged = previewSourceChanged || changed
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

    /// A row is disk-derived once a pass has seen one of its files complete.
    /// A row that is only declared (both members `missing`/`partial`, i.e. an
    /// upload still in staging) is left alone: deleting it would lose the
    /// manifest of an upload that has not reached `inbox/` yet.
    private static func wasOnDisk(_ record: PhotoRecord) -> Bool {
        record.jpgState == .complete || record.rawState == .complete
    }
}
