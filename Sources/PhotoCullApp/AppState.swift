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

enum AdvanceMode: String, CaseIterable {
    case next = "Next photo"
    case remaining = "Next undecided"
    case stay = "Stay on photo"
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

    /// The library this window culls, behind `LibraryClient`
    /// (docs/ARCHITECTURE.md §4.1): every session, decision and edit comes from
    /// it, every write goes to it as one stamped batch, and another writer's
    /// change arrives on its stream. Nothing here reads or writes a
    /// `.photocull.json` sidecar any more; the store is the authority.
    ///
    /// Nil only when the client could not be built (a library root this mode may
    /// not open): the app then shows the failure instead of guessing at files.
    private(set) var client: LibraryClient?
    /// Set by the entry point (and kept current by the Home Server switch):
    /// this window culls a Home Server's library, so folder-level actions and
    /// this Mac's JPG/crop exports do not apply — the server owns the folders and
    /// renders its own edited keepers (docs/ARCHITECTURE.md §4.2). Published:
    /// Settings, the menus and the Finalize sheet change with it.
    @Published var isHomeServer = false
    /// Folder name -> the store's opaque session id. The sidebar keeps the folder
    /// name as its key (it is what the owner sees), so this is the one
    /// translation the UI needs.
    private(set) var sessionIDs: [String: String] = [:]
    /// Bumped per list refresh: a slower, older load never overwrites a newer one.
    private var libraryEpoch = 0
    enum SessionListState {
        case loading, ready, failed

        var notice: String? {
            switch self {
            case .loading: return "Loading sessions…"
            case .failed: return "Sessions unavailable"
            case .ready: return nil
            }
        }
    }
    @Published private(set) var sessionListState: SessionListState = .loading
    /// Set by the app entry point: the Mac's one Immich uploader, kicked after a
    /// finalize committed its queue rows. Nil in the headless checks.
    var immichDidQueue: (() -> Void)?
    /// Set by the entry point: the Immich queue of whichever library this window
    /// culls — the Mac's own uploader in Local mode, the Home Server's
    /// `/api/immich/*` in Home Server mode. Nil in the headless checks.
    var immichQueueSource: ImmichQueueSource? {
        didSet {
            immichQueue = nil
            refreshImmichQueue()
        }
    }
    /// Set by the entry point: reads the Home Server connection and upload state
    /// for the toolbar. Answers nil while this Mac's own library is open.
    var serverStatusSource: (() async -> ServerStatus?)?
    /// The queue as last read; nil while unknown or when the library has no
    /// Immich uploader at all.
    @Published private(set) var immichQueue: ImmichQueueSummary?
    /// Guards queue reads: only the newest answer is adopted.
    private var immichEpoch = 0
    /// A status read for the current epoch has not answered yet.
    private var immichReadInFlight = false

    // MARK: Active session

    @Published var activeDate: String?
    @Published var pairs: [FilePair] = []
    @Published var index: Int = 0
    /// Bumped whenever the (reference-typed) Session mutates, to force redraws.
    @Published var revision: Int = 0
    @Published private(set) var sessionOpenEpoch = 0
    @Published var info = PhotoInfo()
    /// The open session as the library last served it: decisions, crops, tilts
    /// and rotations with their stamps. A value holder for drawing and for the
    /// edit diff a write needs, never a file or a change stream of its own.
    private var session: Session?
    /// The open session's store id, and the `rev` this view already holds, so our
    /// own write's echo on the change stream does not trigger a refetch.
    private(set) var openSessionID: String?
    private var openRev: Int64 = 0
    /// Guards the open session's loads: only the newest answer is adopted.
    private var openToken = 0
    /// In-flight session load task; cancelled immediately when switching sessions.
    private var openTask: Task<Void, Never>?
    /// True while a newly selected session's initial snapshot is being fetched.
    @Published private(set) var isOpeningSession = false
    /// Total photos reported for the active session, so empty-preview failures
    /// never masquerade as an empty session ("no JPG files").
    @Published private(set) var openSessionTotal = 0
    /// The open session's photo rows by stem: the cached EXIF summary lives here.
    private var photoRecords: [String: PhotoRecord] = [:]
    /// Cached `PhotoInfo` per display URL so stepping through a session avoids
    /// repeated synchronous EXIF reads on the main thread.
    private var exifCache: [URL: PhotoInfo] = [:]
    private var exifPrefetchTask: Task<Void, Never>?
    /// Home Server mode: original fetches in flight (1:1 zoom, Preview), shared
    /// by every caller asking for the same photo of the same client, so a zoom
    /// burst asks once and a Preview during a zoom download still opens. Only
    /// in-flight work is shared: each new request goes through the client's own
    /// validated cache lookup.
    private var originalFetches: [OriginalKey: Task<URL?, Never>] = [:]
    private struct OriginalKey: Hashable {
        let generation: Int
        let sessionID: String
        let stem: String
    }
    /// Bumped per client swap: a fetch started against an older client is obsolete.
    private var clientGeneration = 0
    /// The session a file operation must open again once the list is refetched
    /// (a finalize that failed after some files moved, an ingest).
    private var pendingReopen: String?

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
                scheduleLibraryRefresh()
            }
        }
    }
    @Published var showInspector = false
    @Published var advanceMode: AdvanceMode = .next
    var canUndoEdit: Bool { !undoStack.isEmpty }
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
    var canRemoveEmptySessions: Bool {
        !fixtureMode && !isHomeServer && bulkOperation == nil && modal == nil && !cropMode
    }
    /// Applies the `[finalize]` default until the finalize sheet overrides it.
    enum BulkOperation: Equatable { case preparing(UUID), finalize(UUID), ingest(UUID), repair(UUID), emptyCleanup(UUID) }
    @Published private(set) var bulkOperation: BulkOperation?
    private struct PreparedFinalize {
        let token: UUID, cfg: PCConfig, dates: [String], modal: Modal
        var ready = false
        /// The sessions the sheet was opened for, in the store's ids.
        var ids: [String] = []
        /// Folder name -> what the owner reviewed: the consent baseline the
        /// finalize must still match, or it refuses with nothing moved.
        var snapshots: [String: FinalizeConsentSnapshot] = [:]
    }
    private var pendingFinalize: PreparedFinalize?
    /// Instance-local native barriers/callback capture. Never selected through config or environment.
    ///
    /// `finalize` is the Core seam the *client* runs Finalize with, not one this
    /// window applies: whoever builds the client for a check passes it there
    /// (see `makeClient`), because moving files is the library's work now.
    struct OperationHooks {
        var boundary: ((String, UUID) throws -> Void)?
        var finalize = FinalizeHooks()
        var repairLogDirectory: URL?
        var ingestPublisher: ((UUID, @escaping @Sendable (IngestProgress) -> Void) -> Void)?
    }
    private let operationHooks: OperationHooks?
    /// Set once in `init`: builds the client for a config (see `makeClient`).
    private var makeClient: ((PCConfig) throws -> LibraryClient)?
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
    /// The library's change stream for the life of this state: a phone write and
    /// a Mac write both arrive here instead of a 1 s sidecar poll.
    private var streamTask: Task<Void, Never>?
    /// Debounced list refresh after a change to a session this window does not
    /// have open (a phone flushes bursts of edits).
    private var refreshTask: Task<Void, Never>?
    /// The window's writes, in order, each with the client it was written
    /// against and the fields it has not seen acknowledged yet (see
    /// `LibraryWriteQueue`). Nothing cancels an in-flight batch, not even
    /// `deinit`: a decision already sent must still land.
    private let writeQueue = LibraryWriteQueue()
    /// What each in-flight batch owes this window once the store answers.
    private var writeContexts: [Int: WriteContext] = [:]
    /// Monotonic token per batch; an ordinary edit's token is also its undo
    /// entry's id, so a refused write can drop that entry.
    private var nextWriteToken = 0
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

    /// - Parameters:
    ///   - makeClient: builds the library client for a config. Called again when
    ///     Settings repoints the library, because a client never changes its
    ///     library underneath the UI. The entry point supplies the mode-gated
    ///     `LocalLibraryClient`; the headless checks supply a test-local client
    ///     (they compile against Core only, which is where the protocol lives).
    init(cfg: PCConfig? = nil,
         makeClient: @escaping (PCConfig) throws -> LibraryClient,
         initializeAppearance: Bool = true,
         openInitialSession: Bool = true, operationHooks: OperationHooks? = nil,
         fixtureMode: Bool = false) {
        precondition(!fixtureMode || cfg != nil, "Fixture AppState requires explicit validated config")
        self.fixtureMode = fixtureMode
        self.operationHooks = operationHooks
        self.makeClient = makeClient
        let resolved = cfg ?? PCConfig.load()
        self.cfg = resolved
        cropExportMode = self.cfg.finalize.cropExportMode
        if initializeAppearance && !fixtureMode {
            let saved = AppDefaults.store.string(forKey: Self.appearanceKey) ?? "system"
            appearance = AppAppearance(rawValue: saved) ?? .system
            applyAppearance()
        }
        var clientFailure: String?
        do {
            self.client = try makeClient(resolved)
        } catch {
            self.client = nil
            clientFailure = "Could not open the library: \(error.localizedDescription)"
        }
        // The queue's one answer path, on the main actor: a finished batch is
        // merged into the view here, or rolls its own fields back.
        writeQueue.onOutcome = { [weak self] outcome in self?.applyWrite(outcome) }

        // No SD-card scan here: `detectSDCards` stats /Volumes/*/DCIM, and a
        // stale network mount can stall the first frame for seconds.
        // `beginIngest` detects (and defaults `ingestSource`) when needed.
        reloadLibrary(openFirst: openInitialSession)
        startChangeStream()
        if let clientFailure { sessionListState = .failed; fail(clientFailure) }
    }

    /// Headless checks create and drop many AppStates: stop their tasks so a
    /// released instance leaves nothing running behind it.
    deinit {
        toastTask?.cancel()
        streamTask?.cancel()
        refreshTask?.cancel()
        // Deliberately no `writeQueue` cancellation: a batch already on its way
        // to the library is not this window's to discard.
        for task in previewWarmTasks.values { task.cancel() }
    }

    // MARK: - Live changes

    /// One subscription to the library's change stream, for the life of this
    /// state. A phone write (the embedded server shares the same store, and in
    /// App mode the same bus) and a Mac write both arrive here, which is what
    /// replaces the 1 s sidecar poll.
    private func startChangeStream() {
        guard let client else { return }
        streamTask?.cancel()
        streamTask = Task { [weak self] in
            for await change in client.changes() {
                guard let self, !Task.isCancelled else { return }
                self.accept(change)
            }
        }
    }

    /// Handle one notification. This is never data: a change for the open
    /// session refetches only when this view is behind its `rev`, and `.resync`
    /// says the stream dropped changes, so everything is refetched. The `rev`
    /// check is an economy, not the correctness rule: a local write's own echo
    /// costs nothing only because it is already merged
    /// (`LibraryWriteQueue.merge`), so an echo that did get refetched would
    /// still not undo a pending edit.
    private func accept(_ change: LibraryChange) {
        switch change {
        case let .sessionChanged(id, rev):
            if id == openSessionID {
                guard rev > openRev else { return }
                refetchOpenSession()
            } else {
                // A known row changed elsewhere (a phone), or an id this window
                // has never seen (an ingest, a phone upload): the list is what
                // needs refetching, debounced because edits arrive in bursts.
                scheduleLibraryRefresh()
            }
        case let .sessionFinalized(id):
            sessionIDs = sessionIDs.filter { $0.value != id }
            if id == openSessionID { clearActiveSession() }
            reloadLibrary()
        case .uploadProgress:
            // The sidebar counts come from the list; nothing here shows the
            // per-file upload badge yet.
            break
        case let .immichChanged(pending, failed):
            guard immichQueueSource != nil else { break }
            let known = immichQueue
            // No failures: no details to fetch.
            immichQueue = ImmichQueueSummary(pending: Int(pending), failed: Int(failed),
                                             failures: failed == 0 ? [] : known?.failures ?? [])
            // Every event outdates a read still in flight, even when only the
            // pending count moved: an older answer must not restore old counts.
            // A read is still needed when the failed rows changed or the
            // outdated one was fetching them, so start a fresh one (it bumps
            // the epoch itself); otherwise just invalidate.
            if failed > 0, Int(failed) != known?.failed || immichReadInFlight {
                refreshImmichQueue()
            } else {
                immichEpoch &+= 1
                immichReadInFlight = false
            }
        case .resync:
            reloadLibrary()
            refetchOpenSession()
            refreshImmichQueue()
        }
    }

    // MARK: - Immich queue

    /// Read the queue's depth and failed rows again.
    func refreshImmichQueue() {
        immichEpoch &+= 1
        let epoch = immichEpoch, generation = clientGeneration
        guard let source = immichQueueSource else {
            immichQueue = nil
            immichReadInFlight = false
            return
        }
        immichReadInFlight = true
        Task { [weak self] in
            do {
                let summary = try await source.status()
                // Adopted only for the client it was read from, and only when no
                // newer read or queue event came since.
                guard let self, self.immichEpoch == epoch,
                      self.clientGeneration == generation else { return }
                self.immichReadInFlight = false
                self.immichQueue = summary
            } catch {
                if let self, self.immichEpoch == epoch { self.immichReadInFlight = false }
                // Unreachable for now: keep the last queue *of this client*
                // (a swap already cleared the previous client's).
            }
        }
    }

    /// Requeue every failed Immich upload of this library.
    func retryImmich() {
        guard permitsOrdinaryIO(), let source = immichQueueSource else { return }
        Task { [weak self] in
            do {
                let count = try await source.retry()
                self?.toastMessage(count == 0 ? "No failed Immich uploads to retry"
                                              : "Retrying \(count) Immich upload(s)")
            } catch {
                self?.fail("Could not retry Immich uploads: \(error.localizedDescription)")
            }
            self?.refreshImmichQueue()
        }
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

    /// Refetch the session list. The client reconciles the inbox against the
    /// store first (disk is truth for which photos exist), so this is the one
    /// place a folder the owner added or removed is noticed.
    func reloadLibrary(openFirst: Bool = false) {
        guard bulkOperation == nil, let client else { return }
        libraryEpoch &+= 1
        let epoch = libraryEpoch
        if sessions.isEmpty || sessionListState == .failed { sessionListState = .loading }
        Task { [weak self] in
            do {
                let list = try await client.sessions()
                guard let self, self.libraryEpoch == epoch else { return }
                self.sessionListState = .ready
                self.applyLibrary(list, openFirst: openFirst)
            } catch {
                guard let self, self.libraryEpoch == epoch else { return }
                self.sessionListState = .failed
                self.fail("Could not read the library: \(error.localizedDescription)")
            }
        }
    }

    /// Adopt a freshly listed library: rows keyed by folder name (what the owner
    /// sees), counts and the crop badge straight from the store's rollup.
    private func applyLibrary(_ list: [LibrarySessionSummary], openFirst: Bool) {
        // A bulk operation owns the window: it refetches when it releases, and a
        // list read that started before it must not swap the frozen UI.
        guard bulkOperation == nil else { return }
        sessionIDs = Dictionary(list.map { ($0.session.folderName, $0.session.id) },
                                uniquingKeysWith: { first, _ in first })
        sessions = list.map { summary in
            SessionRow(date: summary.session.folderName,
                       total: summary.counts.total,
                       keep: summary.counts.keep,
                       reject: summary.counts.reject,
                       undecided: summary.counts.undecided,
                       status: Self.folderStatus(summary.counts),
                       cropped: summary.counts.cropped)
        }
        .sorted { $0.date > $1.date }
        if let active = activeDate, !sessions.contains(where: { $0.date == active }) {
            clearActiveSession()
        }
        if cursorDate == nil || !sessions.contains(where: { $0.date == cursorDate }) {
            cursorDate = activeDate ?? sessions.first?.date
        }
        if let pending = pendingReopen {
            pendingReopen = nil
            if sessions.contains(where: { $0.date == pending }) { open(date: pending) }
            else if let first = sessions.first { open(date: first.date) }
        } else if openFirst, activeDate == nil, let first = sessions.first {
            open(date: first.date)
        } else if activeDate != nil, session == nil {
            // The list caught up after an open asked for a session it did not
            // know yet (a folder this run just made): open it now.
            loadOpenSession(fresh: true)
        }
    }

    private static func folderStatus(_ counts: SessionCullCounts) -> FolderStatus {
        if counts.total == 0 { return .empty }
        if counts.keep + counts.reject == 0 { return .unstarted }
        return counts.undecided == 0 ? .complete : .inProgress
    }

    private func clearActiveSession() {
        openToken += 1
        openTask?.cancel()
        openTask = nil
        isOpeningSession = false
        openSessionTotal = 0
        activeDate = nil
        pairs = []
        session = nil
        openSessionID = nil
        openRev = 0
        photoRecords = [:]
        exifCache.removeAll(keepingCapacity: true)
        exifPrefetchTask?.cancel()
        exifPrefetchTask = nil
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
        // config.toml and its folders are this Mac's library: a Home Server
        // window must not create local folders or save local settings.
        guard !isHomeServer else { toastMessage("Settings for this Mac’s library apply in Local mode"); return false }
        guard bulkOperation == nil else { toastMessage("Wait for the file operation to finish"); return false }
        guard !cropMode else { toastMessage("Commit or cancel the crop draft first"); return false }
        guard modal != .removeEmptySessions else { return false }
        if let problem = new.validate().first { fail(problem); return false }
        var applied = new
        applied.paths.inbox = PCConfig.expandHome(applied.paths.inbox)
        applied.paths.archive = PCConfig.expandHome(applied.paths.archive)
        applied.paths.dump = PCConfig.expandHome(applied.paths.dump)
        // A new library is a new client: a client never changes the library it
        // serves underneath the UI. Built before the file is saved, so a refused
        // root leaves both the running window and the config on disk alone.
        var nextClient: LibraryClient?
        if let makeClient {
            do { nextClient = try makeClient(applied) }
            catch {
                fail("Could not open the new library: \(error.localizedDescription)")
                return false
            }
        }
        do {
            for path in [applied.paths.inbox, applied.paths.archive, applied.paths.dump] {
                try FileManager.default.createDirectory(atPath: PCConfig.expandHome(path),
                                                        withIntermediateDirectories: true)
            }
            try applied.save()
        } catch {
            nextClient?.stop()
            fail("Could not apply settings: \(error.localizedDescription)")
            return false
        }
        if let nextClient { swapClient(to: nextClient, cfg: applied) }
        configDidApply?(applied)
        toastMessage("Settings applied")
        return true
    }

    /// Adopt a client for `applied`: the one swap Settings (a new library) and
    /// the Home Server switch (a different kind of library) both do. The caller
    /// has already built the client, so a refused root leaves the window and the
    /// config on disk alone.
    private func swapClient(to next: LibraryClient, cfg applied: PCConfig) {
        // The retired client's background work (a Home Server uploader, outbox
        // retry, event stream) ends once the writes queued against it landed.
        if let retired = client {
            Task {
                await flushPendingWrites(timeout: nil)
                retired.stop()
            }
        }
        client = next
        clientGeneration &+= 1
        originalFetches = [:]
        // The queue belongs to the library being left.
        immichQueue = nil
        clearActiveSession()
        imageLoader.invalidate()
        thumbs.clear()
        undoStack.removeAll(); redoStack.removeAll(); selectedDates.removeAll()
        cfg = applied
        cropExportMode = applied.finalize.cropExportMode
        streamTask?.cancel()
        startChangeStream()
        reloadLibrary(openFirst: true)
        refreshImmichQueue()
    }

    // MARK: - Library mode

    /// Rebuild the library client for the current config without saving
    /// anything: the entry point calls this when Settings ▸ Home Server switches
    /// between this Mac's library and a Home Server. Same swap `updateConfig`
    /// does, minus the config file: the writes already queued land in the
    /// library they were written against first, and a client that cannot be
    /// built leaves the old one serving the window.
    /// `completion` says whether the new client is now the one serving the
    /// window; on `false` (refused or failed) the old client keeps serving, so
    /// the caller must not act on the switch.
    func reloadClient(completion: ((Bool) -> Void)? = nil) {
        guard bulkOperation == nil else {
            toastMessage("Wait for the file operation to finish")
            completion?(false)
            return
        }
        guard !cropMode else {
            toastMessage("Commit or cancel the crop draft first")
            completion?(false)
            return
        }
        guard modal != .removeEmptySessions, let makeClient else { completion?(false); return }
        let current = cfg
        Task {
            // The queue captured the old client, so its batches reach the library
            // they were made in; waiting here keeps the window from swapping
            // underneath a write that is still on its way.
            await flushPendingWrites(timeout: nil)
            guard self.cfg == current, self.bulkOperation == nil, !self.cropMode else {
                completion?(false)
                return
            }
            do {
                self.swapClient(to: try makeClient(current), cfg: current)
                completion?(true)
            } catch {
                self.fail("Could not open the library: \(error.localizedDescription)")
                completion?(false)
            }
        }
    }

    // MARK: - Session loading

    /// Open a session by folder name. The window switches immediately (the
    /// sidebar selection must not wait on I/O) and the snapshot fills in when the
    /// library answers.
    func open(date: String) {
        guard bulkOperation == nil else { return }
        let switching = date != activeDate || openSessionID == nil
        activeDate = date
        cursorDate = date
        if switching {
            // Nothing of the previous session may be shown (or written) while the
            // new one loads: the photo list, the decisions and the cursor all
            // belong to the session the window just left.
            openToken &+= 1
            openTask?.cancel()
            openTask = nil
            isOpeningSession = true
            openSessionTotal = sessions.first(where: { $0.date == date })?.total ?? 0
            session = nil
            pairs = []
            openSessionID = nil
            openRev = 0
            photoRecords = [:]
            exifCache.removeAll(keepingCapacity: true)
            exifPrefetchTask?.cancel()
            exifPrefetchTask = nil
            index = 0
            cropMode = false
            cropBase = nil
            info = PhotoInfo()
            imageLoader.load(url: nil, maxPixel: 0)
        }
        loadOpenSession(fresh: switching)
    }

    /// Refetch the open session from the library. Refused (and the date kept)
    /// when the list has not caught up with the store yet: the pending list
    /// refresh opens it again.
    private func loadOpenSession(fresh: Bool) {
        guard bulkOperation == nil, let client, let date = activeDate else {
            if fresh { isOpeningSession = false }
            return
        }
        guard let id = sessionIDs[date] else {
            if fresh && sessionListState != .loading { isOpeningSession = false }
            return
        }
        openToken &+= 1
        let token = openToken
        if fresh { openTask?.cancel() }
        openTask = Task { [weak self] in
            do {
                let snapshot = try await client.session(id: id)
                guard let self, !Task.isCancelled, self.openToken == token, self.activeDate == date else { return }
                self.adoptOpened(snapshot, fresh: fresh)
            } catch {
                guard let self, self.openToken == token, self.activeDate == date else { return }
                self.isOpeningSession = false
                if !Task.isCancelled {
                    self.fail("Could not open \(date): \(error.localizedDescription)")
                }
            }
        }
    }

    /// A refetch of the session the UI already has open (another writer changed
    /// it, or the stream asked for a resync): the cursor and the crop draft stay
    /// unless the photo set itself changed.
    private func refetchOpenSession() {
        guard openSessionID != nil else { return }
        loadOpenSession(fresh: false)
    }

    /// Adopt a snapshot as the open session: the photo list, the decision rows
    /// with their stamps, the cursor and the row's counts.
    private func adoptOpened(_ snapshot: LibrarySessionSnapshot, fresh: Bool) {
        let viewed = currentStem
        let storedCursor = fresh ? self.storedCursor(for: snapshot.session.folderName) : 0
        // An answer older than what the view already holds is not refetched into
        // it: a read that started before a local write landed cannot regress it.
        guard fresh || snapshot.session.rev >= openRev else { return }
        // Adopt into the object undo edits already hold when the session did not
        // change: the store's values and stamps win, but the identity survives.
        // The merge is field by field (`LibraryWriteQueue`), so a refetch cannot
        // undo an edit this window has already made and not seen acknowledged.
        writeQueue.confirm(snapshot)
        let view = writeQueue.merge(Self.viewSession(snapshot), sessionID: snapshot.session.id)
        if !fresh, let current = session { current.adopt(view) } else { session = view }
        openSessionID = snapshot.session.id
        openRev = snapshot.session.rev
        isOpeningSession = false
        openSessionTotal = snapshot.photos.count
        photoRecords = Dictionary(snapshot.photos.map { ($0.stem, $0) },
                                  uniquingKeysWith: { first, _ in first })
        let rebuilt = Self.displayPairs(snapshot)
        // Compared by URL as well as stem: a Home Server photo's bytes move
        // (spool → cache) without the photo set changing, and the old path is
        // gone. The cursor below follows the viewed stem either way.
        if fresh || rebuilt != pairs {
            pairs = rebuilt
        }
        if let viewed, let i = pairs.firstIndex(where: { $0.stem == viewed }) {
            index = i
        } else if fresh {
            index = min(max(0, storedCursor), max(0, pairs.count - 1))
        } else {
            index = min(max(0, index), max(0, pairs.count - 1))
        }
        if fresh {
            sessionOpenEpoch += 1
            cropMode = false
            cropBase = nil
            canvas.resetZoom()
        }
        revision += 1
        loadCurrent()
        updateOpenRow(snapshot)
    }

    /// The in-memory session view of a snapshot: decisions, crops, tilts and
    /// rotations with the store's stamps, so an edit can be diffed against it.
    private static func viewSession(_ snapshot: LibrarySessionSnapshot) -> Session {
        let target = Session.fresh()
        for row in snapshot.decisions {
            target.set(row.stem, row.decision, at: row.decisionAt)
            target.setQuarter(row.stem, row.rotation, at: row.rotationAt)
            target.setCrop(row.stem, row.crop, at: row.cropAt)
            target.setTilt(row.stem, abs(row.tilt) < 0.05 ? nil : row.tilt, at: row.tiltAt)
        }
        return target
    }

    /// The photo list the views draw: the display bytes the client resolved for
    /// each stem, with the RAW beside it when the JPG is the display source (a
    /// RAW-only stem has no second file to show).
    private static func displayPairs(_ snapshot: LibrarySessionSnapshot) -> [FilePair] {
        snapshot.photos.compactMap { photo in
            guard let asset = snapshot.assets[photo.stem] else { return nil }
            let folder = asset.url.deletingLastPathComponent()
            var raw: URL?
            // The display source is the JPG (or a Home Server preview of it)
            // whenever it is not the RAW file itself.
            if photo.jpgName != nil, photo.jpgState == .complete,
               let rawName = photo.rawName, photo.rawState == .complete,
               asset.url.lastPathComponent != rawName {
                raw = folder.appendingPathComponent(rawName)
            }
            return FilePair(stem: photo.stem, jpg: asset.url, raw: raw)
        }
    }

    /// Fold a snapshot into the open session, field by field: a field with a
    /// local write the store has not acknowledged keeps its optimistic value,
    /// every other field takes the snapshot. A snapshot older than what the view
    /// already holds is ignored (a refetch that started before our write landed).
    private func mergeOpen(_ snapshot: LibrarySessionSnapshot) {
        guard snapshot.session.id == openSessionID, let current = session,
              snapshot.session.rev >= openRev else { return }
        writeQueue.confirm(snapshot)
        current.adopt(writeQueue.merge(Self.viewSession(snapshot),
                                       sessionID: snapshot.session.id))
        openRev = snapshot.session.rev
        revision += 1
    }

    /// Keep the open session's sidebar row in step with the store's rollup.
    private func updateOpenRow(_ snapshot: LibrarySessionSnapshot) {
        let date = snapshot.session.folderName
        guard let i = sessions.firstIndex(where: { $0.date == date }) else { return }
        sessions[i] = SessionRow(date: date,
                                 total: snapshot.counts.total,
                                 keep: snapshot.counts.keep,
                                 reject: snapshot.counts.reject,
                                 undecided: snapshot.counts.undecided,
                                 status: Self.folderStatus(snapshot.counts),
                                 cropped: snapshot.counts.cropped)
    }

    func loadCurrent() {
        guard bulkOperation == nil else { return }
        guard let pair = currentPair else {
            info = PhotoInfo()
            imageLoader.load(url: nil, maxPixel: 0)
            return
        }
        let url = pair.jpg
        // A Home Server display file is a 2048 px preview: the server's EXIF
        // summary of the original is the truth when it has one.
        if let cached = exifCache[url] {
            info = cached
        } else {
            let resolved: PhotoInfo
            if isHomeServer, let json = photoRecords[pair.stem]?.exifJSON,
               let summary = ExifReader.info(summaryJSON: json) {
                resolved = summary
            } else {
                resolved = ExifReader.read(url: url)
            }
            if exifCache.count > 512 { exifCache.removeAll(keepingCapacity: true) }
            exifCache[url] = resolved
            info = resolved
        }
        let target = currentMaxPixel
        imageLoader.load(url: url, maxPixel: target)
        // Prefetch neighbours (+1, +2, -1) so rapid j/k and Keep/Reject bursts feel instant.
        var neighbours: [URL] = []
        var exifCandidates: [(url: URL, stem: String)] = []
        for offset in [1, 2, -1] {
            let candidate = index + offset
            guard candidate >= 0 && candidate < pairs.count else { continue }
            let neighbour = pairs[candidate]
            neighbours.append(neighbour.jpg)
            if exifCache[neighbour.jpg] == nil {
                exifCandidates.append((neighbour.jpg, neighbour.stem))
            }
        }
        imageLoader.prefetch(urls: neighbours, maxPixel: target)
        if !exifCandidates.isEmpty {
            exifPrefetchTask?.cancel()
            let homeServer = isHomeServer
            let summaries: [String: String] = homeServer
                ? Dictionary(uniqueKeysWithValues: exifCandidates.compactMap { item in
                    photoRecords[item.stem]?.exifJSON.map { (item.stem, $0) }
                })
                : [:]
            let epoch = openToken
            exifPrefetchTask = Task.detached(priority: .utility) { [weak self] in
                var loaded: [(URL, PhotoInfo)] = []
                for item in exifCandidates {
                    if Task.isCancelled { return }
                    let info: PhotoInfo
                    if homeServer, let json = summaries[item.stem],
                       let summary = ExifReader.info(summaryJSON: json) {
                        info = summary
                    } else {
                        info = ExifReader.read(url: item.url)
                    }
                    loaded.append((item.url, info))
                }
                guard !Task.isCancelled else { return }
                let entries = loaded
                await MainActor.run { [weak self] in
                    guard let self, self.openToken == epoch else { return }
                    for (entryURL, entryInfo) in entries {
                        self.exifCache[entryURL] = entryInfo
                    }
                }
            }
        }
        if !cropMode {
            canvas.cropRect = session?.crop(for: pair.stem) ?? .full
        }
        // A refetch while zoomed in keeps showing the original, not the preview.
        showOriginalIfRemote()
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

    /// The cursor is a UI preference, not culling state: the store has no column
    /// for it (docs/SLICE-3-PLAN.md). It is keyed by the library root as well as
    /// the folder, because two libraries can hold a folder of the same name. A
    /// fixture run keeps it in memory only, so a disposable launch writes no
    /// preference at all.
    private var cursorPrefix: String {
        "PhotoCull.cursor." + LibraryMode.uploaderRoot(forInbox: cfg.paths.inbox).path + "/"
    }
    private func storedCursor(for folder: String) -> Int {
        guard !fixtureMode else { return 0 }
        return Int(AppDefaults.store.string(forKey: cursorPrefix + folder) ?? "") ?? 0
    }
    private func storeCursor(_ value: Int) {
        guard !fixtureMode, let date = activeDate else { return }
        AppDefaults.store.set(String(value), forKey: cursorPrefix + date)
    }

    // MARK: - Writes (one stamped batch per action)

    /// One batch in flight: the undo entry it carries and how it entered the
    /// undo history. There is deliberately no captured view: an answer acts on
    /// whatever view is open for its session *now* (`applyWrite`), so a session
    /// closed and reopened meanwhile still gets its rollback.
    private struct WriteContext {
        let kind: WriteKind
        /// The undo entry this batch carries (an edit's own token, or the
        /// replayed edit's id), its session's folder and its fields.
        let editID: Int
        let date: String
        let fields: Set<LibraryWriteQueue.Field>
    }

    private enum WriteKind {
        case edit
        case replay(Edit, undo: Bool)
    }

    /// Enqueue one stamped batch. The queue captures the client and the session
    /// now, applies batches in the order the owner made them, and answers
    /// through `applyWrite`.
    private func enqueue(_ changes: [PhotoCullCore.SessionChange], client: LibraryClient,
                         sessionID: String, date: String, editID: Int,
                         token: Int, kind: WriteKind) {
        guard !changes.isEmpty else { return }
        writeContexts[token] = WriteContext(kind: kind, editID: editID, date: date,
                                            fields: Set(changes.map(LibraryWriteQueue.Field.init)))
        writeQueue.enqueue(client: client, sessionID: sessionID, changes: changes, token: token)
    }

    /// One finished batch. The store's answer is adopted only for the session
    /// this window has open, field by field. A refusal puts back, on the view
    /// open for that session now (if any), exactly the batch's own fields that
    /// no later local write owns, each to the store's last confirmed value; a
    /// closed session needs nothing, its next open reads the store.
    ///
    /// The undo history cannot promise a refused edit, nor anything built on
    /// it: the refused entry, every later entry of the same session touching
    /// one of its fields, and the whole redo stack go, and a replay of any of
    /// them still in flight will not put it back on a stack.
    private func applyWrite(_ outcome: LibraryWriteQueue.Outcome) {
        let context = writeContexts.removeValue(forKey: outcome.token)
        switch outcome.result {
        case .success(let snapshot):
            mergeOpen(snapshot)
            updateOpenRow(snapshot)
            if case .replay(let edit, let undo) = context?.kind, !deadEdits.contains(edit.id) {
                if undo { redoStack.append(edit) } else { undoStack.append(edit) }
                toastMessage(undo ? "Undid \(edit.what)" : "Redid \(edit.what)")
            }
        case .failure(let error):
            if outcome.sessionID == openSessionID, let open = session, !outcome.released.isEmpty {
                for change in outcome.released { LibraryWriteQueue.apply(change, to: open) }
                revision += 1
            }
            if let context { dropHistory(after: context) }
            fail("Could not save: \(error.localizedDescription)")
        }
    }

    /// Edits that a refusal removed from the history: a replay of one still in
    /// flight must not put it back on a stack when it lands.
    private var deadEdits: Set<Int> = []

    private func dropHistory(after refused: WriteContext) {
        let dependent: (Edit) -> Bool = { edit in
            edit.id == refused.editID
                || (edit.id > refused.editID && edit.date == refused.date
                    && !edit.fields.isDisjoint(with: refused.fields))
        }
        deadEdits.insert(refused.editID)
        for edit in undoStack where dependent(edit) { deadEdits.insert(edit.id) }
        for edit in redoStack { deadEdits.insert(edit.id) }
        // A dependent edit whose undo or redo is still in flight is on neither
        // stack: it must not land back on one.
        for context in writeContexts.values {
            if case .replay(let edit, _) = context.kind, dependent(edit) { deadEdits.insert(edit.id) }
        }
        undoStack.removeAll(where: dependent)
        redoStack.removeAll()
    }

    /// The field-by-field diff of two views. Each changed field is stamped
    /// monotonically: max(now, the field's stamp before the action + 1), and
    /// that same stamp is put on the view, so the optimistic value and the
    /// queued change agree. Two edits in one millisecond, or a store stamp
    /// ahead of this clock, therefore cannot make the newer edit lose the
    /// store's last-writer-wins; an undo or redo is a new, larger stamp too.
    private static func changes(from before: Session, to after: Session) -> [PhotoCullCore.SessionChange] {
        var stems = Set(before.decisions.keys)
        stems.formUnion(after.decisions.keys)
        stems.formUnion(before.crops.keys); stems.formUnion(after.crops.keys)
        stems.formUnion(before.tilts.keys); stems.formUnion(after.tilts.keys)
        stems.formUnion(before.rotations.keys); stems.formUnion(after.rotations.keys)
        var changes: [PhotoCullCore.SessionChange] = []
        func add(_ stem: String, _ field: SessionField, _ value: PhotoCullCore.SessionChange.Value) {
            let at = max(before.nextStamp(for: stem, field), after.stamp(stem, field))
            let change = PhotoCullCore.SessionChange(stem: stem, field: field, value: value, at: at)
            LibraryWriteQueue.apply(change, to: after)
            changes.append(change)
        }
        for stem in stems.sorted() {
            if before.get(stem) != after.get(stem) {
                add(stem, .decision, .decision(after.get(stem)))
            }
            if before.crop(for: stem) != after.crop(for: stem) {
                add(stem, .crop, .crop(after.crop(for: stem)))
            }
            if before.tilt(for: stem) != after.tilt(for: stem) {
                add(stem, .tilt, .tilt(after.tilt(for: stem)))
            }
            if before.quarterTurns(for: stem) != after.quarterTurns(for: stem) {
                add(stem, .rotation, .rotation(after.quarterTurns(for: stem)))
            }
        }
        return changes
    }

    // MARK: - Undo / redo

    /// One reversible change. Unlimited depth. Edits capture their target
    /// session and its date, so undo works even after switching sessions.
    private struct Edit {
        /// The write token of the batch that carried this edit: a refused write
        /// drops the entry it made.
        let id: Int
        let what: String
        let date: String
        /// The (stem, field)s the edit wrote: a refusal also drops every later
        /// entry that touches one of them.
        let fields: Set<LibraryWriteQueue.Field>
        let target: Session
        let change: (Session) -> Void
        let revert: (Session) -> Void
    }

    private var undoStack: [Edit] = []
    private var redoStack: [Edit] = []

    /// Apply a change, record it for undo, drop any redo history, and send the
    /// diff to the library as one stamped batch.
    private func run(_ what: String, change: @escaping (Session) -> Void,
                     revert: @escaping (Session) -> Void) {
        guard bulkOperation == nil, let target = session, let date = activeDate,
              let id = openSessionID, let client else { return }
        let before = Self.snapshot(target)
        change(target)
        let changes = Self.changes(from: before, to: target)
        guard !changes.isEmpty else { return }
        nextWriteToken &+= 1
        let token = nextWriteToken
        undoStack.append(Edit(id: token, what: what, date: date,
                              fields: Set(changes.map(LibraryWriteQueue.Field.init)),
                              target: target, change: change, revert: revert))
        redoStack.removeAll()
        revision += 1
        enqueue(changes, client: client, sessionID: id, date: date, editID: token,
                token: token, kind: .edit)
    }

    func undo() {
        guard bulkOperation == nil else { return }
        guard let edit = undoStack.popLast() else { toastMessage("Nothing to undo"); return }
        replay(edit, { target in edit.revert(target) }, undo: true)
    }

    func redo() {
        guard bulkOperation == nil else { return }
        guard let edit = redoStack.popLast() else { toastMessage("Nothing to redo"); return }
        replay(edit, { target in edit.change(target) }, undo: false)
    }

    /// Undo and redo are ordinary writes: the values move in memory, the diff
    /// goes to the store with a new stamp, and only a landed write moves the
    /// edit between the stacks. A refused one keeps it out of both: the window
    /// cannot promise an edit the library does not hold.
    private func replay(_ edit: Edit, _ apply: (Session) -> Void, undo: Bool) {
        let before = Self.snapshot(edit.target)
        apply(edit.target)
        let changes = Self.changes(from: before, to: edit.target)
        guard !changes.isEmpty,
              let id = sessionIDs[edit.date] ?? (edit.target === session ? openSessionID : nil),
              let client else {
            // Nothing was sent: put the view back exactly and leave the stack
            // entry where it was.
            edit.target.adopt(before)
            if undo { undoStack.append(edit) } else { redoStack.append(edit) }
            return
        }
        if edit.target === session { revision += 1 }
        nextWriteToken &+= 1
        enqueue(changes, client: client, sessionID: id, date: edit.date, editID: edit.id,
                token: nextWriteToken, kind: .replay(edit, undo: undo))
    }

    /// Detached copy of every field (values and stamps) for exact rollback.
    private static func snapshot(_ session: Session) -> Session {
        let copy = Session.fresh()
        copy.adopt(session)
        return copy
    }

    // MARK: - Navigation

    func setIndex(_ newIndex: Int) {
        guard bulkOperation == nil, !pairs.isEmpty else { return }
        index = min(max(0, newIndex), pairs.count - 1)
        storeCursor(index)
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

    /// Search once around the session without returning to the same photo.
    /// Use optimistic decisions so rapid marks never revisit a pending write.
    func nextRemaining() -> Int? {
        guard pairs.count > 1 else { return nil }
        for offset in 1..<pairs.count {
            let candidate = (index + offset) % pairs.count
            if decision(for: pairs[candidate].stem) == .undecided { return candidate }
        }
        return nil
    }

    func jumpToRemaining() {
        guard bulkOperation == nil, !cropMode, !pairs.isEmpty else { return }
        if let next = nextRemaining() { setIndex(next) }
        else { toastMessage(currentDecision == .undecided ? "Last undecided photo" : "All photos reviewed") }
    }

    /// Clearing a mark always stays on the current photo.
    func mark(_ wanted: Decision) {
        guard bulkOperation == nil, let pair = currentPair else { return }
        let stem = pair.stem
        let current = decision(for: stem)
        if current == wanted {
            run("clearing \(stem)", change: { $0.set(stem, .undecided) },
                revert: { $0.set(stem, current) })
        } else {
            run("deciding \(stem)", change: { $0.set(stem, wanted) },
                revert: { $0.set(stem, current) })
            switch advanceMode {
            case .next: nav(.next)
            case .remaining:
                if let next = nextRemaining() { setIndex(next) }
            case .stay: break
            }
        }
    }

    func clearDecision() {
        guard bulkOperation == nil, let pair = currentPair else { return }
        let stem = pair.stem
        let current = decision(for: stem)
        run("clearing \(stem)", change: { $0.set(stem, .undecided) },
            revert: { $0.set(stem, current) })
    }

    // MARK: - External writers

    /// A change for a session this window does not have open (a phone edit, an
    /// upload, a session it has never seen): refetch the list. Debounced, because
    /// one tap on the phone flushes a burst of changes, and dropped while a bulk
    /// operation owns the UI — `finishFileOperation` reloads when it releases.
    private func scheduleLibraryRefresh() {
        guard bulkOperation == nil else { return }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self, !Task.isCancelled, self.bulkOperation == nil else { return }
            self.reloadLibrary()
        }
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
        selectFilter(SessionFilter(rawValue: (filter.rawValue + 1) % SessionFilter.allCases.count) ?? .all)
    }

    func selectFilter(_ choice: SessionFilter) {
        guard bulkOperation == nil else { return }
        filter = choice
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
        guard permitsOrdinaryIO(), bulkOperation == nil, let pair = currentPair else { return }
        guard isHomeServer else { openInPreviewApp(pair.jpg); return }
        // Home Server: the display file is a 2048 px preview, so Preview gets
        // the verified full-res original, fetched (or read from the LRU cache).
        fetchOriginal(stem: pair.stem) { [weak self] url in
            guard let self else { return }
            guard let url else {
                self.toastMessage("The full-res JPG of \(pair.stem) is not available")
                return
            }
            self.openInPreviewApp(url)
        }
    }

    private func openInPreviewApp(_ url: URL) {
        // A Home Server asset is a local cache file that eviction may already
        // have reclaimed: a missing file is a toast, never a wrong open.
        guard FileManager.default.fileExists(atPath: url.path) else {
            toastMessage("\(url.lastPathComponent) is not on this Mac yet")
            return
        }
        let preview = URL(fileURLWithPath: "/System/Applications/Preview.app")
        if FileManager.default.fileExists(atPath: preview.path) {
            NSWorkspace.shared.open([url], withApplicationAt: preview,
                                    configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// Home Server mode, zoomed past fit: decode the verified original instead
    /// of the 2048 px preview, so 1:1 shows real pixels (docs/ARCHITECTURE.md
    /// §4.2). The image pane calls this when the zoom changes.
    func showOriginalIfRemote() {
        guard isHomeServer, bulkOperation == nil, canvas.zoom > 1,
              let pair = currentPair else { return }
        fetchOriginal(stem: pair.stem) { [weak self] url in
            guard let self, let url, self.currentStem == pair.stem,
                  self.canvas.zoom > 1 else { return }
            // Same 3072 px decode cap Local mode uses for its originals
            // (`currentMaxPixel`, a deliberate memory/latency bound), so 1:1
            // matches Local mode exactly; ImageIO never upscales.
            self.imageLoader.load(url: url, maxPixel: 3072)
        }
    }

    /// The full-res JPG of `stem` in the open Home Server session, through the
    /// client's validated, bounded original cache. `done` runs on the main actor
    /// for every caller, with nil when the original is unavailable; it is not
    /// called when the client or the open session changed meanwhile.
    private func fetchOriginal(stem: String, _ done: @escaping (URL?) -> Void) {
        guard let client, let id = openSessionID else { return }
        let key = OriginalKey(generation: clientGeneration, sessionID: id, stem: stem)
        let task: Task<URL?, Never>
        if let running = originalFetches[key] {
            task = running
        } else {
            task = Task { try? await client.image(sessionID: id, stem: stem, variant: .original).url }
            originalFetches[key] = task
        }
        Task { [weak self] in
            let url = await task.value
            guard let self else { return }
            if self.originalFetches[key] == task { self.originalFetches[key] = nil }
            guard self.clientGeneration == key.generation, self.openSessionID == id else { return }
            done(url)
        }
    }

    func revealInFinder() {
        guard permitsOrdinaryIO(), bulkOperation == nil else { return }
        guard !isHomeServer else {
            // The only file on this Mac is a cache copy; the photo lives on the server.
            toastMessage("The photo lives on the Home Server")
            return
        }
        guard let url = currentPair?.jpg else { return }
        guard FileManager.default.fileExists(atPath: url.path) else {
            toastMessage("\(url.lastPathComponent) is not on this Mac yet")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Finalize

    func beginFinalizeCurrent() {
        guard let date = activeDate else { return }
        beginFinalize(date: date)
    }

    /// A check's boundary seam marks native work (a summary read, a finalize, an
    /// ingest). Those run off the main actor now that the library does them, so
    /// the seam runs there too: the same place it ran when the work was inline.
    private final class BoundaryHook: @unchecked Sendable {
        let hook: (String, UUID) throws -> Void
        init(_ hook: @escaping (String, UUID) throws -> Void) { self.hook = hook }
    }

    private nonisolated static func boundary(_ hook: ((String, UUID) throws -> Void)?,
                                            _ event: String, _ token: UUID) async throws {
        guard let hook else { return }
        let box = BoundaryHook(hook)
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try box.hook(event, token)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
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
        let token = UUID(), capturedConfig = cfg, hooks = operationHooks
        pendingFinalize = PreparedFinalize(token: token, cfg: capturedConfig, dates: dates, modal: expectedModal)
        bulkOperation = .preparing(token)
        finalizeStats = []
        modal = expectedModal
        Task {
            do {
                guard let client else {
                    throw NSError(domain: "PhotoCull", code: 1, userInfo: [NSLocalizedDescriptionKey:
                        "No library is open"])
                }
                let ids = try dates.map { date -> String in
                    guard let id = self.sessionIDs[date] else {
                        throw NSError(domain: "PhotoCull", code: 2, userInfo: [NSLocalizedDescriptionKey:
                            "Session \(date) is not in the library"])
                    }
                    return id
                }
                try await Self.boundary(hooks?.boundary, "summaryBefore", token)
                // Edits are written asynchronously, one batch per action: the
                // sheet must read the store after the last one landed, or its
                // consent baseline misses an edit the owner already made and the
                // finalize refuses as "changed since Finalize was opened".
                await writeQueue.flush()
                guard preparationMatches(token) else { return }
                // The sheet's numbers and its consent baseline both come from the
                // library, never from a sidecar: what the owner reviews is what
                // the store holds now.
                let summaries = try await client.finalizeSummary(sessionIDs: ids)
                guard preparationMatches(token) else { return }
                try await Self.boundary(hooks?.boundary, "summaryAfter", token)
                guard preparationMatches(token) else { return }
                finalizeStats = summaries.map(\.stats)
                pendingFinalize?.ids = ids
                pendingFinalize?.snapshots = Dictionary(
                    uniqueKeysWithValues: summaries.map { ($0.session.folderName, $0.consent) })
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
        scheduleLibraryRefresh()
    }

    /// Home Server mode: the server refuses a session with undecided photos
    /// (409), so the sheet must not offer the finalize at all.
    var finalizeBlockedByUndecided: Bool {
        isHomeServer && finalizeStats.contains { $0.undecided > 0 }
    }

    func confirmFinalize() {
        guard let prepared = pendingFinalize, prepared.ready, preparationMatches(prepared.token), !cropMode else { return }
        guard !finalizeBlockedByUndecided else {
            toastMessage("Decide every photo first: the Home Server refuses undecided photos")
            return
        }
        let token = prepared.token, dates = prepared.dates, cfg = prepared.cfg
        let ids = prepared.ids, expectations = prepared.snapshots
        let exportMode = cropExportMode, hooks = operationHooks
        let exportJPGs = cfg.finalize.exportJPGs
        bulkOperation = .finalize(token) // Transition first: modal dismissal cannot cancel the run.
        pendingFinalize = nil; modal = nil
        toastMessage("Finalizing…")
        Task {
            do {
                try await Self.boundary(hooks?.boundary, "finalizeBefore", token)
                guard let client else {
                    throw NSError(domain: "PhotoCull", code: 1, userInfo: [NSLocalizedDescriptionKey:
                        "No library is open"])
                }
                // The Mac's Finalize, on the store: the client claims each
                // session, checks what is still arriving, writes the sidecar it
                // reads from the store, moves the files with the Mac's own hooks
                // and commits the queue rows. It runs on its own thread.
                let outcome = try await client.finalize(LibraryFinalizeRequest(
                    sessionIDs: ids, exportJPGs: exportJPGs, cropMode: exportMode,
                    expectations: expectations))
                guard bulkOperation == .finalize(token) else { return }
                try await Self.boundary(hooks?.boundary, "finalizeAfter", token)
                guard bulkOperation == .finalize(token) else { return }
                if let failure = outcome.failure {
                    // Some sessions may already be finalized: report what did
                    // land, drop the derived data of the run, and say why the
                    // rest did not.
                    let completed = outcome.result.completedDates
                    finishFileOperation(affected: Set(dates))
                    discardPreviews(Set(completed), cfg: cfg)
                    finalizeStats = []
                    // The sessions that did commit staged their keeper rows
                    // `pending`: that work is real, so the uploader is kicked
                    // even though the rest of the run failed.
                    if !completed.isEmpty { immichDidQueue?() }
                    let done = completed.isEmpty ? "" : " after finalizing \(completed.joined(separator: ", "))"
                    fail("Finalize failed\(done): \(failure)")
                    return
                }
                finishFileOperation(affected: Set(dates))
                discardPreviews(Set(dates), cfg: cfg)
                finalizeStats = []
                let retained = outcome.result.retainedFolders.isEmpty ? ""
                    : " — retained: \(outcome.result.retainedFolders.joined(separator: ", "))"
                toastMessage("Finalized \(outcome.result.sessions) session(s) — "
                    + "\(outcome.result.archived) archived, \(outcome.result.trashed) trashed"
                    + "\(retained)\(Self.archiveEditNote(outcome.result))")
                // The run staged its keeper rows and committed them `pending` in
                // the transaction that finalized the session: the Mac's one
                // uploader drains them (docs/ARCHITECTURE.md §5).
                immichDidQueue?()
            } catch {
                guard bulkOperation == .finalize(token) else { return }
                finishFileOperation(affected: Set(dates))
                finalizeStats = []
                fail("Finalize failed: \(error.localizedDescription)")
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

    private var knownSessionDates: Set<String> {
        Set(sessions.map(\.date) + undoStack.map(\.date) + redoStack.map(\.date) + (activeDate.map { [$0] } ?? []))
    }

    /// Dispose stale references while still owned, then release the bulk gate and
    /// refetch what the operation changed on disk.
    private func finishFileOperation(affected: Set<String>) {
        // The session the owner was in comes back when it still exists: a failed
        // finalize can leave it `recovering` for a repair, and that is the one to
        // show rather than an empty window.
        let reopen = activeDate
        undoStack.removeAll { affected.contains($0.date) }
        redoStack.removeAll { affected.contains($0.date) }
        if let date = activeDate, affected.contains(date) { clearActiveSession() }
        // Invalidate pixel caches so a reused inbox filename after Finalize or
        // Ingest can never show the previous capture's pixels.
        imageLoader.invalidate()
        thumbs.clear()
        selectedDates.subtract(affected)
        bulkOperation = nil
        pendingReopen = reopen
        reloadLibrary(openFirst: reopen == nil)
    }

    // MARK: - Phone previews

    /// Warm the phone preview cache for freshly ingested sessions in the
    /// background so the first phone request is instant. Low QoS and
    /// cancellable; nothing here touches the UI path.
    private func warmPreviews(_ dates: [String], cfg: PCConfig) {
        // Home Server mode: the server renders its own previews, and these
        // folders are spool sessions, not the local inbox.
        guard !isHomeServer else { return }
        for date in dates {
            guard let pairs = try? Library.pairs(cfg: cfg, date: date), !pairs.isEmpty else { continue }
            previewWarmTasks[date]?.cancel()
            previewWarmTasks[date] = PreviewStore.warm(cfg: cfg, date: date, pairs: pairs)
        }
    }

    /// A finalized session has no photos left: stop any warm-up that would
    /// recreate its cache, then drop the cache.
    private func discardPreviews(_ dates: Set<String>, cfg: PCConfig) {
        // Home Server mode keeps no local preview store to drop.
        guard !isHomeServer else { return }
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
        guard !isHomeServer else {
            // The server owns its session folders; deleting one behind its back
            // would leave its store describing a folder that no longer exists.
            toastMessage("The Home Server owns its session folders")
            return
        }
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
        let token = UUID()
        bulkOperation = .emptyCleanup(token)
        modal = nil
        toastMessage("Removing empty sessions…")
        Task {
            let removed = (try? await Self.onNativeQueue { Finalize.removeEmptySessions(candidates) }) ?? []
            // The folders are gone, so their rows are history: forget them too,
            // or the sidebar keeps a session with no folder on disk.
            if let client = self.client {
                let ids = dates.compactMap { self.sessionIDs[$0] }
                try? await client.discardSessions(ids: ids)
            }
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
        guard permitsOrdinaryIO(), canStartBulk(), modal == nil else { return }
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
        guard permitsOrdinaryIO(), canStartBulk(), modal == nil || modal == .ingest else { return }
        let token = UUID(), cfg = cfg, hooks = operationHooks
        let source = ingestSource.trimmingCharacters(in: .whitespacesAndNewlines)
        bulkOperation = .ingest(token)
        var progress = IngestProgress(); progress.running = true; ingestProgress = progress
        let throttle = ProgressThrottle()
        let publish: @Sendable (IngestProgress) -> Void = { [weak self] p in
            guard throttle.observe(p) else { return }
            Task { @MainActor in self?.acceptIngestProgress(p, token: token) }
        }
        Task {
            // Capture authoritative callback totals even if MainActor publications are throttled/queued.
            let outcome: Result<IngestResult, Error>
            do {
                hooks?.ingestPublisher?(token, publish)
                try await Self.boundary(hooks?.boundary, "ingestBefore", token)
                guard let client else {
                    throw NSError(domain: "PhotoCull", code: 1, userInfo: [NSLocalizedDescriptionKey:
                        "No library is open"])
                }
                // The client copies on its own thread and registers the sessions
                // it made, so they are in the list before this returns.
                let result = try await client.ingest(
                    source: source.isEmpty ? nil : URL(fileURLWithPath: source),
                    progress: publish)
                try await Self.boundary(hooks?.boundary, "ingestAfter", token)
                outcome = .success(result)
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

    /// RAW pair repair renames files in this Mac's inbox: a Home Server owns its
    /// files, so there is nothing local to check or rename.
    private func refuseHomeServerRepair() -> Bool {
        guard isHomeServer else { return false }
        toastMessage("RAW pairing is the Home Server's; nothing to repair on this Mac")
        return true
    }

    private func planPairRepair(interactive: Bool) {
        guard !refuseHomeServerRepair() else { return }
        guard permitsOrdinaryIO(), canStartBulk(), modal == nil else { return }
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
        guard !refuseHomeServerRepair() else { return }
        guard permitsOrdinaryIO(), canStartBulk(), modal == nil else { return }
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
        // Every decision already went to the library as its own stamped batch;
        // quitting waits for the ones still on their way (see
        // `flushPendingWrites`).
        return true
    }

    /// Let every batch this window already sent reach the library before the
    /// process goes away. Bounded: a store that stopped answering must not hold
    /// the quit forever.
    @discardableResult
    func flushPendingWrites(timeout: Double? = 5) async -> Bool {
        await writeQueue.flush(timeout: timeout)
    }

    func saveAndClose() {
        guard bulkOperation == nil else { return }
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

        // A held decision key must never mark a burst of unseen photos.
        if key.isRepeat && (key.chars == "z" || key.chars == "x") { return true }
        switch key.chars {
        case "u": jumpToRemaining(); return true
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
            if p == .info { showInspector = true }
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
