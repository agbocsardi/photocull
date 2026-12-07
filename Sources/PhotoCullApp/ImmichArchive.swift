import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(PhotoCullImmich)
import PhotoCullImmich
#endif

// ImmichArchive.swift — the Mac-side "send this finalized session's keepers to
// Immich" pass (docs/REMOTE-CULL.md §10).
//
// Foundation and libc only on purpose: no UI, no Keychain, no LibraryMode
// global and no reference to ImmichClient. The app supplies the mode, the
// archive folder and the upload call; a throwaway harness can compile this
// file with PhotoCullImmich's sources and drive the same scan, safety gate,
// upload loop and retry list.
//
// Nothing here deletes or moves a file: Finalize owns the archive, this reads it.

/// The parts of the post-Finalize Immich hand-off that decide *what* may be
/// sent and *how* the session is tracked, independent of the app shell.
enum ImmichArchive {
    /// Mirrors `LibraryMode.current`, kept separate so this file needs no Core
    /// import. `real` is the installed app; `dev` and `fixture` are throwaway.
    enum Mode: Sendable, Equatable {
        case real, dev, fixture
    }

    /// Why a mode may not upload to an origin. Fixture never uploads; any other
    /// non-REAL build may only reach a loopback server, so development runs
    /// cannot push the owner's test photos into a real Immich.
    enum Refusal: Error, Equatable, CustomStringConvertible, Sendable {
        case fixture
        case notLoopback(host: String)

        var description: String {
            switch self {
            case .fixture:
                return "Immich uploads are unavailable in disposable fixture mode."
            case .notLoopback(let host):
                return "In a development build, Immich must run on this Mac: "
                    + "\(host) is not a loopback address. Use 127.0.0.1, ::1 or localhost."
            }
        }
    }

    /// One original and the timestamps Immich stores for it.
    struct Item: Sendable, Equatable {
        /// JPG or RAW, still in the archive folder — or, for an edited keeper,
        /// the render in the edits cache that takes that keeper's JPG place.
        var file: URL
        var deviceAssetId: String
        var createdAt: Date
        var modifiedAt: Date
        /// The name Immich stores the asset under; nil keeps `file`'s own name.
        /// An edited keeper is sent under its original JPG's name, so it is
        /// that photo's JPG in Immich rather than a second copy beside it.
        var filename: String? = nil
        /// The archived original an edited keeper replaces. When the render
        /// cannot be uploaded, this file goes up instead, so a photo is never
        /// left without its JPG in Immich.
        var fallback: URL? = nil
    }

    // MARK: - Addressing

    /// The server address typed in Settings: an http(s) origin without
    /// credentials, query, fragment or path. A trailing `/api` is accepted and
    /// dropped, the same normalization `ImmichClient` applies.
    static func origin(_ raw: String) -> URL? {
        #if canImport(PhotoCullImmich)
        return ImmichOrigin.parse(raw)
        #else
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
        #endif
    }

    static func isLoopback(_ host: String?) -> Bool {
        #if canImport(PhotoCullImmich)
        return ImmichOrigin.isLoopback(host)
        #else
        guard let host else { return false }
        return ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host.lowercased())
        #endif
    }

    /// The upload gate for one mode. REAL has no host restriction (the owner's
    /// server may be anywhere); DEV allows loopback only; fixture never uploads.
    static func refusal(origin: URL, mode: Mode) -> Refusal? {
        switch mode {
        case .fixture: return .fixture
        case .real: return nil
        case .dev:
            return isLoopback(origin.host)
                ? nil
                : .notLoopback(host: origin.host ?? "that address")
        }
    }

    // MARK: - What to send

    /// The originals in one finalized `<archive>/<date>` folder: every JPG and
    /// RAW, each an asset of its own. Only the archived originals are read —
    /// Finalize's rendered copies live in the exports folder, never here.
    /// Dotfiles and subdirectories are skipped like every other scan. The
    /// rendered edits are in the separate cache and added by
    /// `items(in:edits:...)`.
    static func files(in folder: URL, jpgExts: Set<String>, rawExts: Set<String>) throws -> [URL] {
        let entries = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey])
        let originals = entries.filter { url in
            let name = url.lastPathComponent
            guard name.utf8.first != UInt8(ascii: ".") else { return false }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard !isDirectory else { return false }
            let ext = url.pathExtension.uppercased()
            return jpgExts.contains(ext) || rawExts.contains(ext)
        }
        // By stem, then a capture's JPG before its RAW, then the name: the order
        // docs/REMOTE-CULL.md §10 promises and what a per-capture stack will want
        // once the hand-off creates one.
        return originals.sorted { left, right in
            let leftStem = Array(left.deletingPathExtension().lastPathComponent.utf8)
            let rightStem = Array(right.deletingPathExtension().lastPathComponent.utf8)
            guard leftStem == rightStem else { return leftStem.lexicographicallyPrecedes(rightStem) }
            let leftIsJPG = jpgExts.contains(left.pathExtension.uppercased())
            let rightIsJPG = jpgExts.contains(right.pathExtension.uppercased())
            guard leftIsJPG == rightIsJPG else { return leftIsJPG }
            return Array(left.lastPathComponent.utf8)
                .lexicographicallyPrecedes(Array(right.lastPathComponent.utf8))
        }
    }

    /// Attach Immich's timestamps to each file. `captureDate` supplies EXIF when
    /// the app has it; the modification date is the fallback for both.
    /// `deviceAssetId` is PhotoCull's stable id (the stem); Immich v3 dedupes by
    /// checksum and ignores it, so it only makes retries legible.
    static func items(files: [URL], captureDate: (URL) -> Date?) -> [Item] {
        files.map { item(for: $0, captureDate: captureDate) }
    }

    private static func item(for file: URL, captureDate: (URL) -> Date?) -> Item {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let modified = (attributes?[.modificationDate] as? Date) ?? Date()
        return Item(file: file,
                    deviceAssetId: file.deletingPathExtension().lastPathComponent.uppercased(),
                    createdAt: captureDate(file) ?? modified,
                    modifiedAt: modified)
    }

    /// The session's archived originals plus its rendered edits.
    ///
    /// An edited keeper's render is `<edits>/<STEM>-edit.jpg`. It is sent in the
    /// place of that keeper's archived JPG and under the JPG's own name (§10),
    /// so the photo reaches Immich as exactly two assets — the edited JPG and the
    /// RAW. A keeper with a RAW is archived as that same render (`CORE-SPEC.md`
    /// §7), so its archived JPG is already the edit; a JPG-only keeper's archive
    /// keeps the original JPG, which this render replaces at upload. Its
    /// `deviceAssetId` is the photo's stem like the original's, `fileCreatedAt`
    /// the capture's date (the JPG original's EXIF date, else its modification
    /// time) and `fileModifiedAt` the render's own modification time, which
    /// records when PhotoCull made it. The archived JPG is the item's `fallback`,
    /// so a render that cannot be uploaded is replaced by it instead of skipped.
    /// A stem without an archived JPG (RAW only) has no JPG place to take and is
    /// uploaded as today.
    static func items(in folder: URL, edits: URL?, jpgExts: Set<String>, rawExts: Set<String>,
                      captureDate: (URL) -> Date?) throws -> [Item] {
        let originals = try files(in: folder, jpgExts: jpgExts, rawExts: rawExts)
        let editByStem = try edits.map { try editFiles(in: $0) } ?? [:]
        var groups: [(stem: String, items: [Item])] = []
        for item in items(files: originals, captureDate: captureDate) {
            let stem = item.file.deletingPathExtension().lastPathComponent.uppercased()
            if var last = groups.last, last.stem == stem {
                last.items.append(item)
                groups[groups.count - 1] = last
            } else {
                groups.append((stem, [item]))
            }
        }
        var result: [Item] = []
        for group in groups {
            guard let edit = editByStem[group.stem],
                  let index = group.items.firstIndex(where: {
                      jpgExts.contains($0.file.pathExtension.uppercased())
                  }) else {
                result.append(contentsOf: group.items)
                continue
            }
            var items = group.items
            let original = items[index]
            let attributes = try? FileManager.default.attributesOfItem(atPath: edit.path)
            let rendered = (attributes?[.modificationDate] as? Date) ?? Date()
            items[index] = Item(file: edit,
                                deviceAssetId: group.stem,
                                createdAt: original.createdAt,
                                modifiedAt: rendered,
                                filename: original.file.lastPathComponent,
                                fallback: original.file)
            result.append(contentsOf: items)
        }
        return result
    }

    /// `item`'s archived original as its own asset: its own name, the same
    /// capture date and photo id. `nil` when the item is not an edited keeper.
    /// Used when the render cannot be uploaded — missing, unreadable or refused
    /// for good — so the photo still reaches Immich as its original JPG.
    static func original(for item: Item) -> Item? {
        guard let file = item.fallback else { return nil }
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let modified = (attributes?[.modificationDate] as? Date) ?? item.modifiedAt
        return Item(file: file,
                    deviceAssetId: item.deviceAssetId,
                    createdAt: item.createdAt,
                    modifiedAt: modified)
    }

    /// `<STEM>-edit.jpg` files in the render cache, keyed by uppercased stem.
    /// A missing folder is an empty map: a retried date whose renders are gone
    /// uploads only its originals.
    private static func editFiles(in folder: URL) throws -> [String: URL] {
        var st = stat()
        guard lstat(folder.path, &st) == 0 else {
            if errno == ENOENT { return [:] }
            throw posix("inspect Immich edit cache")
        }
        guard st.st_mode & S_IFMT == S_IFDIR else { return [:] }
        let entries = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey])
        var result: [String: URL] = [:]
        for url in entries.sorted(by: { $0.lastPathComponent.utf8.lexicographicallyPrecedes($1.lastPathComponent.utf8) }) {
            let name = url.lastPathComponent
            guard name.utf8.first != UInt8(ascii: ".") else { continue }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard !isDirectory, url.pathExtension.lowercased() == "jpg" else { continue }
            let base = url.deletingPathExtension().lastPathComponent
            guard base.utf8.count > 5, base.lowercased().hasSuffix("-edit") else { continue }
            let stem = String(base.dropLast(5)).uppercased()
            guard !stem.isEmpty else { continue }
            result[stem] = url
        }
        return result
    }

    private static func posix(_ action: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "\(action): \(String(cString: strerror(errno)))"])
    }

    // MARK: - Failures

    /// Why a session's upload failed, reduced to what decides its fate.
    enum FailureKind: Sendable, Equatable {
        /// The archive folder or one of its files could not be read or scanned.
        case localFile
        /// Immich answered with this status.
        case http(Int)
        /// No answer at all: DNS, connection or timeout.
        case transport
        /// An answer that was not the JSON the contract expects.
        case unexpected
    }

    /// Whether a failed session can never succeed by being retried.
    ///
    /// A missing or unreadable archive copy, and a rejection that will not change
    /// (4xx other than 401, 403, 408 and 429 — those mean the key is wrong, the
    /// key is forbidden, or the server is busy, which the owner can fix), are
    /// terminal: the date leaves the retry list with a note instead of blocking
    /// every later session forever. Transport errors, 5xx and those four codes
    /// keep today's behaviour — stop the pass, keep the date queued.
    static func isTerminal(_ kind: FailureKind) -> Bool {
        switch kind {
        case .localFile:
            return true
        case .transport, .unexpected:
            return false
        case .http(let status):
            #if canImport(PhotoCullImmich)
            return ImmichFailure.isTerminal(status: status)
            #else
            guard (400..<500).contains(status) else { return false }
            return ![401, 403, 408, 429].contains(status)
            #endif
        }
    }

    /// Whether a failure of `kind` on `file` can never succeed by retrying.
    ///
    /// The client reports both a source it cannot read and a spool it cannot
    /// write (a full disk, a vanished temp folder) as one local-file failure, so
    /// for a specific file that kind is terminal only while the file itself can
    /// never be read. A spool problem on a readable render is worth another
    /// pass: it must not turn "the write failed" into "the edited frame is gone".
    static func isTerminal(_ kind: FailureKind, for file: URL) -> Bool {
        if case .localFile = kind { return isPermanentlyUnreadable(file) }
        return isTerminal(kind)
    }

    /// A source the pass could read but could not send because the local write
    /// failed — a full disk, a vanished spool folder, a descriptor table with no
    /// room — or because it could not be opened just now. The client reports
    /// that and an unreadable source as one local-file failure, so `ImmichUploads`
    /// re-checks the source and re-wraps only this case: the date stays queued
    /// instead of being dropped for good (L1).
    struct RetryableLocalFailure: Error, LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// Whether `file` can never be read, however often the pass runs: it is gone
    /// (`ENOENT`), a symlink loop (`ELOOP`), not under a directory (`ENOTDIR`),
    /// or the entry is not a regular file. Any other open failure (`EMFILE`,
    /// `EIO`, `EACCES`) may clear, so it is not this. Opened `O_NOFOLLOW` like the
    /// server hand-off's probe before an upload: a planted symlink is refused.
    static func isPermanentlyUnreadable(_ file: URL) -> Bool {
        #if canImport(PhotoCullImmich)
        return ImmichSourceProbe.inspect(file) == .permanent
        #else
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            switch errno {
            case ENOENT, ELOOP, ENOTDIR: return true
            default: return false
            }
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return false }
        return info.st_mode & S_IFMT != S_IFREG
        #endif
    }

    // MARK: - Upload

    /// Sends the items one at a time through `send`, reporting how many of how
    /// many are done. Sequential per session keeps the retry unit a session; the
    /// shared client's own cap still bounds anything running alongside.
    ///
    /// Stops at the first failure: the session stays queued and Immich's
    /// checksum dedupe makes re-sending the finished files cheap. Cancelling the
    /// calling task aborts at the next file and never reports success.
    static func upload(_ items: [Item],
                       send: (Item) async throws -> Void,
                       progress: @Sendable (Int, Int) async -> Void) async throws {
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            try await send(item)
            await progress(index + 1, items.count)
        }
    }
}

/// Session dates whose Immich upload did not finish. There is deliberately no
/// per-file ledger: Immich's checksum dedupe makes re-sending a finished file a
/// cheap `duplicate`, so a session is retried as a whole until it completes.
///
/// The store is passed in (the app gives its mode-scoped `AppDefaults.store`),
/// so a harness never reaches the owner's preferences.
struct ImmichRetryList {
    static let key = "PhotoCull.immich.pendingDates"

    private let defaults: UserDefaults

    init(defaults: UserDefaults) { self.defaults = defaults }

    /// Queued session dates, oldest first, de-duplicated.
    var dates: [String] {
        // Filtered on read, not only on write: a preference damaged by hand or by
        // an older build must never become a path component either.
        let stored = defaults.stringArray(forKey: Self.key) ?? []
        return Array(Set(stored.filter(Self.plausible))).sorted()
    }

    var isEmpty: Bool { dates.isEmpty }

    func add(_ date: String) {
        guard Self.plausible(date) else { return }
        save(dates + [date])
    }

    func remove(_ date: String) {
        save(dates.filter { $0 != date })
    }

    func clear() {
        defaults.removeObject(forKey: Self.key)
    }

    private func save(_ dates: [String]) {
        let unique = Array(Set(dates)).sorted()
        if unique.isEmpty { defaults.removeObject(forKey: Self.key) }
        else { defaults.set(unique, forKey: Self.key) }
    }

    /// A session folder name as Ingest writes it: `YYYY-MM-DD` or `undated`.
    /// Keeps a damaged preference from ever becoming a path component.
    static func plausible(_ date: String) -> Bool {
        if date == "undated" { return true }
        let bytes = Array(date.utf8)
        guard bytes.count == 10 else { return false }
        for (index, byte) in bytes.enumerated() {
            if index == 4 || index == 7 {
                guard byte == UInt8(ascii: "-") else { return false }
            } else {
                guard (48...57).contains(byte) else { return false }
            }
        }
        return true
    }
}
