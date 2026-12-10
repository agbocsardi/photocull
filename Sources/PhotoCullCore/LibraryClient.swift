import Foundation

// LibraryClient.swift — the one seam between the Mac UI and the library it
// culls (docs/ARCHITECTURE.md §4).
//
// `AppState` stops asking `Library`/`Session`/`SessionStore` about files and
// asks a `LibraryClient` instead. Two implementations are planned:
//
//   * `LocalLibraryClient` (PhotoCullHost, this slice): the Mac's own library on
//     disk behind `LibraryStore`, shared in-process with the embedded
//     `CullServer`, so a phone edit arrives as an event instead of a 1 s poll.
//   * `RemoteLibraryClient` (Slice 4): a Home Server over HTTP/SSE with a
//     private client database, spool and caches.
//
// The protocol lives in `PhotoCullCore`, not in `PhotoCullHost`, for two
// reasons: it is mode-agnostic (nothing here knows about HTTP or about the
// embedded server), and the app's headless check harness compiles every
// `Sources/PhotoCullApp` source against `PhotoCullCore` only — deliberately
// without `PhotoCullHost` — so a protocol AppState imports has to be here. The
// concrete clients are in `PhotoCullHost`, which is where the store-backed host
// code and the shared `CullEventBus` already live.
//
// What stays native on the Mac, and therefore outside this protocol: ImageIO
// decoding and caching (`ImageLoader`/`ThumbnailStore`), "Reveal in Finder" and
// "Open in Preview", the macOS Trash and `dump/` exports inside Finalize, and
// the Mac's own Finalize consent/undo bookkeeping.

// MARK: - Session views

/// One session as the sidebar lists it: the store's record plus the rollups the
/// UI shows. `FolderStatus` (empty/unstarted/in progress/complete) is derived
/// from `counts`, so it is not carried twice.
public struct LibrarySessionSummary: Sendable, Equatable {
    public var session: SessionRecord
    public var counts: SessionCullCounts
    /// Declared files that landed, of those that must: the upload badge.
    public var upload: SessionUploadProgress

    public init(session: SessionRecord, counts: SessionCullCounts,
                upload: SessionUploadProgress) {
        self.session = session
        self.counts = counts
        self.upload = upload
    }
}

/// One session opened for culling: its record, photos and decision rows, plus
/// the same rollups the list serves. The rows carry the per-field stamps, so the
/// UI can tell a field it may write from one another writer stamped later.
public struct LibrarySessionSnapshot: Sendable, Equatable {
    public var session: SessionRecord
    public var photos: [PhotoRecord]
    public var decisions: [DecisionRecord]
    public var counts: SessionCullCounts
    public var upload: SessionUploadProgress
    /// Where each photo's display bytes are, keyed by uppercased stem. Filled in
    /// the same call as the rows on purpose: a UI that opened the session would
    /// otherwise make one `image(…)` round trip per photo, and each round trip
    /// is its own store connection (or, for a remote client, its own request).
    /// A photo with no usable display source is absent.
    public var assets: [String: LibraryImageAsset]

    public init(session: SessionRecord, photos: [PhotoRecord],
                decisions: [DecisionRecord], counts: SessionCullCounts,
                upload: SessionUploadProgress,
                assets: [String: LibraryImageAsset] = [:]) {
        self.session = session
        self.photos = photos
        self.decisions = decisions
        self.counts = counts
        self.upload = upload
        self.assets = assets
    }

    public func photo(_ stem: String) -> PhotoRecord? {
        let wanted = stem.uppercased()
        return photos.first { $0.stem == wanted }
    }

    public func decision(_ stem: String) -> DecisionRecord? {
        let wanted = stem.uppercased()
        return decisions.first { $0.stem == wanted }
    }
}

// MARK: - Images

/// Which bytes of one photo the caller wants.
///
/// There is no separate `preview` case on purpose: a 2048 px preview is a
/// server artifact (`GET …/preview`, docs/ARCHITECTURE.md §3.1) that a remote
/// client caches in its own store and then serves as its `.display` file. The
/// Mac decodes the inbox file at the size it needs (`ImageLoader.maxPixel`), so
/// for `LocalLibraryClient` `.display` **is** the preview — and the original.
public enum LibraryImageVariant: Sendable, Equatable, CaseIterable {
    /// The best source for rendering this photo now: the JPG, or the RAW when
    /// the stem has no JPG (what `FilePairs` hands AppState today).
    case display
    /// The verified full-res JPG only: 1:1 zoom, `Preview` exports, dumps.
    case original
}

/// Where one photo's bytes are, now.
public struct LibraryImageAsset: Sendable, Equatable {
    public var url: URL
    /// The bytes' version — `sha256-…` when the store recorded a hash, else a
    /// live `(size, mtime)` stamp. Nil when nothing durable describes the file,
    /// so the caller revalidates by reading it.
    public var etag: String?

    public init(url: URL, etag: String? = nil) {
        self.url = url
        self.etag = etag
    }
}

// MARK: - Live changes

/// One notification from the client's change stream. The phone's edits arrive
/// here too when `LocalLibraryClient` and the embedded `CullServer` share one
/// `CullEventBus`, which is what replaces AppState's 1 s sidecar poll.
///
/// There is no "the session set changed" case: a change for an `id` the listener
/// does not know (a session ingest just created) is itself the signal to refetch
/// the list, and a session that leaves the list sends `sessionFinalized`.
///
/// This is a notification, never data: a client compares `rev` with the state it
/// holds and refetches only when it is behind, so a missed event costs latency,
/// not correctness.
///
/// A consumer **must** handle `.resync`: the stream keeps a bounded queue, and a
/// consumer that falls far enough behind loses the individual changes in favour
/// of that one case, which says "refetch everything".
public enum LibraryChange: Sendable, Equatable {
    /// The session's photos, decisions or status changed; `rev` is the store's
    /// new monotonic revision.
    case sessionChanged(id: String, rev: Int64)
    /// The session finished finalizing: its folder and photos are gone.
    case sessionFinalized(id: String)
    /// Declared files of a session landed: `verified` of `required` are complete.
    case uploadProgress(id: String, verified: Int, required: Int)
    /// The Immich queue's depth changed.
    case immichChanged(pending: Int64, failed: Int64)
    /// The consumer fell behind: changes were dropped instead of queued, so the
    /// listener refetches its whole view — the session list, the open session
    /// and the queue depth — and continues from the delivered `rev`s. Never a
    /// silent gap: an overflow always produces this case.
    case resync
}

// MARK: - Finalize

/// One Mac finalize request. Sessions are addressed by the store's opaque id;
/// the implementation resolves each to the folder Finalize moves.
public struct LibraryFinalizeRequest: Sendable, Equatable {
    public var sessionIDs: [String]
    /// Write keeper JPGs to the configured `dump/` folder ([finalize] in config).
    public var exportJPGs: Bool
    public var cropMode: CropExportMode
    /// The consent baseline the Finalize sheet showed, keyed by folder name:
    /// what the owner reviewed when the sheet opened (`finalizeSummary`). A
    /// session whose decisions, files or edits differ by the time the claim is
    /// taken is refused with nothing moved, so a phone edit made while the sheet
    /// was open cannot be archived behind the owner's back.
    public var expectations: [String: FinalizeConsentSnapshot]

    public init(sessionIDs: [String], exportJPGs: Bool, cropMode: CropExportMode,
                expectations: [String: FinalizeConsentSnapshot] = [:]) {
        self.sessionIDs = sessionIDs
        self.exportJPGs = exportJPGs
        self.cropMode = cropMode
        self.expectations = expectations
    }
}

/// What the Finalize sheet shows and what confirming it consents to.
public struct LibraryFinalizeSummary: Sendable, Equatable {
    public var session: SessionRecord
    public var stats: FinalizeStats
    /// The baseline to hand back in `LibraryFinalizeRequest.expectations`.
    public var consent: FinalizeConsentSnapshot

    public init(session: SessionRecord, stats: FinalizeStats,
                consent: FinalizeConsentSnapshot) {
        self.session = session
        self.stats = stats
        self.consent = consent
    }
}

/// What a finalize run did. `result` is Finalize's own tally (counts, retained
/// folders, archived names); `finalized` is the store's record of every session
/// the run committed, in run order.
public struct LibraryFinalizeOutcome: Sendable, Equatable {
    public var result: FinalizeResult
    public var finalized: [SessionRecord]
    /// A run that stopped after some sessions were already finalized: no error
    /// is thrown then, because the moves that did happen must still be reported
    /// and their derived data dropped. Nil when every requested session
    /// finalized. Thrown instead when the *first* session failed and nothing
    /// moved, so a plain refusal reads like one.
    public var failure: String?

    public init(result: FinalizeResult, finalized: [SessionRecord], failure: String? = nil) {
        self.result = result
        self.finalized = finalized
        self.failure = failure
    }
}

// MARK: - Errors

public enum LibraryClientError: Error, Equatable, Sendable, LocalizedError {
    /// The library root this client was handed is not one the current mode may
    /// open. Checked before any file or database is touched, so a refused root
    /// never gets a `.photocull/state.db`.
    case refusedRoot(path: String, reason: String)
    /// The session the caller addressed has no folder on disk any more, so a
    /// finalize has nothing to move.
    case sessionFolderMissing(sessionID: String)
    /// A finalize was refused before it moved anything: the session is writable
    /// again and nothing is queued for Immich. `reason` is what to show.
    case finalizeRefused(sessionID: String, reason: String)
    /// A finalize may have moved files and the session is held `recovering` for
    /// a repair (its recovery record says what to inspect).
    case finalizeFailed(sessionID: String, reason: String)
    /// The session exists but holds no such photo.
    case unknownPhoto(sessionID: String, stem: String)
    /// The stem has no file of the requested kind (no complete JPG, no display
    /// source at all).
    case imageUnavailable(sessionID: String, stem: String, variant: LibraryImageVariant)
    /// Ingest copied a card into these folders, but the store refused to register
    /// at least one of them as a session, so it is not in the store (and not in
    /// any list) until a later reconcile. The copies are on disk; this is never
    /// reported as a clean ingest.
    case ingestRegistrationFailed(folders: [String], reason: String)

    public var errorDescription: String? {
        switch self {
        case let .refusedRoot(path, reason):
            return "PhotoCull may not open \(path): \(reason)"
        case let .unknownPhoto(_, stem):
            return "This session has no photo \(stem)."
        case let .imageUnavailable(_, stem, variant):
            return variant == .original
                ? "No full-resolution JPG is available for \(stem)."
                : "No displayable file is available for \(stem)."
        case let .sessionFolderMissing(sessionID):
            return "Session \(sessionID) has no folder on disk any more."
        case let .finalizeRefused(_, reason), let .finalizeFailed(_, reason):
            return reason
        case let .ingestRegistrationFailed(folders, reason):
            return "Copied \(folders.count) folder(s) but could not register them: \(reason)"
        }
    }
}

// MARK: - The client

/// Everything the Mac UI needs from a library, in the library's own terms.
public protocol LibraryClient: Sendable {
    /// The configuration this client serves. A Settings change builds a new
    /// client; a client never changes its library underneath the UI.
    var configuration: PCConfig { get }
    var mode: LibraryMode { get }

    /// Open and recovering sessions, newest first, after reconciling the inbox
    /// against the store (and importing a legacy `.photocull.json` once).
    func sessions() async throws -> [LibrarySessionSummary]

    /// One session with its photos, decisions and edit stamps, reconciled the
    /// same way. A finalized session is refused.
    func session(id: String) async throws -> LibrarySessionSnapshot

    /// Merge stamped changes (the `POST /api/sessions/{id}/changes` batch) and
    /// return the session as the store now holds it. The returned `rev` is the
    /// authoritative one; the write also appears on `changes()`.
    func apply(changes: [SessionChange], sessionID: String) async throws -> LibrarySessionSnapshot

    /// Where the bytes of one photo are, for native display or a 1:1 read.
    func image(sessionID: String, stem: String,
               variant: LibraryImageVariant) async throws -> LibraryImageAsset

    /// Copy an SD card into the library and register the sessions it created, so
    /// they are in the store (and on every connected UI) the moment it returns.
    /// Throws `ingestRegistrationFailed` when the copy happened but a folder could
    /// not become a session: a partial ingest is never a silent success.
    func ingest(source: URL?,
                progress: @escaping @Sendable (IngestProgress) -> Void) async throws -> IngestResult

    /// What the Finalize sheet shows and consents to, per session: the store's
    /// decisions and edits, and the session folder's files as they are now.
    func finalizeSummary(sessionIDs: [String]) async throws -> [LibraryFinalizeSummary]

    /// Finalize sessions. Blocking file moves; call it off the main actor.
    func finalize(_ request: LibraryFinalizeRequest) async throws -> LibraryFinalizeOutcome

    /// Forget sessions the owner removed from disk (an empty session folder).
    /// The folder itself is the caller's native concern; this drops the rows.
    func discardSessions(ids: [String]) async throws

    /// The live change stream. Each call is its own subscription; the stream
    /// ends when the caller stops iterating.
    func changes() -> AsyncStream<LibraryChange>

    /// Ends this client's background work for good: the app calls it on the
    /// client it swaps out, so a retired client never keeps sending, uploading
    /// or streaming against state the new one now owns. Idempotent. A client
    /// with no background work of its own needs nothing (the default).
    func stop()
}

extension LibraryClient {
    public func stop() {}
}

// MARK: - Change relay

/// The bounded queue behind both clients' `changes()`.
///
/// The bus pushes and this relay holds at most `limit` changes for a consumer
/// that has not asked for them yet. A consumer further behind than that would
/// refetch everything anyway, so the whole backlog collapses to a single
/// `.resync`: an overflow is reported, never silent. Changes published after it
/// are queued normally — they postdate the refetch the consumer is about to do,
/// and `rev` makes a stale one harmless.
///
/// `AsyncStream(unfolding:)` pulls one element at a time, so only one `next()`
/// is ever suspended; `push`/`finish` resume it directly or queue behind it.
public final class ChangeRelay: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var pending: [LibraryChange] = []
    private var waiter: CheckedContinuation<LibraryChange?, Never>?
    private var finished = false

    public init(limit: Int) { self.limit = limit }

    public func push(_ change: LibraryChange) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: change)
            return
        }
        pending.append(change)
        if pending.count > limit { pending = [.resync] }
        lock.unlock()
    }

    public func finish() {
        lock.lock()
        finished = true
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: nil)
    }

    public func next() async -> LibraryChange? {
        if let ready = drain() { return ready }
        if isFinished() { return nil }
        return await withCheckedContinuation { continuation in
            // Locked again here (a synchronous closure): a push between the two
            // checks above and this point must not be lost.
            lock.lock()
            if !pending.isEmpty {
                let change = pending.removeFirst()
                lock.unlock()
                continuation.resume(returning: change)
                return
            }
            if finished {
                lock.unlock()
                continuation.resume(returning: nil)
                return
            }
            waiter = continuation
            lock.unlock()
        }
    }

    /// One queued change, or nil. Synchronous, so the lock never spans an `await`.
    private func drain() -> LibraryChange? {
        lock.lock()
        defer { lock.unlock() }
        return pending.isEmpty ? nil : pending.removeFirst()
    }

    private func isFinished() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }
}
