import SwiftUI
import AppKit
import PhotoCullCore

enum Pane: Int, CaseIterable {
    case sessions = 1, image = 2, info = 3, filmstrip = 4
    var title: String {
        switch self {
        case .sessions: return "Sessions"
        case .image: return "Image"
        case .info: return "Info"
        case .filmstrip: return "Filmstrip"
        }
    }
}

enum SessionFilter: Int, CaseIterable {
    case all, active, done
    var label: String {
        switch self {
        case .all: return "All"
        case .active: return "Active"
        case .done: return "Done"
        }
    }
}

enum Modal: Identifiable, Equatable {
    case help
    case guide
    case finalize(date: String)
    case globalFinalize
    case ingest
    case removeEmptySessions

    var id: String {
        switch self {
        case .help: return "help"
        case .guide: return "guide"
        case .finalize(let date): return "finalize-\(date)"
        case .globalFinalize: return "globalFinalize"
        case .ingest: return "ingest"
        case .removeEmptySessions: return "removeEmptySessions"
        }
    }
}

enum NavDir { case next, prev }

/// App-only preference. System inherits macOS appearance; the other choices
/// override PhotoCull without changing the computer's appearance.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// Aspect presets available in crop mode.
enum CropAspect: String, CaseIterable {
    case free = "Free"
    case original = "Original"
    case square = "1:1"
    case fourThree = "4:3"
    case threeTwo = "3:2"
    case sixteenNine = "16:9"

    var ratio: Double? {
        switch self {
        case .free, .original: return nil
        case .square: return 1.0
        case .fourThree: return 4.0 / 3.0
        case .threeTwo: return 3.0 / 2.0
        case .sixteenNine: return 16.0 / 9.0
        }
    }
}

@MainActor
final class AppState: ObservableObject {

    // MARK: Config + library

    /// Fixture startup has already validated an explicit config and disposable bundle identity.
    let fixtureMode: Bool
    /// True when this run is sandboxed to the throwaway dev library (never the
    /// real one); drives the DEV LIBRARY badge in the toolbar.
    var isDevLibrary: Bool { !fixtureMode && LibraryMode.current == .dev }
    @Published private(set) var cfg: PCConfig
    @Published var sessions: [SessionRow] = []

    // MARK: Active session

    @Published var activeDate: String?
    @Published var pairs: [FilePair] = []
    @Published var index: Int = 0
    /// Bumped whenever the (reference-typed) Session mutates, to force redraws.
    @Published var revision: Int = 0
    @Published private(set) var sessionOpenEpoch = 0
    @Published var info = PhotoInfo()
    private var session: Session?

    // MARK: UI state

    @Published private var storedCursorDate: String?
    var cursorDate: String? {
        get { storedCursorDate }
        set { guard bulkOperation == nil else { return }; storedCursorDate = newValue }
    }
    @Published var focusedPane: Pane = .sessions
    @Published var filter: SessionFilter = .all
    @Published var selectedDates: Set<String> = []
    @Published var modal: Modal? {
        didSet {
            if modal != nil, commandMode { exitCommandMode() }
            if oldValue == .removeEmptySessions, modal != oldValue { emptySessionCandidates = [] }
            if case .preparing(let token) = bulkOperation,
               pendingFinalize?.token == token, modal != pendingFinalize?.modal {
                pendingFinalize = nil
                finalizeStats = []
                bulkOperation = nil
                drainDeferredRemoteUpdates()
            }
        }
    }
    @Published var showInspector = true
    @Published var appearance: AppAppearance = .system {
        didSet { applyAppearance() }
    }
    @Published var commandMode = false
    @Published var commandBuffer = ""
    @Published var toast: String?
    @Published var errorMessage: String?

    // MARK: Preview / crop

    @Published var cropMode = false
    @Published var cropAspect: CropAspect = .free
    /// Opening snapshot of the active crop draft so committing only stamps
    /// fields the user actually changed and detects remote orientation changes.
    private var cropBase: (stem: String, crop: CropRect?, tilt: Double, turns: Int)?
    /// True while the tilt slider has keyboard focus: arrows then nudge tilt
    /// instead of moving the crop region.
    @Published var tiltFocused = false
    /// When true the image pane shows the cropped result rather than the full frame.
    @Published var showCroppedPreview = true
    // Zoom/pan/cropRect/cropTilt live on `canvas` (CanvasState) above.

    // MARK: Ingest

    @Published var ingestProgress = IngestProgress()
    @Published var ingestSource: String = ""
    @Published var detectedCards: [URL] = []

    // MARK: Finalize

    @Published var finalizeStats: [FinalizeStats] = []
    @Published var cropExportMode: CropExportMode = .applyCrop
    /// Sidecar-only session folders offered by the Remove Empty Sessions sheet.
    @Published private var emptySessionCandidates: [Finalize.EmptySession] = []
    var emptySessionDates: [String] { emptySessionCandidates.map(\.date) }
    /// Monotonic ID of the latest empty-session scan.
    private var emptySessionRequest = 0
    var canRemoveEmptySessions: Bool { !fixtureMode && bulkOperation == nil && modal == nil && !cropMode }
    /// Applies the `[finalize]` default until the finalize sheet overrides it.
    enum BulkOperation: Equatable { case preparing(UUID), finalize(UUID), ingest(UUID), repair(UUID), emptyCleanup(UUID) }
    @Published private(set) var bulkOperation: BulkOperation?
    private struct PreparedFinalize {
        let token: UUID, cfg: PCConfig, dates: [String], modal: Modal
        var ready = false
        var snapshots: [String: FinalizeConsentSnapshot] = [:]
    }
    private var pendingFinalize: PreparedFinalize?
    /// Instance-local native barriers/callback capture. Never selected through config or environment.
    struct OperationHooks {
        var boundary: ((String, UUID) throws -> Void)?
        var finalize = FinalizeHooks()
        var repairLogDirectory: URL?
        var ingestPublisher: ((UUID, @escaping @Sendable (IngestProgress) -> Void) -> Void)?
    }
    private let operationHooks: OperationHooks?
    var permitsTermination: Bool { bulkOperation == nil }
    var finalizeRunning: Bool {
        if case .finalize = bulkOperation { return true }
        return false
    }

    // Views must observe the loader via environmentObject, not through app —
    // forwarding its changes here re-invalidated the whole window per decode.
    let imageLoader = ImageLoader()
    let thumbs = ThumbnailStore()
    /// Zoom/pan/crop geometry lives on its own observable (see CanvasState):
    /// it changes per drag tick / key repeat, far too often to republish the
    /// whole app object.
    let canvas = CanvasState()

    private var toastTask: Task<Void, Never>?
    /// Debounced sidecar write for navigation (trailing edge, ~500 ms).
    private var persistTask: Task<Void, Never>?
    /// ~1 s poll of the active session's sidecar for changes made by other
    /// writers (the embedded API). Read-only: it never writes the sidecar.
    private var reloadTask: Task<Void, Never>?
    /// Debounced sidebar refresh after the embedded API changed a session the
    /// Mac does not have open (see `RemoteSessionNotice`).
    private var remoteRowTask: Task<Void, Never>?
    private var remoteRowDates: Set<String> = []
    private var remoteNotices: [NSObjectProtocol] = []
    /// Phone previews warmed in the background after ingest, per date.
    private var previewWarmTasks: [String: Task<Void, Never>] = [:]
    /// Set by the app entry point: the embedded phone API has to follow a
    /// config applied in Settings. Headless checks leave it nil.
    var configDidApply: ((PCConfig) -> Void)?
    private static let appearanceKey = "PhotoCull.appearance"
    /// One-time flag for the Getting Started guide. Read through
    /// `string(forKey:)` only: the fixture startup checks compile AppState
    /// against a UserDefaults shadow without `bool(forKey:)`.
    private static let hasSeenGuideKey = "PhotoCull.hasSeenGuide"

    private func applyAppearance() {
        // Fixture appearance is transient; SwiftUI/AppKit state uses its unique bundle domain.
        if !fixtureMode {
            if appearance == .system {
                AppDefaults.store.removeObject(forKey: Self.appearanceKey)
            } else {
                AppDefaults.store.set(appearance.rawValue, forKey: Self.appearanceKey)
            }
        }
        NSApplication.shared.appearance = appearance.nsAppearance
    }

    init(cfg: PCConfig? = nil, initializeAppearance: Bool = true,
         openInitialSession: Bool = true, operationHooks: OperationHooks? = nil,
         fixtureMode: Bool = false) {
        precondition(!fixtureMode || cfg != nil, "Fixture AppState requires explicit validated config")
        self.fixtureMode = fixtureMode
        self.operationHooks = operationHooks
        self.cfg = cfg ?? PCConfig.load()
        cropExportMode = self.cfg.finalize.cropExportMode
        if initializeAppearance && !fixtureMode {
            let saved = AppDefaults.store.string(forKey: Self.appearanceKey) ?? "system"
            appearance = AppAppearance(rawValue: saved) ?? .system
            applyAppearance()
        }

        // No SD-card scan here: `detectSDCards` stats /Volumes/*/DCIM, and a
        // stale network mount can stall the first frame for seconds.
        // `beginIngest` detects (and defaults `ingestSource`) when needed.
        reloadLibrary()
        if openInitialSession, let first = sessions.first { open(date: first.date) }
        observeRemoteChanges()
    }

    /// Headless checks create and drop many AppStates: stop their timers and
    /// observers so a released instance leaves nothing running behind it.
    deinit {
        for notice in remoteNotices { NotificationCenter.default.removeObserver(notice) }
        toastTask?.cancel()
        persistTask?.cancel()
        reloadTask?.cancel()
        remoteRowTask?.cancel()
        for task in previewWarmTasks.values { task.cancel() }
    }

    /// The embedded API posts one notice per applied change batch; refresh the
    /// sidebar row it touched (debounced, because a phone flushes bursts).
    private func observeRemoteChanges() {
        let center = NotificationCenter.default
        remoteNotices.append(center.addObserver(
            forName: RemoteSessionNotice.applied, object: nil, queue: .main) { [weak self] note in
            guard let date = note.userInfo?[RemoteSessionNotice.dateKey] as? String else { return }
            Task { @MainActor in
                guard let self else { return }
                // A decision changed on any session (open or not) can change
                // what a wipe would lose, so the last server report stops applying.
                ServerSync.shared.invalidateStatuses()
                self.scheduleRemoteRow(date)
            }
        })
        remoteNotices.append(center.addObserver(
            forName: RemoteSessionNotice.aligned, object: nil, queue: .main) { [weak self] note in
            guard let date = note.userInfo?[RemoteSessionNotice.dateKey] as? String else { return }
            let aligned = note.userInfo?[RemoteSessionNotice.alignedStampsKey] as? [SessionStampAlignment] ?? []
            Task { @MainActor in self?.adoptRemoteStamps(aligned, date: date) }
        })
    }

    /// A pass adopted a host's stamps for `date` (§7 clamp). The pass lowered
    /// them on disk; the open session has to follow, or its next save writes the
    /// pre-clamp stamp back and the next pass re-sends that field. Values do not
    /// change here, and `Session.alignStamp` refuses a field the session no
    /// longer holds at the stamp that was pushed, so a newer local edit keeps its
    /// own stamp and is pushed by the next pass.
    private func adoptRemoteStamps(_ aligned: [SessionStampAlignment], date: String) {
        guard !aligned.isEmpty, bulkOperation == nil, date == activeDate, let session else { return }
        for alignment in aligned { session.alignStamp(alignment) }
    }

    /// One-time Getting Started guide on the very first launch. Called from
    /// the window's first appearance — never from `init`, which the headless
    /// checks also run and where a modal would block their first action.
    /// Fixture mode has no user to teach, and a `--snapshot` run must
    /// capture the plain window (and not consume the one-time flag).
    func presentFirstLaunchGuide() {
        guard !fixtureMode, !CommandLine.arguments.contains("--snapshot") else { return }
        let seen = AppDefaults.store.string(forKey: Self.hasSeenGuideKey)
        guard seen == nil else { return }
        AppDefaults.store.set(true, forKey: Self.hasSeenGuideKey)
        modal = .guide
    }

    // MARK: - Derived

    var currentPair: FilePair? {
        guard index >= 0, index < pairs.count else { return nil }
        return pairs[index]
    }

    var currentStem: String? { currentPair?.stem }

    var currentDecision: Decision {
        guard let stem = currentStem, let session else { return .undecided }
        return session.get(stem)
    }

    var currentCrop: CropRect? {
        guard let stem = currentStem, let session else { return nil }
        return session.crop(for: stem)
    }

    var hasCrop: Bool { !(currentCrop?.isFullFrame ?? true) }

    var currentTilt: Double {
        guard let stem = currentStem else { return 0 }
        return session?.tilt(for: stem) ?? 0
    }

    var currentQuarterTurns: Int {
        guard let stem = currentStem else { return 0 }
        return session?.quarterTurns(for: stem) ?? 0
    }

    var hasTilt: Bool { abs(currentTilt) >= 0.05 }
    var isQuarterRotated: Bool { currentQuarterTurns != 0 }

    var showingFinalizeSheet: Bool {
        switch modal {
        case .finalize, .globalFinalize: return true
        default: return false
        }
    }

    var visibleSessions: [SessionRow] {
        switch filter {
        case .all: return sessions
        case .active: return sessions.filter { $0.status != .complete }
        case .done: return sessions.filter { $0.status == .complete }
        }
    }

    func decision(for stem: String) -> Decision {
        session?.get(stem) ?? .undecided
    }

    func crop(for stem: String) -> CropRect? { session?.crop(for: stem) }

    // MARK: - Library

    func reloadLibrary() {
        guard bulkOperation == nil else { return }
        sessions = Library.loadSessions(cfg: cfg)
        if let active = activeDate, !sessions.contains(where: { $0.date == active }) {
            clearActiveSession()
        }
        if cursorDate == nil || !sessions.contains(where: { $0.date == cursorDate }) {
            cursorDate = activeDate ?? sessions.first?.date
        }
    }

    private func clearActiveSession() {
        persistTask?.cancel()
        persistTask = nil
        reloadTask?.cancel()
        reloadTask = nil
        activeDate = nil
        pairs = []
        session = nil
        info = PhotoInfo()
        cropMode = false
        cropBase = nil
        cropAspect = .free
        tiltFocused = false
        canvas.resetZoom()
        canvas.cropRect = .full
        canvas.cropTilt = 0
        imageLoader.load(url: nil, maxPixel: 0)
    }

    // MARK: - Settings

    /// Apply a new configuration chosen in the settings window: persist the
    /// active session, create the folders it names, save the config file, and
    /// reload the library from the new locations. Nothing on disk is moved —
    /// repointing a folder only changes where PhotoCull looks. Refused in
    /// fixture mode and while a bulk file operation runs.
    func updateConfig(_ new: PCConfig) -> Bool {
        guard permitsOrdinaryIO() else { return false }
        guard bulkOperation == nil else { toastMessage("Wait for the file operation to finish"); return false }
        guard !cropMode else { toastMessage("Commit or cancel the crop draft first"); return false }
        guard modal != .removeEmptySessions else { return false }
        if let problem = new.validate().first { fail(problem); return false }
        guard flushPersist() else { return false }
        do {
            for path in [new.paths.inbox, new.paths.archive, new.paths.dump] {
                try FileManager.default.createDirectory(atPath: PCConfig.expandHome(path),
                                                        withIntermediateDirectories: true)
            }
            try new.save()
        } catch {
            fail("Could not apply settings: \(error.localizedDescription)")
            return false
        }
        var applied = new
        applied.paths.inbox = PCConfig.expandHome(applied.paths.inbox)
        applied.paths.archive = PCConfig.expandHome(applied.paths.archive)
        applied.paths.dump = PCConfig.expandHome(applied.paths.dump)
        clearActiveSession()
        imageLoader.invalidate()
        thumbs.clear()
        undoStack.removeAll(); redoStack.removeAll(); selectedDates.removeAll()
        cfg = applied
        cropExportMode = applied.finalize.cropExportMode
        reloadLibrary()
        if let first = sessions.first { open(date: first.date) }
        configDidApply?(applied)
        toastMessage("Settings applied")
        return true
    }

    // MARK: - Session loading

    func open(date: String) {
        guard bulkOperation == nil, flushPersist() else { return }
        do {
            let folder = Library.inboxFolder(cfg: cfg, date: date)
            let loaded = try Session.load(folder: folder)
            let loadedPairs = try Library.pairs(cfg: cfg, date: date)
            session = loaded
            pairs = loadedPairs
            activeDate = date
            cursorDate = date
            index = min(max(0, loaded.lastIndex), max(0, loadedPairs.count - 1))
            revision += 1
            sessionOpenEpoch += 1
            cropMode = false
            canvas.resetZoom()
            watchSidecar()
            loadCurrent()
        } catch {
            fail("Could not open \(date): \(error.localizedDescription)")
        }
    }

    func loadCurrent() {
        guard bulkOperation == nil else { return }
        guard let pair = currentPair else {
            info = PhotoInfo()
            imageLoader.load(url: nil, maxPixel: 0)
            return
        }
        let url = pair.jpg
        info = ExifReader.read(url: url)
        let target = currentMaxPixel
        imageLoader.load(url: url, maxPixel: target)
        // Prefetch neighbours so j/k feels instant.
        var neighbours: [URL] = []
        if index + 1 < pairs.count { neighbours.append(pairs[index + 1].jpg) }
        if index - 1 >= 0 { neighbours.append(pairs[index - 1].jpg) }
        imageLoader.prefetch(urls: neighbours, maxPixel: target)
        canvas.cropRect = session?.crop(for: pair.stem) ?? .full
    }

    /// Full-resolution target for decoding: big enough to crop from, bounded
    /// for memory. Capped at 3072 because ImageIO decode cost has a cliff
    /// above ~half native size (measured on a 26 MP file: 91 ms at 3072 vs
    /// 197 ms at 4096); 3072 also shrinks a cache slot 45→25 MB. Uses the
    /// EXIF block `loadCurrent` already read — no second disk read.
    var currentMaxPixel: Int {
        let longest = max(info.pixelWidth, info.pixelHeight)
        return longest > 0 ? min(longest, 3072) : 3072
    }

    /// Trailing-edge debounce for the per-keystroke navigation write: j/k no
    /// longer hits disk once per key, the sidecar lands ~500 ms after the
    /// last one (or immediately via `flushPersist`).
    private func schedulePersist() {
        guard bulkOperation == nil else { return }
        persistTask?.cancel()
        guard let target = session, let date = activeDate else { return }
        persistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.persistTask = nil
            self.persist(target, date)
        }
    }

    /// Save the active session at every session/destructive-operation boundary.
    /// A failure leaves it active and prevents the caller from proceeding.
    @discardableResult
    private func flushPersist(ownedBy owner: BulkOperation? = nil) -> Bool {
        guard bulkOperation == owner else { return false }
        persistTask?.cancel()
        persistTask = nil
        guard let session, let date = activeDate else { return true }
        do {
            try writeMerge(session, date)
            return true
        } catch {
            fail("Could not save session: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Sidecar writes (merge under the session lock)

    /// Read → merge → write through `SessionStore`, so a concurrent writer's
    /// newer fields survive instead of being overwritten. The merged result is
    /// adopted into `target` in place, keeping the object identity that undo
    /// edits capture.
    private func writeMerge(_ target: Session, _ date: String) throws {
        let folder = Library.inboxFolder(cfg: cfg, date: date)
        // Main thread: wait only long enough for a phone write's ~1 ms merge.
        let merged = try SessionStore.merge(target, folder: folder, retryFor: 0.03)
        let changed = !target.hasSameContent(as: merged)
        target.adopt(merged)
        if changed, target === session { revision += 1 }
    }

    // MARK: - Undo / redo

    /// One reversible change. Unlimited depth. Edits capture their target
    /// session and its date, so undo works even after switching sessions.
    private struct Edit {
        let what: String
        let date: String
        let target: Session
        let change: (Session) -> Void
        let revert: (Session) -> Void
    }

    private var undoStack: [Edit] = []
    private var redoStack: [Edit] = []

    /// Apply a change, record it for undo, drop any redo history.
    private func run(_ what: String, change: @escaping (Session) -> Void,
                     revert: @escaping (Session) -> Void) {
        guard bulkOperation == nil, let target = session, let date = activeDate else { return }
        change(target)
        undoStack.append(Edit(what: what, date: date, target: target,
                              change: change, revert: revert))
        redoStack.removeAll()
        if target === session { revision += 1 }
        persist(target, date)
        // A decision or edit can change what a wipe would lose (an un-rejected
        // RAW becomes required again), so the last server report stops applying.
        ServerSync.shared.invalidateStatuses()
    }

    func undo() {
        guard bulkOperation == nil else { return }
        guard let edit = undoStack.popLast() else { toastMessage("Nothing to undo"); return }
        let before = Self.snapshot(edit.target)
        edit.revert(edit.target)
        guard persist(edit.target, edit.date) else {
            // Persistence failed: restore the exact pre-attempt values and
            // stamps, and keep the entry on the undo stack.
            edit.target.adopt(before)
            undoStack.append(edit)
            return
        }
        redoStack.append(edit)
        if edit.target === session { revision += 1 }
        ServerSync.shared.invalidateStatuses()
        if edit.target !== session, edit.date == activeDate { _ = reloadSidecar() }
        refreshRows()
        toastMessage("Undid \(edit.what)")
    }

    func redo() {
        guard bulkOperation == nil else { return }
        guard let edit = redoStack.popLast() else { toastMessage("Nothing to redo"); return }
        let before = Self.snapshot(edit.target)
        edit.change(edit.target)
        guard persist(edit.target, edit.date) else {
            edit.target.adopt(before)
            redoStack.append(edit)
            return
        }
        undoStack.append(edit)
        if edit.target === session { revision += 1 }
        ServerSync.shared.invalidateStatuses()
        if edit.target !== session, edit.date == activeDate { _ = reloadSidecar() }
        refreshRows()
        toastMessage("Redid \(edit.what)")
    }

    /// Detached copy of every field (values and stamps) for exact rollback.
    private static func snapshot(_ session: Session) -> Session {
        let copy = Session.fresh()
        copy.adopt(session)
        return copy
    }

    @discardableResult
    private func persist(_ target: Session, _ date: String) -> Bool {
        guard bulkOperation == nil else { return false }
        // The store loads strictly, so permissive browsing cannot turn
        // corrupt/future metadata into a fresh saved sidecar.
        do {
            try writeMerge(target, date)
            return true
        } catch {
            fail("Could not save session: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - External sidecar changes

    /// Cheap file identity for a sidecar: any change here means another writer
    /// (the embedded API) touched it.
    private struct SidecarSignature: Equatable {
        var modified: Date
        var size: Int
    }

    private static func sidecarSignature(_ url: URL) -> SidecarSignature? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate else { return nil }
        return SidecarSignature(modified: modified, size: values.fileSize ?? 0)
    }

    /// Poll the active session's sidecar once a second while a session is open.
    /// A mtime+size poll is the simplest thing that still works when the folder
    /// is replaced (atomic writes rename a new file over the old one).
    private func watchSidecar() {
        reloadTask?.cancel()
        guard let date = activeDate else { reloadTask = nil; return }
        let url = Library.inboxFolder(cfg: cfg, date: date).appendingPathComponent(Session.fileName)
        reloadTask = Task { [weak self] in
            var seen = Self.sidecarSignature(url)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                let now = Self.sidecarSignature(url)
                guard now != seen else { continue }
                // Only advance `seen` once the reload actually runs (not deferred
                // by an active bulk operation like the Finalize sheet).
                if self.reloadSidecar() {
                    seen = now
                }
            }
        }
    }

    /// Merge on-disk changes into the active session without writing anything.
    /// Local edits that are not saved yet keep their own newer stamps; an
    /// unreadable sidecar never replaces what is in memory. Returns `true` when
    /// the check ran (false when deferred by an active bulk operation).
    @discardableResult
    private func reloadSidecar() -> Bool {
        guard bulkOperation == nil else { return false }
        guard let session, let date = activeDate else { return true }
        let folder = Library.inboxFolder(cfg: cfg, date: date)
        guard let disk = try? Session.load(folder: folder, strict: true) else { return true }
        let merged = disk.merged(with: session)
        guard !session.hasSameContent(as: merged) else { return true }
        session.adopt(merged)
        revision += 1
        // Another writer (the embedded phone API) changed this session: its
        // decisions may differ from the ones the last server report assumed.
        ServerSync.shared.invalidateStatuses()
        refreshRows()
        if cropMode, let base = cropBase, session.quarterTurns(for: base.stem) != base.turns {
            cancelCrop()
            toastMessage("Photo rotated elsewhere; crop draft closed")
            return true
        }
        guard !cropMode, let pair = currentPair else { return true }
        canvas.cropRect = session.crop(for: pair.stem) ?? .full
        canvas.cropTilt = session.tilt(for: pair.stem)
        return true
    }

    // MARK: - Navigation

    func setIndex(_ newIndex: Int) {
        guard bulkOperation == nil, !pairs.isEmpty else { return }
        index = min(max(0, newIndex), pairs.count - 1)
        session?.lastIndex = index
        schedulePersist()
        cropMode = false
        canvas.resetZoom()
        loadCurrent()
    }

    func nav(_ dir: NavDir, skipDecided: Bool = false) {
        guard bulkOperation == nil, !pairs.isEmpty else { return }
        if skipDecided {
            let step = dir == .next ? 1 : -1
            var i = index + step
            while i >= 0 && i < pairs.count {
                if decision(for: pairs[i].stem) == .undecided { setIndex(i); return }
                i += step
            }
            toastMessage(dir == .next ? "No later undecided photo" : "No earlier undecided photo")
            return
        }
        let target = min(max(index + (dir == .next ? 1 : -1), 0), pairs.count - 1)
        guard target != index else { return }
        setIndex(target)
    }

    /// Toggle-to-clear, otherwise set and auto-advance — matches the webapp.
    func mark(_ wanted: Decision) {
        guard bulkOperation == nil, let pair = currentPair else { return }
        let stem = pair.stem
        let current = decision(for: stem)
        if current == wanted {
            run("clearing \(stem)", change: { $0.set(stem, .undecided) },
                revert: { $0.set(stem, current) })
            refreshRows()
        } else {
            run("deciding \(stem)", change: { $0.set(stem, wanted) },
                revert: { $0.set(stem, current) })
            refreshRows()
            if index < pairs.count - 1 { setIndex(index + 1) }
        }
    }

    func clearDecision() {
        guard bulkOperation == nil, let pair = currentPair else { return }
        let stem = pair.stem
        let current = decision(for: stem)
        run("clearing \(stem)", change: { $0.set(stem, .undecided) },
            revert: { $0.set(stem, current) })
        refreshRows()
    }

    // MARK: - Remote writers

    /// A phone (embedded API) applied changes to `date`. The open session is
    /// merged by the ~1 s sidecar poll; any other session needs its sidebar
    /// row re-derived. Debounced: one tap flushes a burst of changes.
    private func scheduleRemoteRow(_ date: String) {
        remoteRowDates.insert(date)
        remoteRowTask?.cancel()
        remoteRowTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self, !Task.isCancelled else { return }
            // Keep dates queued while a bulk operation owns the UI; they are
            // drained as soon as bulk ownership ends.
            guard self.bulkOperation == nil else { return }
            let dates = self.remoteRowDates
            self.remoteRowDates.removeAll()
            for date in dates { self.refreshRow(date) }
        }
    }

    private func drainDeferredRemoteUpdates() {
        guard bulkOperation == nil else { return }
        _ = reloadSidecar()
        let dates = remoteRowDates
        remoteRowDates.removeAll()
        for date in dates { refreshRow(date) }
    }

    /// Re-derive one sidebar row. The open session is already in memory (and
    /// merged by the poll), so only closed sessions are read back from disk.
    private func refreshRow(_ date: String) {
        guard bulkOperation == nil, sessions.contains(where: { $0.date == date }) else { return }
        if date == activeDate, session != nil {
            refreshRows()
            return
        }
        guard let row = Library.row(cfg: cfg, date: date) else { return }
        if let i = sessions.firstIndex(where: { $0.date == date }) { sessions[i] = row }
    }

    private func refreshRows() {
        guard bulkOperation == nil else { return }
        // In-memory row update instead of a full inbox rescan: the open
        // session + pairs already hold everything `Library.loadSessions`
        // would re-derive from disk (and a rescan ran on every keystroke).
        // Full rescans stay in `reloadLibrary` (⌘R, post-ingest, post-finalize).
        guard let date = activeDate, let session,
              let i = sessions.firstIndex(where: { $0.date == date }) else { return }
        let stems = pairs.map(\.stem)
        let counts = session.statusCounts(stems: stems)
        sessions[i] = SessionRow(date: date,
                                 total: pairs.count,
                                 keep: counts.keep,
                                 reject: counts.reject,
                                 undecided: counts.undecided,
                                 status: session.folderStatus(stems: stems),
                                 cropped: session.crops.count)
    }

    // MARK: - Crop

    func enterCropMode() {
        guard bulkOperation == nil, let stem = currentStem else { return }
        // Reset pan/zoom so Crop never inherits an off-screen viewport.
        canvas.resetZoom()
        let baseCrop = currentCrop
        let baseTilt = currentTilt
        cropBase = (stem: stem, crop: baseCrop, tilt: baseTilt, turns: currentQuarterTurns)
        canvas.cropRect = baseCrop ?? .full
        canvas.cropTilt = baseTilt
        cropAspect = .free
        cropMode = true
        focusedPane = .image
    }

    func cancelCrop() {
        guard bulkOperation == nil else { return }
        canvas.cropRect = currentCrop ?? .full
        canvas.cropTilt = currentTilt
        cropBase = nil
        cropMode = false
    }

    func resetCrop() {
        guard bulkOperation == nil else { return }
        canvas.cropRect = .full
        cropAspect = .free
    }

    func commitCrop() {
        guard bulkOperation == nil, let stem = currentStem else { return }
        let base = cropBase
        cropBase = nil
        let newCrop = Session.normalizedCrop(canvas.cropRect)
        let newTilt = Session.normalizedTilt(canvas.cropTilt)
        let baseCrop = base.flatMap { Session.normalizedCrop($0.crop) }
        let baseTilt = base.map { Session.normalizedTilt($0.tilt) } ?? 0
        let cropChanged = newCrop != baseCrop
        let tiltChanged = abs(newTilt - baseTilt) > 1e-9
        let priorCrop = session?.crop(for: stem)
        let priorTilt = session?.tilt(for: stem)
        if cropChanged || tiltChanged {
            let tiltOpt: Double? = newTilt == 0 ? nil : newTilt
            run(newCrop == nil ? "clearing the crop" : "cropping \(stem)",
                change: { s in
                    if cropChanged { s.setCrop(stem, newCrop) }
                    if tiltChanged { s.setTilt(stem, tiltOpt) }
                },
                revert: { s in
                    if cropChanged { s.setCrop(stem, priorCrop) }
                    if tiltChanged { s.setTilt(stem, priorTilt) }
                })
        }
        refreshRows()
        cropMode = false
        toastMessage(newCrop == nil ? (newTilt == 0 ? "Crop cleared" : "Tilt saved")
                                     : "Crop saved")
    }

    func clearCrop() {
        guard bulkOperation == nil, let stem = currentStem else { return }
        let priorCrop = session?.crop(for: stem)
        let priorTilt = session?.tilt(for: stem)
        run("clearing the crop",
            change: { s in s.setCrop(stem, nil); s.setTilt(stem, nil) },
            revert: { s in s.setCrop(stem, priorCrop); s.setTilt(stem, priorTilt) })
        canvas.cropRect = .full
        canvas.cropTilt = 0
        refreshRows()
        toastMessage("Crop cleared")
    }

    /// Quarter-turn the current photo. Persisted immediately — rotation is an
    /// orientation fix, not something that needs an edit-mode commit.
    func rotateQuarter(_ dir: Int) {
        guard bulkOperation == nil, let stem = currentStem else { return }
        let prior = currentQuarterTurns
        run("rotating \(stem)",
            change: { $0.setQuarter(stem, prior + dir) },
            revert: { $0.setQuarter(stem, prior) })
    }

    /// Nudge the working tilt in crop mode. Values land on a 0.25° grid,
    /// clamped to ±45°.
    func nudgeTilt(_ delta: Double) {
        guard bulkOperation == nil else { return }
        let v = ((canvas.cropTilt + delta) * 4).rounded() / 4
        canvas.cropTilt = min(45, max(-45, v))
    }

    func resetTilt() { guard bulkOperation == nil else { return }; canvas.cropTilt = 0 }

    /// Displayed pixel aspect (width/height) after EXIF orientation AND user quarter-turns.
    private func displayedImageAspect() -> Double? {
        guard let pair = currentPair,
              let size = ImagePipeline.orientedPixelSize(url: pair.jpg),
              size.width > 0, size.height > 0 else { return nil }
        let quarterSwapped = (currentQuarterTurns % 2) != 0
        let w = Double(quarterSwapped ? size.height : size.width)
        let h = Double(quarterSwapped ? size.width : size.height)
        return w / h
    }

    /// Constrain `cropRect` to the selected aspect ratio, anchored at its centre.
    func applyAspect() {
        guard bulkOperation == nil else { return }
        guard let ratio = cropAspect.ratio else {
            if cropAspect == .original, let imageAspect = displayedImageAspect() {
                constrainTo(imageAspect)
            }
            return
        }
        constrainTo(ratio)
    }

    private func constrainTo(_ ratio: Double) {
        // `ratio` is geometric (w/h on screen); normalized coords span the
        // displayed image's width/height (including quarter-turns), so divide
        // by the displayed image aspect.
        guard let imageAspect = displayedImageAspect(), imageAspect > 0 else { return }
        let r = ratio / imageAspect
        let cx = canvas.cropRect.x + canvas.cropRect.w / 2
        let cy = canvas.cropRect.y + canvas.cropRect.h / 2
        let minSize = 0.02
        var w = canvas.cropRect.w
        var h = w / r
        // Grow both sides together so neither falls under the minimum; the
        // ratio only gives way where the image itself cannot fit it.
        let grow = max(1, minSize / w, minSize / h)
        w *= grow; h *= grow
        if h > 1 { h = 1; w = h * r }
        if w > 1 { w = 1; h = w / r }
        w = min(max(w, minSize), 1); h = min(max(h, minSize), 1)
        let x = min(max(0, cx - w / 2), 1 - w)
        let y = min(max(0, cy - h / 2), 1 - h)
        canvas.cropRect = CropRect(x: x, y: y, w: w, h: h)
    }

    func cycleAspect() {
        guard bulkOperation == nil else { return }
        let all = CropAspect.allCases
        let i = all.firstIndex(of: cropAspect) ?? 0
        cropAspect = all[(i + 1) % all.count]
        applyAspect()
    }

    // MARK: - Zoom / pan

    // resetZoom/zoomIn/zoomOut moved to CanvasState.

    // MARK: - Selection + filter

    func toggleSelection(_ date: String) {
        guard bulkOperation == nil else { return }
        if selectedDates.contains(date) { selectedDates.remove(date) } else { selectedDates.insert(date) }
    }

    func toggleCursorSelection() {
        guard let date = cursorDate else { return }
        toggleSelection(date)
    }

    func clearSelection() { guard bulkOperation == nil else { return }; selectedDates.removeAll() }

    func toggleInspector() {
        withAnimation(Motion.normal) { showInspector.toggle() }
    }

    func cycleFilter() {
        guard bulkOperation == nil else { return }
        filter = SessionFilter(rawValue: (filter.rawValue + 1) % SessionFilter.allCases.count) ?? .all
        if let cursor = cursorDate, !visibleSessions.contains(where: { $0.date == cursor }) {
            cursorDate = visibleSessions.first?.date
        }
    }

    /// WHY step-opens: moving the sidebar cursor also opens the session it
    /// lands on, so browsing sessions is one keypress per step instead of
    /// step-then-Enter. The `!= activeDate` guard keeps stepping a no-op when
    /// the target is already open (e.g. repeated steps at a clamped end);
    /// re-opening is cheap anyway (~5 ms + async decode that ImageLoader
    /// generation-cancels), so rapid stepping is safe. open() never moves
    /// focus, so pane 1 keeps the keys and you can keep stepping.
    func moveCursor(_ dir: NavDir) {
        guard bulkOperation == nil else { return }
        let rows = visibleSessions
        guard !rows.isEmpty else { return }
        guard let cursor = cursorDate, let i = rows.firstIndex(where: { $0.date == cursor }) else {
            cursorDate = rows.first?.date
            if let target = cursorDate, target != activeDate { open(date: target) }
            return
        }
        let next = dir == .next ? min(i + 1, rows.count - 1) : max(i - 1, 0)
        let target = rows[next].date
        cursorDate = target
        if target != activeDate { open(date: target) }
    }

    func openCursorSession() {
        guard bulkOperation == nil else { return }
        guard let date = cursorDate else { return }
        if date == activeDate { focusedPane = .image } else { open(date: date) }
    }

    // MARK: - External preview

    func openInPreview() {
        guard permitsOrdinaryIO(), bulkOperation == nil else { return }
        guard let url = currentPair?.jpg else { return }
        let preview = URL(fileURLWithPath: "/System/Applications/Preview.app")
        if FileManager.default.fileExists(atPath: preview.path) {
            NSWorkspace.shared.open([url], withApplicationAt: preview,
                                    configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    func revealInFinder() {
        guard permitsOrdinaryIO(), bulkOperation == nil else { return }
        guard let url = currentPair?.jpg else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Finalize

    func beginFinalizeCurrent() {
        guard let date = activeDate else { return }
        beginFinalize(date: date)
    }

    /// Synchronous native bulk APIs run on GCD, never on a blocked cooperative task.
    private nonisolated static func onNativeQueue<T>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do { continuation.resume(returning: try body()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func canStartBulk() -> Bool {
        guard bulkOperation == nil else { toastMessage("Wait for the file operation to finish"); return false }
        guard !cropMode else { toastMessage("Commit or cancel the crop draft first"); return false }
        return true
    }

    func beginFinalize(date: String) {
        guard canStartBulk(), modal == nil else { return }
        prepareFinalize(dates: [date], modal: .finalize(date: date))
    }

    func beginGlobalFinalize() {
        guard canStartBulk(), modal == nil else { return }
        let dates = selectedDates.isEmpty ? visibleSessions.map(\.date) : Array(selectedDates)
        guard !dates.isEmpty else { return }
        prepareFinalize(dates: dates.sorted(), modal: .globalFinalize)
    }

    private func prepareFinalize(dates: [String], modal expectedModal: Modal) {
        // Cancel the timer BEFORE validation: permissive browsing may have opened corrupt metadata.
        // Validate all targets before any outgoing save; never "repair" corrupt JSON by flushing it.
        persistTask?.cancel(); persistTask = nil
        let token = UUID(), capturedConfig = cfg, outgoing = activeDate, hooks = operationHooks
        pendingFinalize = PreparedFinalize(token: token, cfg: capturedConfig, dates: dates, modal: expectedModal)
        bulkOperation = .preparing(token)
        finalizeStats = []
        modal = expectedModal
        Task {
            do {
                _ = try await Self.onNativeQueue {
                    try hooks?.boundary?("summaryBefore", token)
                    let validationDates = Set(dates + (outgoing.map { [$0] } ?? []))
                    for date in validationDates { _ = try Finalize.summary(cfg: capturedConfig, date: date) }
                }
                guard preparationMatches(token) else { return }
                guard flushPersist(ownedBy: .preparing(token)) else { cancelPreparation(token); return }
                let pairs = try await Self.onNativeQueue {
                    let pairs = try dates.map { try Finalize.summarySnapshot(cfg: capturedConfig, date: $0) }
                    try hooks?.boundary?("summaryAfter", token)
                    return pairs
                }
                guard preparationMatches(token) else { return }
                finalizeStats = pairs.map(\.stats)
                pendingFinalize?.snapshots = Dictionary(uniqueKeysWithValues: pairs.map { ($0.snapshot.date, $0.snapshot) })
                pendingFinalize?.ready = true
                // Ownership remains held for the entire confirmation sheet lifetime.
            } catch {
                guard preparationMatches(token) else { return }
                cancelPreparation(token)
                fail("Could not read sessions: \(error.localizedDescription)")
            }
        }
    }

    private func preparationMatches(_ token: UUID) -> Bool {
        bulkOperation == .preparing(token) && pendingFinalize?.token == token &&
            pendingFinalize?.cfg == cfg && pendingFinalize?.modal == modal
    }
    private func cancelPreparation(_ token: UUID) {
        guard bulkOperation == .preparing(token) else { return }
        pendingFinalize = nil; finalizeStats = []; bulkOperation = nil; modal = nil
        drainDeferredRemoteUpdates()
    }

    func confirmFinalize() {
        guard let prepared = pendingFinalize, prepared.ready, preparationMatches(prepared.token), !cropMode else { return }
        let token = prepared.token, dates = prepared.dates, cfg = prepared.cfg
        let snapshots = prepared.snapshots
        let exportMode = cropExportMode, hooks = operationHooks
        bulkOperation = .finalize(token) // Transition first: modal dismissal cannot cancel native work.
        pendingFinalize = nil; modal = nil
        toastMessage("Finalizing…")
        Task {
            // Render the Immich copies of edited keepers first, while the inbox
            // sidecar still exists; Finalize removes it. A no-op unless the
            // owner configured an Immich target that this mode and Server sync
            // allow, and it never throws into Finalize. Progress and render
            // failures go to the same toast as the rest of Finalize, so this
            // wait is never silent.
            let edits = await ImmichUploads.shared.prepareEdits(dates: dates, cfg: cfg) { text in
                self.toastMessage(text)
            }
            do {
                let (result, failure) = try await Self.onNativeQueue {
                    try hooks?.boundary?("finalizeBefore", token)
                    var runHooks = hooks?.finalize ?? FinalizeHooks()
                    let existingPrepare = runHooks.prepare
                    runHooks.prepare = { preparation in
                        if let expected = snapshots[preparation.date], !expected.matches(preparation) {
                            throw FinalizeSafetyError(
                                "Session \(preparation.date) changed since Finalize was opened; please review and confirm again.")
                        }
                        try existingPrepare?(preparation)
                    }
                    // A later date failing must not orphan the dates already
                    // finalized: they still get their Immich rekey and enqueue.
                    let (result, failure) = try Finalize.runMultiPartial(
                        cfg: cfg, dates: dates, dump: cfg.finalize.exportJPGs, cropMode: exportMode, hooks: runHooks)
                    if failure == nil { try hooks?.boundary?("finalizeAfter", token) }
                    return (result, failure)
                }
                guard bulkOperation == .finalize(token) else { return }
                // Finalize may have suffixed a colliding archive name; key the
                // renders on the names it used before the upload reads them.
                // Renders of dates that did not finish have no archive names and
                // are discarded with their staging folders.
                let completed = result.completedDates
                await ImmichUploads.shared.attachEdits(edits, archivedNames: result.archivedNames, cfg: cfg)
                if let failure {
                    finishFileOperation(affected: Set(dates))
                    discardPreviews(Set(completed), cfg: cfg)
                    finalizeStats = []
                    if !completed.isEmpty { ImmichUploads.shared.enqueue(dates: completed, cfg: cfg) }
                    let done = completed.isEmpty ? "" : " after finalizing \(completed.joined(separator: ", "))"
                    fail("Finalize failed\(done): \(failure.localizedDescription)")
                    return
                }
                finishFileOperation(affected: Set(dates))
                discardPreviews(Set(dates), cfg: cfg)
                finalizeStats = []
                let retained = result.retainedFolders.isEmpty ? "" : " — retained: \(result.retainedFolders.joined(separator: ", "))"
                toastMessage("Finalized \(result.sessions) session(s) — \(result.archived) archived, \(result.trashed) trashed\(retained)\(Self.archiveEditNote(result))\(Self.editNote(edits))")
                // The archive now holds this run's keepers; Immich reads them in
                // the background when the owner configured a target. Nothing
                // is deleted or moved, and fixture/server-owned setups refuse.
                ImmichUploads.shared.enqueue(dates: dates, cfg: cfg)
            } catch {
                guard bulkOperation == .finalize(token) else { return }
                finishFileOperation(affected: Set(dates))
                finalizeStats = []
                fail("Finalize failed: \(error.localizedDescription)")
                // Nothing was archived under a confirmed name: drop the staged renders.
                await ImmichUploads.shared.attachEdits(edits, archivedNames: [:], cfg: cfg)
            }
        }
    }

    /// The archive half of the Finalize toast: edited keepers archived as their
    /// crop/tilt/rotation, and those whose render failed so the uncropped
    /// original was archived instead — never silent, because the RAW is then
    /// the only copy of the edit (`docs/CORE-SPEC.md` §7).
    private static func archiveEditNote(_ result: FinalizeResult) -> String {
        var parts: [String] = []
        if result.archivedEdits > 0 { parts.append("\(result.archivedEdits) edit(s) archived") }
        if result.editFallbacks > 0 { parts.append("\(result.editFallbacks) edit(s) kept as original") }
        return parts.isEmpty ? "" : " · " + parts.joined(separator: ", ")
    }

    /// The Immich half of the Finalize toast: what the render pass made or could
    /// not make, so an edited keeper whose render failed is never silent.
    private static func editNote(_ edits: ImmichUploads.EditRenderSummary) -> String {
        var parts: [String] = []
        if edits.rendered > 0 { parts.append("\(edits.rendered) edit(s) rendered for Immich") }
        if edits.failed > 0 { parts.append("\(edits.failed) Immich edit(s) could not be rendered") }
        return parts.isEmpty ? "" : " · " + parts.joined(separator: ", ")
    }

    private var knownSessionDates: Set<String> {
        Set(sessions.map(\.date) + undoStack.map(\.date) + redoStack.map(\.date) + (activeDate.map { [$0] } ?? []))
    }

    /// Dispose stale references/timers while still owned; only then release and reload actual partial state.
    private func finishFileOperation(affected: Set<String>) {
        let reopen = activeDate
        persistTask?.cancel(); persistTask = nil
        undoStack.removeAll { affected.contains($0.date) }
        redoStack.removeAll { affected.contains($0.date) }
        if let date = activeDate, affected.contains(date) { clearActiveSession() }
        // Invalidate pixel caches so a reused inbox filename after Finalize or
        // Ingest can never show the previous capture's pixels.
        imageLoader.invalidate()
        thumbs.clear()
        selectedDates.subtract(affected)
        bulkOperation = nil
        // Ingest, pair repair, finalize and empty-cleanup all change what the
        // session folders hold, so the last server report no longer describes
        // them; the pass that runs next reports again.
        ServerSync.shared.invalidateStatuses()
        reloadLibrary()
        if let reopen, sessions.contains(where: { $0.date == reopen }) { open(date: reopen) }
        else if activeDate == nil, let first = sessions.first { open(date: first.date) }
        drainDeferredRemoteUpdates()
    }

    // MARK: - Phone previews

    /// Warm the phone preview cache for freshly ingested sessions in the
    /// background so the first phone request is instant. Low QoS and
    /// cancellable; nothing here touches the UI path.
    private func warmPreviews(_ dates: [String], cfg: PCConfig) {
        for date in dates {
            guard let pairs = try? Library.pairs(cfg: cfg, date: date), !pairs.isEmpty else { continue }
            previewWarmTasks[date]?.cancel()
            previewWarmTasks[date] = PreviewStore.warm(cfg: cfg, date: date, pairs: pairs)
        }
    }

    /// A finalized session has no photos left: stop any warm-up that would
    /// recreate its cache, then drop the cache.
    private func discardPreviews(_ dates: Set<String>, cfg: PCConfig) {
        for date in dates {
            previewWarmTasks.removeValue(forKey: date)?.cancel()
            try? PreviewStore.remove(cfg: cfg, date: date)
        }
    }

    // MARK: - Empty session cleanup

    /// Existing leftovers: inbox folders that now hold only their sidecar.
    /// Refused in fixture mode and while any bulk file operation runs, like
    /// every other file-changing action. The listing is exact — sessions with
    /// extra files are never offered — and removal re-verifies each folder.
    func beginRemoveEmptySessions(date: String? = nil) {
        guard permitsOrdinaryIO(), canStartBulk(), modal == nil else { return }
        let dates = sessions.filter { $0.total == 0 && (date == nil || $0.date == date) }.map(\.date)
        let capturedConfig = cfg
        emptySessionRequest &+= 1
        let request = emptySessionRequest
        Task {
            let candidates = (try? await Self.onNativeQueue {
                Finalize.emptySessions(cfg: capturedConfig, dates: dates)
            }) ?? []
            // Only the latest scan may open the sheet; an older, slower one
            // would offer a stale candidate set.
            guard request == self.emptySessionRequest,
                  self.bulkOperation == nil, self.modal == nil, self.cfg == capturedConfig else { return }
            self.emptySessionCandidates = candidates
            guard !candidates.isEmpty else { self.toastMessage("No empty sessions to remove"); return }
            self.modal = .removeEmptySessions
        }
    }

    func confirmRemoveEmptySessions() {
        guard permitsOrdinaryIO(), canStartBulk(), modal == .removeEmptySessions,
              !emptySessionCandidates.isEmpty else { return }
        let candidates = emptySessionCandidates, dates = emptySessionDates
        if persistTask != nil, let activeDate, !dates.contains(activeDate), !flushPersist() { return }
        let token = UUID()
        bulkOperation = .emptyCleanup(token)
        modal = nil
        toastMessage("Removing empty sessions…")
        Task {
            let removed = (try? await Self.onNativeQueue { Finalize.removeEmptySessions(candidates) }) ?? []
            guard bulkOperation == .emptyCleanup(token) else { return }
            finishFileOperation(affected: Set(dates))
            toastMessage(removed.count == dates.count
                         ? "Removed \(removed.count) empty session\(removed.count == 1 ? "" : "s")"
                         : "Removed \(removed.count) of \(dates.count) empty sessions")
        }
    }

    // MARK: - Ingest

    /// Shared entry guard, before even sidecar flush, card detection or external app access.
    private func permitsOrdinaryIO() -> Bool {
        guard !fixtureMode else { toastMessage("Unavailable in disposable fixture mode"); return false }
        return true
    }

    func beginIngest() {
        guard permitsOrdinaryIO(), canStartBulk(), modal == nil, flushPersist() else { return }
        ingestProgress = IngestProgress()
        modal = .ingest
        Task {
            let cards = (try? await Self.onNativeQueue { Ingest.detectSDCards() }) ?? []
            guard self.modal == .ingest else { return }
            self.detectedCards = cards
            if self.ingestSource.isEmpty, let first = cards.first { self.ingestSource = first.path }
        }
    }

    func startIngest() {
        guard permitsOrdinaryIO(), canStartBulk(), modal == nil || modal == .ingest, flushPersist() else { return }
        let token = UUID(), cfg = cfg, hooks = operationHooks
        let source = ingestSource.trimmingCharacters(in: .whitespacesAndNewlines)
        bulkOperation = .ingest(token)
        ServerSync.shared.setIngesting(true)
        var progress = IngestProgress(); progress.running = true; ingestProgress = progress
        let throttle = ProgressThrottle()
        let publish: @Sendable (IngestProgress) -> Void = { [weak self] p in
            guard throttle.observe(p) else { return }
            Task { @MainActor in self?.acceptIngestProgress(p, token: token) }
        }
        Task {
            defer { ServerSync.shared.setIngesting(false) }
            // Capture authoritative callback totals even if MainActor publications are throttled/queued.
            let outcome: Result<IngestResult, Error>
            do {
                outcome = .success(try await Self.onNativeQueue {
                    hooks?.ingestPublisher?(token, publish)
                    try hooks?.boundary?("ingestBefore", token)
                    let result = try Ingest.run(cfg: cfg, source: source.isEmpty ? nil : URL(fileURLWithPath: source), onProgress: publish)
                    try hooks?.boundary?("ingestAfter", token)
                    return result
                })
            } catch { outcome = .failure(error) }
            guard bulkOperation == .ingest(token) else { return }
            var terminal = throttle.snapshot()
            terminal.running = false; terminal.done = true
            switch outcome {
            case .success(let result):
                terminal.copied = result.copied; terminal.skipped = result.skipped; terminal.error = nil
                terminal.total = max(terminal.total, result.copied + result.skipped)
                ingestProgress = terminal
                // Ingest can add to any date: old pair lists/undo references must be reloaded, not saved.
                finishFileOperation(affected: knownSessionDates)
                warmPreviews(result.folders, cfg: cfg)
                ServerSync.shared.request()
                toastMessage("Ingested \(result.copied) files into \(result.folders.count) session(s)")
            case .failure(let error):
                terminal.error = error.localizedDescription; ingestProgress = terminal
                finishFileOperation(affected: knownSessionDates)
            }
        }
    }

    private func acceptIngestProgress(_ p: IngestProgress, token: UUID) {
        guard bulkOperation == .ingest(token), !ingestProgress.done,
              p.copied >= ingestProgress.copied, p.skipped >= ingestProgress.skipped,
              p.total >= ingestProgress.total else { return }
        var live = p
        // Callback completion is not authoritative native completion; retain ownership until return/drain.
        live.running = true; live.done = false
        ingestProgress = live
    }

    // MARK: - RAW pair repair

    func checkPairing() { planPairRepair(interactive: false) }
    func repairPairingInteractive() { planPairRepair(interactive: true) }

    private func planPairRepair(interactive: Bool) {
        guard permitsOrdinaryIO(), canStartBulk(), modal == nil, flushPersist() else { return }
        let token = UUID(), cfg = cfg, hooks = operationHooks
        bulkOperation = .repair(token)
        Task {
            do {
                let report = try await Self.onNativeQueue {
                    try hooks?.boundary?("repairPlan", token)
                    return PairRepair.plan(cfg: cfg)
                }
                guard bulkOperation == .repair(token) else { return }
                guard interactive, report.renamed > 0, modal == nil else {
                    bulkOperation = nil
                    toastMessage(report.renamed == 0 ? "RAW pairing OK — nothing to repair" : "\(report.renamed) RAW files can be re-paired (:R to repair)")
                    return
                }
                confirmPairRepair(report, token: token, cfg: cfg)
            } catch {
                guard bulkOperation == .repair(token) else { return }
                bulkOperation = nil; fail("Repair planning failed: \(error.localizedDescription)")
            }
        }
    }

    private func confirmPairRepair(_ report: RepairReport, token: UUID, cfg: PCConfig) {
        guard bulkOperation == .repair(token), modal == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Re-pair \(report.renamed) RAW files?"
        alert.informativeText = "Renames misnamed RAW files when the matching JPG exists and the target is free. Originals are not modified or deleted."
        alert.addButton(withTitle: "Re-pair"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { bulkOperation = nil; return }
        guard bulkOperation == .repair(token) else { return }
        executePairRepair(token: token, cfg: cfg)
    }

    func applyPairRepair() {
        guard permitsOrdinaryIO(), canStartBulk(), modal == nil, flushPersist() else { return }
        let token = UUID()
        bulkOperation = .repair(token)
        executePairRepair(token: token, cfg: cfg)
    }

    private func executePairRepair(token: UUID, cfg: PCConfig) {
        let affected = knownSessionDates, hooks = operationHooks
        Task {
            do {
                let report = try await Self.onNativeQueue {
                    try hooks?.boundary?("repairBefore", token)
                    let report = try PairRepair.apply(cfg: cfg, logDirectory: hooks?.repairLogDirectory)
                    try hooks?.boundary?("repairAfter", token)
                    return report
                }
                guard bulkOperation == .repair(token) else { return }
                finishFileOperation(affected: affected)
                toastMessage("Re-paired \(report.renamed) RAW files")
            } catch {
                guard bulkOperation == .repair(token) else { return }
                finishFileOperation(affected: affected)
                fail("Repair failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Command mode

    func enterCommandMode() {
        commandMode = true
        commandBuffer = ""
    }

    func exitCommandMode() {
        commandMode = false
        commandBuffer = ""
    }

    func runCommand() {
        let cmd = commandBuffer
        exitCommandMode()
        switch cmd {
        case "f": beginFinalizeCurrent()
        case "F": beginGlobalFinalize()
        case "i": beginIngest()
        case "I": toggleInspector()
        case "c": enterCropMode()
        case "R": repairPairingInteractive()
        case "q": if prepareForTermination() { NSApp.terminate(nil) }
        case "w": saveAndClose()
        default:
            if !cmd.isEmpty { toastMessage("Unknown command: :\(cmd)") }
        }
    }

    func prepareForTermination() -> Bool {
        guard permitsTermination else { toastMessage("Wait for the file operation to finish"); return false }
        return flushPersist()
    }

    func saveAndClose() {
        guard bulkOperation == nil, flushPersist() else { return }
        NSApp.keyWindow?.performClose(nil)
    }

    // MARK: - Feedback

    func toastMessage(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.toast = nil }
        }
    }

    func fail(_ message: String) {
        errorMessage = message
        toastMessage(message)
    }

    // MARK: - Keyboard dispatch

    /// Returns true when the key was consumed.
    func handle(_ key: KeyEvent) -> Bool {
        // Modal sheets always take priority so Cmd-Z or a hidden command buffer
        // can never mutate the background session while a sheet is open.
        if let modal { return handleModalKey(key, modal: modal) }
        if key.command {
            guard key.chars == "z" else { return false }
            if key.shift { redo() } else { undo() }
            return true
        }
        if commandMode { return handleCommandKey(key) }
        if cropMode { return handleCropKey(key) }
        return handleGlobalKey(key)
    }

    private func handleModalKey(_ key: KeyEvent, modal: Modal) -> Bool {
        switch modal {
        case .help:
            if key.isEscape || key.chars == "?" { self.modal = nil; return true }
            return false
        case .guide:
            // Esc closes the guide; `?` jumps straight to the Controls sheet.
            if key.isEscape { self.modal = nil; return true }
            if key.chars == "?" { self.modal = .help; return true }
            return false
        case .finalize, .globalFinalize:
            if key.chars == "y" || key.isReturn { confirmFinalize(); return true }
            if key.chars == "n" || key.isEscape { self.modal = nil; return true }
            return false
        case .removeEmptySessions:
            if key.chars == "y" || key.isReturn { confirmRemoveEmptySessions(); return true }
            if key.chars == "n" || key.isEscape { self.modal = nil; return true }
            return false
        case .ingest:
            if key.isEscape && !ingestProgress.running { self.modal = nil; return true }
            return false
        }
    }

    private func handleCommandKey(_ key: KeyEvent) -> Bool {
        if key.isEscape { exitCommandMode(); return true }
        if key.isReturn { runCommand(); return true }
        if key.isDelete {
            if !commandBuffer.isEmpty { commandBuffer.removeLast() }
            return true
        }
        if key.chars.count == 1 {
            commandBuffer += key.shift ? key.chars.uppercased() : key.chars
        }
        return true
    }

    private func handleCropKey(_ key: KeyEvent) -> Bool {
        guard bulkOperation == nil else { return true }
        // While the tilt slider has focus, arrows adjust tilt, not the crop.
        if tiltFocused, let dir = key.arrow {
            let d: Double = dir == .left || dir == .up ? -1 : 1
            nudgeTilt(key.shift ? d : d / 4)
            return true
        }
        let step: Double = key.shift ? 0.02 : 0.005
        switch key.arrow {
        case .left:
            canvas.cropRect.x = max(0, canvas.cropRect.x - step)
            return true
        case .right:
            canvas.cropRect.x = min(1 - canvas.cropRect.w, canvas.cropRect.x + step)
            return true
        case .up:
            canvas.cropRect.y = max(0, canvas.cropRect.y - step)
            return true
        case .down:
            canvas.cropRect.y = min(1 - canvas.cropRect.h, canvas.cropRect.y + step)
            return true
        case nil: break
        }

        switch key.chars {
        case "h": canvas.cropRect.x = max(0, canvas.cropRect.x - step); return true
        case "l": canvas.cropRect.x = min(1 - canvas.cropRect.w, canvas.cropRect.x + step); return true
        case "k": canvas.cropRect.y = max(0, canvas.cropRect.y - step); return true
        case "j": canvas.cropRect.y = min(1 - canvas.cropRect.h, canvas.cropRect.y + step); return true
        case "a": cycleAspect(); return true
        case "r": resetCrop(); return true
        case "p": showCroppedPreview.toggle(); return true
        case ",": nudgeTilt(key.shift ? -1 : -0.25); return true
        case ".": nudgeTilt(key.shift ? 1 : 0.25); return true
        case "t": resetTilt(); return true
        default: break
        }

        if key.isReturn { commitCrop(); return true }
        if key.isEscape { cancelCrop(); return true }
        return false
    }

    private func handleGlobalKey(_ key: KeyEvent) -> Bool {
        // Command entry
        if key.chars == ":" { enterCommandMode(); return true }

        switch key.chars {
        case "z": mark(.keep); return true
        case "x": mark(.reject); return true
        case "o": openInPreview(); return true
        case "c": enterCropMode(); return true
        case "?": modal = .help; return true
        case "f": revealInFinder(); return true
        case "+", "=": canvas.zoomIn(); return true
        case "-": canvas.zoomOut(); return true
        case "0": canvas.resetZoom(); return true
        default: break
        }

        if key.isEscape {
            // On the open session's own sidebar row Esc only leaves command mode.
            let onOpenRow = activeDate != nil && activeDate == cursorDate && focusedPane == .sessions
            if !selectedDates.isEmpty { clearSelection() }
            else if !onOpenRow { modal = nil }
            commandMode = false
            return true
        }
        if key.isTab {
            if focusedPane == .sessions { cycleFilter() }
            else { focusedPane = Pane(rawValue: (focusedPane.rawValue % 4) + 1) ?? .sessions }
            return true
        }
        if let pane = Int(key.chars), let p = Pane(rawValue: pane) {
            focusedPane = p
            return true
        }
        if key.isSpace {
            if focusedPane == .sessions { toggleCursorSelection(); return true }
            return false
        }
        if key.isReturn {
            if focusedPane == .sessions { openCursorSession(); return true }
            return false
        }

        // Arrow keys supplement j/k. Horizontal arrows always move through
        // photos; vertical arrows move through sessions when the sidebar is
        // focused, otherwise through photos. Crop mode handles its own arrows
        // above, before reaching this global map.
        switch key.arrow {
        case .left: nav(.prev); return true
        case .right: nav(.next); return true
        case .up:
            focusedPane == .sessions ? moveCursor(.prev) : nav(.prev)
            return true
        case .down:
            focusedPane == .sessions ? moveCursor(.next) : nav(.next)
            return true
        case nil: break
        }

        switch key.chars {
        case "j":
            focusedPane == .sessions ? moveCursor(.next) : nav(.next, skipDecided: key.shift)
            return true
        case "k":
            focusedPane == .sessions ? moveCursor(.prev) : nav(.prev, skipDecided: key.shift)
            return true
        default: return false
        }
    }
}

/// Rate-limits main-thread progress publication from the ingest copy loop.
/// Progress callbacks may arrive concurrently from ingest copy workers.
private final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    private var latest = IngestProgress()

    /// Collect every callback under the same lock, even when its UI publication is throttled.
    func observe(_ p: IngestProgress) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard p.copied >= latest.copied, p.skipped >= latest.skipped, p.total >= latest.total else { return false }
        latest = p
        let now = Date()
        guard p.done || now.timeIntervalSince(last) >= 0.15 else { return false }
        last = now
        return true
    }
    func snapshot() -> IngestProgress { lock.lock(); defer { lock.unlock() }; return latest }
}
