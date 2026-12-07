import Foundation
import PhotoCullCore

// ImmichUpload.swift — Settings state, Keychain scoping and the post-Finalize
// hand-off for owners who finalize on the Mac (docs/REMOTE-CULL.md §10).
//
// The pass itself lives in ImmichArchive.swift; this file only supplies the
// mode-scoped Keychain and preferences, the one shared `ImmichClient` (injected
// by the entry point, like ServerSync's pass), the status line and the retry
// list. How a failure is worded and whether it is worth retrying lives in
// ImmichReport.swift. Everything is scoped by `LibraryMode`: dev runs use the
// dev Keychain service and the dev preferences suite, fixture runs persist
// nothing and never upload, and only the installed app may reach a non-loopback
// Immich.
//
// A home-server owner has the server's Finalize as the intended single owner of
// the Immich hand-off, so the Mac's section is disabled and the upload path
// refuses while Server sync is configured: `photocull-serve` uploads its own
// finalized sessions through its durable Immich hand-off (§9).

/// What the app entry point supplies: one client per saved server, created
/// outside this file so the check builds and the app shell need not link the
/// Immich module.
struct ImmichSender: Sendable {
    let ping: @Sendable () async throws -> Bool
    let upload: @Sendable (ImmichArchive.Item) async throws -> Void

    typealias Factory = (URL, String) -> ImmichSender?
}

@MainActor
final class ImmichUploads: ObservableObject {
    static let shared = ImmichUploads()
    private static let urlKey = "PhotoCull.immich.serverURL"

    /// Keychain service for this library mode. Fixture runs never persist, so
    /// their service is nil and nothing can be saved or read back.
    private static var service: String? {
        switch LibraryMode.current {
        case .real: return "local.photocull.immich.real"
        case .dev: return "local.photocull.immich.dev"
        case .fixture: return nil
        }
    }

    @Published private(set) var server = ""
    @Published private(set) var configured = false
    /// What the upload is doing: "Not configured", progress, the last result or
    /// the error that left a session queued for retry.
    @Published private(set) var status = "Not configured"
    @Published private(set) var busy = false
    /// Session dates whose upload did not finish, retried whole.
    @Published private(set) var pending: [String] = []
    /// The date the running pass is on, listed apart from `pending` so the
    /// section never calls the session it is uploading "waiting to retry".
    @Published private(set) var uploading: String?
    /// Sessions the pass dropped because retrying cannot help, each a short
    /// "date — reason" note. Kept until the app quits or Immich is disconnected:
    /// they are the owner's only signal that a finalized session never reached
    /// Immich (its archive copy is untouched).
    @Published private(set) var dropped: [String] = []
    /// Result of "Test connection", kept apart from the upload status.
    @Published private(set) var testNote: String?

    /// What a disabled-by-the-server pass or save reports: with Server sync
    /// configured, the home server's Finalize owns the Immich hand-off.
    private static let serverOwnedStatus =
        "Your home server sends keepers to Immich after its own Finalize; "
        + "Mac uploads are off while Server sync is configured."

    private var cfg: PCConfig?
    private var makeSender: ImmichSender.Factory?
    private var sender: ImmichSender?
    private var origin: URL?
    /// The saved key, held only to scrub it out of any text shown to the owner.
    private var secret = ""
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0
    private let retries = ImmichRetryList(defaults: AppDefaults.store)

    private init() {}

    // MARK: - Wiring

    /// The app's current config and the first read of the persisted settings.
    /// Called once at launch, after ServerSync has read its own configuration,
    /// so an already-configured home server is known before any retry runs.
    func install(cfg: PCConfig, makeSender: @escaping ImmichSender.Factory) {
        self.cfg = cfg
        self.makeSender = makeSender
        server = AppDefaults.store.string(forKey: Self.urlKey) ?? ""
        let key = Self.service.flatMap { RemoteTokenStore.readKeychain(service: $0) } ?? ""
        sender = nil
        origin = nil
        secret = key
        if Self.service != nil, !key.isEmpty, let saved = ImmichArchive.origin(server),
           ImmichArchive.refusal(origin: saved, mode: mode) == nil,
           let built = makeSender(saved, key) {
            sender = built
            origin = saved
        }
        configured = sender != nil
        if !configured, !server.isEmpty {
            status = key.isEmpty ? "Enter the Immich API key again." : "Enter the Immich server address again."
        }
        pending = retries.dates
        retryPending()
    }

    func updateConfig(_ cfg: PCConfig) {
        self.cfg = cfg
    }

    func stop() {
        generation &+= 1
        task?.cancel()
        task = nil
        busy = false
        uploading = nil
    }

    /// The server's Finalize owns the Immich hand-off once Server sync is on.
    var ownedByServer: Bool { ServerSync.shared.configured }

    private var mode: ImmichArchive.Mode {
        switch LibraryMode.current {
        case .real: return .real
        case .dev: return .dev
        case .fixture: return .fixture
        }
    }

    // MARK: - Settings

    /// Validates, gate-checks and stores the address and API key. The key goes
    /// to the mode-scoped Keychain, never to config.toml or the preferences.
    @discardableResult
    func save(server rawServer: String, apiKey rawKey: String) -> Bool {
        guard let service = Self.service else { return false }
        guard !ownedByServer else {
            status = Self.serverOwnedStatus
            return false
        }
        guard !busy else { return false }
        guard let origin = ImmichArchive.origin(rawServer) else {
            status = "Enter the Immich server address, e.g. http://127.0.0.1:2283."
            return false
        }
        if let refusal = ImmichArchive.refusal(origin: origin, mode: mode) {
            status = refusal.description
            return false
        }
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            status = "Enter an Immich API key."
            return false
        }
        guard let newSender = makeSender?(origin, key) else {
            status = "That Immich address cannot be used."
            return false
        }
        guard RemoteTokenStore.writeKeychain(key, service: service) else {
            status = "Could not save the Immich API key to your Keychain."
            return false
        }
        AppDefaults.store.set(origin.absoluteString, forKey: Self.urlKey)
        server = origin.absoluteString
        sender = newSender
        self.origin = origin
        secret = key
        configured = true
        testNote = nil
        status = "Ready"
        pending = retries.dates
        retryPending()
        return true
    }

    func disconnect() {
        guard let service = Self.service else { return }
        generation &+= 1
        task?.cancel()
        task = nil
        busy = false
        // Renders are PhotoCull's own derived data; disconnecting drops them.
        // Archive, dump, inbox and trash are never touched.
        if let cfg { try? ImmichEdits.removeAll(cfg: cfg) }
        AppDefaults.store.removeObject(forKey: Self.urlKey)
        let removed = RemoteTokenStore.deleteKeychain(service: service)
        retries.clear()
        server = ""
        sender = nil
        origin = nil
        secret = ""
        configured = false
        pending = []
        uploading = nil
        dropped = []
        testNote = nil
        status = removed
            ? "Not configured"
            : "Disconnected; could not remove the Immich API key from your Keychain."
    }

    /// `GET /api/server/ping` against the address in the field (or the saved
    /// one). Ping needs no credentials in Immich, so it proves the server is
    /// reachable, not that the key is valid; a wrong key surfaces on upload.
    func testConnection(_ rawServer: String) async {
        guard Self.service != nil else {
            testNote = ImmichArchive.Refusal.fixture.description
            return
        }
        let text = rawServer.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = text.isEmpty ? server : text
        guard let origin = ImmichArchive.origin(address) else {
            testNote = "Enter the Immich server address, e.g. http://127.0.0.1:2283."
            return
        }
        if let refusal = ImmichArchive.refusal(origin: origin, mode: mode) {
            testNote = refusal.description
            return
        }
        guard let probe = makeSender?(origin, "") else {
            testNote = "That Immich address cannot be used."
            return
        }
        testNote = "Checking \(origin.absoluteString)…"
        do {
            let alive = try await probe.ping()
            testNote = alive
                ? "Immich answered at \(origin.absoluteString). Uploading still needs a valid API key."
                : "That address answered, but not like an Immich server."
        } catch {
            testNote = ImmichReport.text(for: error, secret: secret)
        }
    }

    // MARK: - Rendered edits

    /// What a render pass did, for the main window's Finalize toast. `failed`
    /// keeps the original upload alive: the original still uploads without it.
    struct EditRenderSummary: Sendable, Equatable {
        var rendered = 0
        var failed = 0
        /// The renders made, so `attachEdits` can name them on the archive
        /// names Finalize chose. Empty when nothing needed rendering.
        var jobs: [ImmichEdits.Job] = []
    }

    /// Renders the edited keepers of sessions that are about to be finalized,
    /// while their inbox sidecar still exists. Called before `Finalize.runMulti`
    /// from `AppState.confirmFinalize`; a no-op unless this mode may and will
    /// upload. A failed render is only shown: the original still uploads and
    /// Finalize never sees an error from here.
    ///
    /// `progress` receives the same text as `status`, so the main window's
    /// Finalize toast shows this pass instead of an unexplained wait.
    func prepareEdits(dates: [String], cfg: PCConfig,
                      progress: (@MainActor (String) -> Void)? = nil) async -> EditRenderSummary {
        self.cfg = cfg
        var summary = EditRenderSummary()
        guard mode != .fixture, configured, sender != nil, let origin else { return summary }
        guard ImmichArchive.refusal(origin: origin, mode: mode) == nil else { return summary }
        guard !ownedByServer else { return summary }
        let gen = generation
        func report(_ text: String) {
            status = text
            progress?(text)
        }
        for date in dates {
            guard gen == generation, !Task.isCancelled else { return summary }
            do {
                let planned = try await Self.planEdits(cfg: cfg, date: date)
                // A date still queued for an Immich retry keeps its renders: the
                // retry may run at any moment, and they describe the session it
                // is uploading. Every other date is a fresh run, so an older
                // run's renders (or none at all) must not be uploaded as current.
                let queued = retries.dates.contains(date)
                if !queued, planned.isEmpty {
                    await Self.removeEdits(cfg: cfg, date: date)
                    continue
                }
                try await Self.prepareEditFolder(cfg: cfg, date: date, keepingExisting: queued)
                // Render into a private stage: nothing reaches the live folder
                // (where a retry pass of this date could upload it) until
                // `attachEdits` publishes it under the confirmed archive name.
                let stage = try await Self.stagingFolder(cfg: cfg, date: date)
                let jobs = planned.map { job -> ImmichEdits.Job in
                    var staged = job
                    staged.destination = stage.appendingPathComponent(job.destination.lastPathComponent)
                    return staged
                }
                var failed = 0
                defer { if failed == jobs.count { ImmichEdits.discardStaging(stage) } }
                for (index, job) in jobs.enumerated() {
                    guard gen == generation, !Task.isCancelled else { return summary }
                    report("Rendering edits for Immich \(index + 1)/\(jobs.count)…")
                    do {
                        try await Self.renderEdit(job)
                        summary.jobs.append(job)
                    } catch {
                        failed += 1
                        report("Could not render \(job.stem) for Immich: \(error.localizedDescription)")
                    }
                }
                summary.rendered += jobs.count - failed
                summary.failed += failed
                let done = failed == 0
                    ? "Rendered \(jobs.count) edit(s) for \(date)"
                    : "Rendered edits for \(date); \(failed) could not be made"
                report(done)
            } catch {
                report("Could not render edits for \(date): \(error.localizedDescription)")
            }
        }
        return summary
    }

    /// Names the renders on the archive names Finalize actually used, and drops
    /// any whose source was not archived (see `ImmichEdits.rekey`). Runs right
    /// after `Finalize.runMulti`, before the upload is queued, so the upload pass
    /// can never attach an edit to a different photo that shares its stem.
    func attachEdits(_ summary: EditRenderSummary, archivedNames: [String: [String: String]], cfg: PCConfig) async {
        self.cfg = cfg
        for date in Set(summary.jobs.map(\.date)) {
            let jobs = summary.jobs.filter { $0.date == date }
            let names = archivedNames[date] ?? [:]
            do { try await Self.publishEdits(jobs, archivedNames: names) }
            catch { status = "Could not name the Immich edits of \(date): \(error.localizedDescription)" }
        }
    }

    /// The scan, the renders and the cleanup are file work: `nonisolated
    /// async`, so they run off the main actor (SE-0338). Each tries; a render
    /// failure never throws out of `prepareEdits`.
    private nonisolated static func planEdits(cfg: PCConfig, date: String) async throws -> [ImmichEdits.Job] {
        try ImmichEdits.plan(cfg: cfg, date: date)
    }

    private nonisolated static func prepareEditFolder(cfg: PCConfig, date: String,
                                                      keepingExisting: Bool) async throws {
        try ImmichEdits.prepare(cfg: cfg, date: date, keepingExisting: keepingExisting)
    }

    private nonisolated static func renderEdit(_ job: ImmichEdits.Job) async throws {
        try ImmichEdits.render(job)
    }

    private nonisolated static func stagingFolder(cfg: PCConfig, date: String) async throws -> URL {
        try ImmichEdits.stagingDirectory(cfg: cfg, date: date)
    }

    private nonisolated static func publishEdits(_ jobs: [ImmichEdits.Job],
                                                 archivedNames: [String: String]) async throws {
        try ImmichEdits.publish(jobs, archivedNames: archivedNames)
    }

    private nonisolated static func removeEdits(cfg: PCConfig, date: String) async {
        try? ImmichEdits.remove(cfg: cfg, date: date)
    }

    /// One stem's render, after its archived JPG reached Immich in its place.
    private nonisolated static func removeEdit(cfg: PCConfig, date: String, stem: String) async {
        try? ImmichEdits.remove(cfg: cfg, date: date, stem: stem)
    }

    // MARK: - Upload

    /// Per-date enqueue revision so a running pass never drops newly finalized
    /// work (or its renders) that arrived after the pass snapshotted the archive.
    private var dateRevision: [String: UInt64] = [:]

    /// Called after a successful Mac Finalize. Queues the dates and starts the
    /// pass unless this mode, the configuration or the home server says no.
    func enqueue(dates: [String], cfg: PCConfig) {
        self.cfg = cfg
        guard mode != .fixture, configured, sender != nil, !ownedByServer else { return }
        for date in dates where ImmichRetryList.plausible(date) {
            dateRevision[date, default: 0] &+= 1
            retries.add(date)
        }
        pending = retries.dates
        retryPending()
    }

    /// Uploads every queued session that has not been tried in this pass. Safe
    /// to call from the Retry button, at launch and after Finalize; a running
    /// pass re-reads the list when it moves to the next session.
    func retryPending() {
        guard mode != .fixture, let cfg, let sender, let origin else { return }
        // Checked on every pass, not only when saving: a stored address from an
        // earlier build or a changed mode must still pass the gate.
        if let refusal = ImmichArchive.refusal(origin: origin, mode: mode) {
            status = refusal.description
            return
        }
        guard !ownedByServer else {
            status = Self.serverOwnedStatus
            return
        }
        guard task == nil else { return }
        guard !retries.dates.isEmpty else {
            pending = []
            return
        }
        let gen = generation
        busy = true
        task = Task { [weak self] in
            await self?.run(cfg: cfg, sender: sender, generation: gen)
        }
    }

    /// One pass over the queued dates. Each date is a whole session: on the
    /// first failed file the pass stops instead of hammering a server that is
    /// down or a key that was rejected. A session that cannot succeed by
    /// retrying is dropped from the list with a note and the pass moves on, so
    /// one broken date cannot block every later one forever.
    private func run(cfg: PCConfig, sender: ImmichSender, generation gen: UInt64) async {
        defer {
            // A pass that was stopped, disconnected or replaced must not clear
            // the state of the pass that took its place.
            if gen == generation {
                task = nil
                busy = false
                uploading = nil
                pending = retries.dates
            }
        }
        var sent = 0
        var skipped: [String] = []
        /// Photos whose render could not be sent, so their archived JPG went
        /// instead. One line for the whole pass, not one per photo.
        var replaced: [String] = []
        var attempted: Set<String> = []
        let activeArchive = cfg.paths.archive
        while true {
            guard gen == generation, !Task.isCancelled else { return }
            // Stop if the user switched libraries mid-pass so we never drop a
            // date belonging to the new library after scanning the old one.
            guard self.cfg?.paths.archive == activeArchive else { return }
            // Ownership can flip mid-pass; the server's Finalize is the single
            // owner from that moment, so stop before the next date.
            guard !ownedByServer else {
                status = Self.serverOwnedStatus
                return
            }
            guard let date = retries.dates.first(where: { !attempted.contains($0) }) else { break }
            let snapshotRev = dateRevision[date] ?? 0
            attempted.insert(date)
            uploading = date
            var failure: String?
            do {
                // Directory reads and EXIF metadata are blocking: prepare the
                // session on the generic executor, never on the main actor.
                let items = try await Self.prepare(cfg: cfg, date: date)
                // A session whose keepers were all rejected (or archived by an
                // older run) has nothing to send; it is done, not failed.
                guard !items.isEmpty else {
                    if self.cfg?.paths.archive == activeArchive, (dateRevision[date] ?? 0) == snapshotRev {
                        retries.remove(date)
                        await Self.removeEdits(cfg: cfg, date: date)
                    } else {
                        attempted.remove(date)
                    }
                    uploading = nil
                    continue
                }
                status = "Uploading \(date) · 0/\(items.count)"
                try await ImmichArchive.upload(items, send: { item in
                    // The same flip, checked between files: a session already in
                    // flight stops instead of racing the server for it.
                    if self.ownedByServer { throw CancellationError() }
                    do {
                        try await sender.upload(item)
                    } catch {
                        let kind = ImmichReport.kind(of: error)
                        // An edited keeper is this photo's JPG in Immich, so a
                        // render that can never be sent — gone, a symlink, not a
                        // regular file, or refused for good — is replaced by the
                        // archived JPG rather than leaving the photo without its
                        // JPG.
                        if let original = ImmichArchive.original(for: item),
                           ImmichArchive.isTerminal(kind, for: item.file) {
                            // Drop the render BEFORE sending the fallback so a
                            // crash or cancellation right after Immich accepts
                            // the original cannot re-upload the render as a
                            // second JPG on the next pass.
                            await Self.removeEdit(cfg: cfg, date: date, stem: item.deviceAssetId)
                            do {
                                try await sender.upload(original)
                            } catch {
                                throw self.retryableLocalFailure(error, sending: original.file)
                            }
                            replaced.append(item.deviceAssetId)
                            return
                        }
                        throw self.retryableLocalFailure(error, sending: item.file)
                    }
                }, progress: { done, total in
                    await self.show("Uploading \(date) · \(done)/\(total)", generation: gen)
                })
                if self.cfg?.paths.archive == activeArchive, (dateRevision[date] ?? 0) == snapshotRev {
                    retries.remove(date)
                    // Every asset of the date was confirmed (`created`/`duplicate`).
                    // Only now may its renders go; a failed or queued date keeps
                    // them for the retry.
                    await Self.removeEdits(cfg: cfg, date: date)
                } else {
                    // New photos were finalized into this date while we were
                    // uploading; re-attempt it in this pass.
                    attempted.remove(date)
                }
                sent += items.count
            } catch is CancellationError {
                return
            } catch let local as ImmichArchive.RetryableLocalFailure {
                // A readable source that could not be sent: a full disk, a
                // vanished spool, a descriptor table with no room. Another pass
                // may succeed, so keep the date queued and stop the pass like any
                // other retryable failure — never drop the session for it.
                retries.add(date)
                failure = local.reason
            } catch {
                let reason = ImmichReport.text(for: error, secret: secret)
                // A newer Finalize into this date, or a library switch, while
                // the pass ran: a terminal failure describes the old scan, so
                // it neither drops the date nor deletes the new renders.
                let current = self.cfg?.paths.archive == activeArchive && (dateRevision[date] ?? 0) == snapshotRev
                if current, ImmichArchive.isTerminal(ImmichReport.kind(of: error)) {
                    retries.remove(date)
                    skipped.append(date)
                    drop(date, reason)
                    // A dropped date is never retried, so its renders would stay
                    // forever. Only this date's folder goes; the archive copy of
                    // the session is untouched.
                    await Self.removeEdits(cfg: cfg, date: date)
                } else {
                    retries.add(date)
                    failure = reason
                }
            }
            uploading = nil
            if let failure {
                status = "Immich upload failed: \(failure)"
                break
            }
        }
        guard gen == generation else { return }
        pending = retries.dates
        if sent > 0, retries.isEmpty {
            var text = skipped.isEmpty
                ? "Sent \(sent) to Immich"
                : "Sent \(sent) to Immich; skipped \(skipped.joined(separator: ", "))"
            if !replaced.isEmpty {
                text += "; sent the archived JPG for \(replaced.joined(separator: ", "))"
            }
            status = text
        }
    }

    /// A session removed from the list because retrying cannot help. The note
    /// names the date and the reason, the status keeps the latest one visible and
    /// the section lists them all; the archive copy is not touched.
    private func drop(_ date: String, _ reason: String) {
        dropped.append("\(date) — \(reason)")
        if dropped.count > 4 { dropped.removeFirst(dropped.count - 4) }
        status = "Skipped \(date): \(reason)"
    }

    private func show(_ text: String, generation gen: UInt64) {
        guard busy, gen == generation else { return }
        status = text
    }

    /// A local-file failure re-wrapped when the source it names is itself
    /// readable: the client could not write the multipart body (a full disk, a
    /// vanished spool) or could not open the source just now (`EMFILE`, `EIO`,
    /// `EACCES`), and another pass may succeed. The client reports that and an
    /// unreadable source as one local-file failure, so the source is re-checked
    /// here: a source that can never be read keeps its own error (terminal), and
    /// only this case keeps the date queued instead of dropping it (L1).
    private func retryableLocalFailure(_ error: Error, sending file: URL) -> Error {
        guard !(error is CancellationError),
              case .localFile = ImmichReport.kind(of: error),
              !ImmichArchive.isPermanentlyUnreadable(file) else { return error }
        return ImmichArchive.RetryableLocalFailure(
            reason: ImmichReport.text(for: error, secret: secret))
    }

    /// One session's assets: the archived originals, with an edited keeper's
    /// render in place of its JPG, from the date's cache folder. `nonisolated
    /// async`, so the scan and the EXIF reads run off the main actor (SE-0338)
    /// whatever actor called it.
    private nonisolated static func prepare(cfg: PCConfig, date: String) async throws -> [ImmichArchive.Item] {
        let folder = URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.archive))
            .appendingPathComponent(date)
        return try ImmichArchive.items(in: folder,
                                       edits: try? ImmichEdits.directory(cfg: cfg, date: date),
                                       jpgExts: cfg.jpgExtSet, rawExts: cfg.rawExtSet,
                                       captureDate: Self.captureDate)
    }

    /// EXIF DateTimeOriginal as local wall-clock time when the file has it,
    /// else nil so the modification date is used. Same metadata read the Info
    /// pane already does; nothing is decoded.
    private nonisolated static func captureDate(_ file: URL) -> Date? {
        guard let text = ExifReader.read(url: file).dateTimeOriginal else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: text)
    }
}
