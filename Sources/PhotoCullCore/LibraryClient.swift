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

    public init(session: SessionRecord, photos: [PhotoRecord],
                decisions: [DecisionRecord], counts: SessionCullCounts,
                upload: SessionUploadProgress) {
        self.session = session
        self.photos = photos
        self.decisions = decisions
        self.counts = counts
        self.upload = upload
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

    public init(sessionIDs: [String], exportJPGs: Bool, cropMode: CropExportMode) {
        self.sessionIDs = sessionIDs
        self.exportJPGs = exportJPGs
        self.cropMode = cropMode
    }
}

/// What a finalize run did. `result` is Finalize's own tally (counts, retained
/// folders, archived names); `finalized` is the store's record of every session
/// the run committed, in run order.
public struct LibraryFinalizeOutcome: Sendable, Equatable {
    public var result: FinalizeResult
    public var finalized: [SessionRecord]

    public init(result: FinalizeResult, finalized: [SessionRecord]) {
        self.result = result
        self.finalized = finalized
    }
}

// MARK: - Errors

public enum LibraryClientError: Error, Equatable, Sendable {
    /// The library root this client was handed is not one the current mode may
    /// open. Checked before any file or database is touched, so a refused root
    /// never gets a `.photocull/state.db`.
    case refusedRoot(path: String, reason: String)
    /// The session exists but holds no such photo.
    case unknownPhoto(sessionID: String, stem: String)
    /// The stem has no file of the requested kind (no complete JPG, no display
    /// source at all).
    case imageUnavailable(sessionID: String, stem: String, variant: LibraryImageVariant)
    /// Mac Finalize is not wired through the client yet: it needs AppState's
    /// context (dump exports, macOS Trash, the Immich render pass and its
    /// progress/toast reporting). Slice 3b.
    case finalizePendingAppState(sessionID: String)
    /// Ingest copied a card into these folders, but the store refused to register
    /// at least one of them as a session, so it is not in the store (and not in
    /// any list) until a later reconcile. The copies are on disk; this is never
    /// reported as a clean ingest.
    case ingestRegistrationFailed(folders: [String], reason: String)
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

    /// Finalize sessions. Blocking file moves; call it off the main actor.
    func finalize(_ request: LibraryFinalizeRequest) async throws -> LibraryFinalizeOutcome

    /// The live change stream. Each call is its own subscription; the stream
    /// ends when the caller stops iterating.
    func changes() -> AsyncStream<LibraryChange>
}
