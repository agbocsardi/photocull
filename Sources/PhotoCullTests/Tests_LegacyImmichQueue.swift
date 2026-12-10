import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import PhotoCullCore
import PhotoCullHost

// Covers the retired file queue's leftovers (docs/HOME-SERVER.md §10):
//
//   * `LegacyImmichQueue.records` reads `<root>/.photocull-immich/{pending,failed}/`
//     without following a symlink or inventing a record;
//   * `warnAboutRecords` reports each date once, naming the folder and the exact
//     re-queue command;
//   * `requeueArchiveDate` enqueues an archived date's JPGs/RAWs as ordinary
//     pending rows, idempotently.
//
// Every root is a throwaway directory under the harness temp root: nothing here
// names a real library path, and nothing outside /tmp is written.

private func tempLibrary(_ tag: String) throws -> (root: URL, cfg: PCConfig) {
    let root = try makeTempDir("legacy-immich-\(tag)")
    for folder in ["inbox", "archive"] {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(folder),
                                                withIntermediateDirectories: true)
    }
    let cfg = PCConfig(paths: PathsConfig(inbox: root.appendingPathComponent("inbox").path,
                                          archive: root.appendingPathComponent("archive").path,
                                          dump: root.appendingPathComponent("dump").path),
                       files: PCConfig.defaultConfig().files)
    return (root, cfg)
}

private func writeFile(_ url: URL, _ bytes: Data) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try bytes.write(to: url)
}

private func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

func suiteLegacyImmichQueue() throws {
    // MARK: - leftover records are reported, never imported

    do {
        let (root, cfg) = try tempLibrary("records")
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent(".photocull-immich")
        try writeFile(legacy.appendingPathComponent("pending/2026-01-01"), Data([1]))
        try writeFile(legacy.appendingPathComponent("pending/not-a-date"), Data([1]))
        try writeFile(legacy.appendingPathComponent("failed/2026-01-02"), Data([1]))
        // A symlinked record and a subfolder are not records.
        try FileManager.default.createSymbolicLink(
            at: legacy.appendingPathComponent("pending/2026-01-03"), withDestinationURL: root)
        try FileManager.default.createDirectory(
            at: legacy.appendingPathComponent("pending/2026-01-04"), withIntermediateDirectories: true)

        let left = LegacyImmichQueue.records(root: root)
        checkEqual(left.pending, ["2026-01-01"], "only date records are pending")
        checkEqual(left.failed, ["2026-01-02"], "only date records are failed")
        check(!left.isEmpty, "leftover records are reported as present")

        var warnings: [String] = []
        LegacyImmichQueue.warnAboutRecords(cfg: cfg, mode: .dev, log: { warnings.append($0) })
        checkEqual(warnings.count, 2, "one warning per leftover date")
        var realWarnings: [String] = []
        LegacyImmichQueue.warnAboutRecords(cfg: cfg, mode: .real, log: { realWarnings.append($0) })
        check(realWarnings.allSatisfy { $0.contains("--real --data-root") },
              "a REAL host's warning names the REAL library")
        check(warnings.contains {
            $0.contains(".photocull-immich/pending/2026-01-01")
                && $0.contains("--immich-requeue-archive-date 2026-01-01")
        }, "the warning names the folder and the exact re-queue step")
        check(warnings.contains { $0.contains(".photocull-immich/failed/2026-01-02") },
              "a dropped date is reported from failed/")
        check(!exists(LibraryStore.databasePath(root: root)),
              "reporting the records creates no database")
    }

    // MARK: - re-queuing one archived date

    do {
        let (root, cfg) = try tempLibrary("requeue")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = "2026-02-03"
        let archive = root.appendingPathComponent("archive").appendingPathComponent(date)
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        for name in ["DSCF0001.JPG", "DSCF0001.RAF"] {
            try writeFile(archive.appendingPathComponent(name), Data([1, 2, 3]))
            try FileManager.default.setAttributes([.modificationDate: stamp],
                                                  ofItemAtPath: archive.appendingPathComponent(name).path)
        }
        try writeFile(archive.appendingPathComponent(".DS_Store"), Data([0]))
        try writeFile(archive.appendingPathComponent("notes.txt"), Data([0]))
        try FileManager.default.createDirectory(at: archive.appendingPathComponent("nested"),
                                                withIntermediateDirectories: true)
        try writeFile(archive.appendingPathComponent("nested/DSCF0009.JPG"), Data([0]))

        let inserted = try LegacyImmichQueue.requeueArchiveDate(cfg: cfg, date: date)
        checkEqual(inserted, 2, "the JPG and the RAW of the date are queued")
        let store = try LibraryStore(root: root)
        let rows = try store.immichQueue(sessionID: "legacy-\(date)")
        checkEqual(rows.count, 2, "two rows carry the synthetic session id")
        checkEqual(rows.map { $0.status }, [.pending, .pending], "both rows are pending work")
        checkEqual(rows.map(\.stem), ["DSCF0001", "DSCF0001"], "the asset id is the uppercased stem")
        checkEqual(rows.map(\.kind), [.jpg, .raw], "the JPG and the RAW are separate rows")
        checkEqual(rows.first { $0.kind == .jpg }?.archivePath, "DSCF0001.JPG",
                   "the archive path is relative to archive/<date>/")
        checkEqual(rows.first { $0.kind == .raw }?.archivePath, "DSCF0001.RAF",
                   "the RAW's path too")
        checkEqual(rows.first { $0.kind == .jpg }?.captureMTime, 1_800_000_000_000,
                   "the capture time is the file's mtime")
        checkEqual(rows.first { $0.kind == .jpg }?.date, date, "the row's date is the archive folder")

        // Idempotent: the queue's own key stops a second run from duplicating
        // work, and nothing already settled is woken up again.
        let again = try LegacyImmichQueue.requeueArchiveDate(cfg: cfg, date: date)
        checkEqual(again, 0, "re-running the repair queues nothing new")
        checkEqual(try store.immichQueue(sessionID: "legacy-\(date)").count, 2,
                   "the queue still holds exactly two rows")
        store.close()

        // Two files of one stem and kind can't both be queued: refused whole.
        let twin = root.appendingPathComponent("archive").appendingPathComponent("2026-02-05")
        try writeFile(twin.appendingPathComponent("IMG.JPG"), Data([1]))
        try writeFile(twin.appendingPathComponent("IMG.JPEG"), Data([2]))
        do {
            _ = try LegacyImmichQueue.requeueArchiveDate(cfg: cfg, date: "2026-02-05")
            check(false, "a date with two JPGs of one stem is refused")
        } catch let error as LegacyImmichQueue.RequeueError {
            check("\(error)".contains("IMG.JPEG") && "\(error)".contains("IMG.JPG"),
                  "the refusal names both files")
        }

        do {
            _ = try LegacyImmichQueue.requeueArchiveDate(cfg: cfg, date: "2026-02-04")
            check(false, "a date with no archive folder is refused")
        } catch let error as LegacyImmichQueue.RequeueError {
            check("\(error)".contains("no archive folder"),
                  "a date with no archive folder is refused")
        }
        do {
            _ = try LegacyImmichQueue.requeueArchiveDate(cfg: cfg, date: "03/02/2026")
            check(false, "a malformed date is refused")
        } catch let error as LegacyImmichQueue.RequeueError {
            check("\(error)".contains("YYYY-MM-DD"), "a malformed date is refused")
        }
    }
}
