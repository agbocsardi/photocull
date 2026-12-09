import Foundation

/// One preview image, either as a local file or as bytes.
public struct PreviewAsset: Sendable {
    /// Local file the server reads the JPEG from (Mac host).
    public var fileURL: URL?
    /// In-memory JPEG bytes (hosts without a local file).
    public var data: Data?
    /// Opaque cache token: the same etag means the same bytes. Quoting and
    /// `If-None-Match` matching are handled by the server.
    ///
    /// `nil` means "no validator is recorded for these bytes": the server then
    /// stamps the descriptor it reads them from in the same request and answers
    /// revalidating, so a `304` can never describe other bytes.
    public var etag: String?

    /// A file whose bytes are content-addressed by `etag` (an uploaded preview,
    /// or an original whose `jpg_sha256` the store holds): safe to cache
    /// `immutable`.
    public init(fileURL: URL, etag: String) {
        self.fileURL = fileURL
        self.data = nil
        self.etag = etag
    }

    public init(data: Data, etag: String) {
        self.fileURL = nil
        self.data = data
        self.etag = etag
    }

    /// A file with no recorded validator. The server derives the ETag from the
    /// `(size, mtime)` of the exact descriptor it reads and serves it
    /// revalidating.
    public init(liveFile: URL) {
        self.fileURL = liveFile
        self.data = nil
        self.etag = nil
    }
}

/// Backend failures that map onto the contract's status codes.
public enum CullBackendError: Error, Sendable, Equatable {
    /// 400 — the request was well formed HTTP but cannot be satisfied as sent.
    case badRequest(String)
    /// 404 — unknown session or stem.
    case notFound(String)
    /// 409 — the session is locked (for example Finalize is running); retry later.
    case locked(String)
    /// 409 — the request conflicts with the session's current state: photos are
    /// still undecided, or a destination already holds that name.
    case conflict(String)
    /// 409 — a server-side Finalize already moved this date, so no upload for it
    /// is accepted any more (§7). The body adds `"finalized": true`.
    case finalized(String)
    /// 410 — the session is finalized: it exists no more, and a plain 404 would
    /// read like a typo to a client that is still showing it.
    case gone(String)
    /// 500 — the backend failed.
    case failure(String)
}

/// Everything the HTTP layer needs from a culling host.
///
/// Sessions are addressed by an opaque `id` (docs/ARCHITECTURE.md §3.1): path
/// parameters (`id`, `stem`) are passed through verbatim and the backend
/// compares them against its own rows, answering `CullBackendError.notFound`, so
/// the server never builds a file path from request input.
public protocol CullBackend: Sendable {
    /// Display name returned by `GET /api/health`.
    var hostName: String { get }

    /// Library mode returned by `GET /api/health`: `dev`, `real` or `fixture`.
    var libraryMode: String { get }

    /// Newest first.
    func listSessions() async throws -> [SessionSummary]

    func sessionDetail(id: String) async throws -> SessionDetail

    func preview(id: String, stem: String) async throws -> PreviewAsset

    /// The full-res JPG of a stem whose JPG is complete, for a client's 1:1 zoom.
    /// When the store holds the JPG's `jpg_sha256` the ETag is that hash and the
    /// response may be `immutable`; otherwise the server stamps the descriptor it
    /// reads and the client revalidates.
    func original(id: String, stem: String) async throws -> PreviewAsset

    /// Applies already validated and clock-clamped changes with the store's
    /// per-field LWW merge, then returns the full session body.
    func applyChanges(id: String, changes: [SessionChange]) async throws -> SessionDetail
}

/// Receives a Mac's library (docs/REMOTE-CULL.md §7). Only hosts that accept
/// uploads (photocull-serve) hand one to the server; without it the
/// `/api/sync` routes do not exist. Like `CullBackend`, it validates every
/// `date` and `name` itself.
public protocol SyncReceiver: Sendable {
    /// Largest original body accepted per file.
    var maxFileBytes: Int64 { get }
    /// Largest preview body accepted.
    var maxPreviewBytes: Int { get }
    /// Largest manifest body accepted.
    var maxManifestBytes: Int { get }

    func saveManifest(date: String, body: Data) async throws -> SyncStatusResponse
    func status(date: String) async throws -> SyncStatusResponse
    func storePreview(date: String, stem: String, jpeg: Data) async throws
    /// Opens `name` for writing at `offset`, which must equal the bytes held.
    func beginUpload(date: String, name: String, offset: Int64) async throws -> any SyncUploadSink
}

/// Receives a client's upload session (docs/ARCHITECTURE.md §3.2). Only hosts
/// that accept uploads (`photocull-serve`) hand one to the server; without it the
/// `/api/uploads` routes do not exist, exactly like `SyncReceiver`.
///
/// Like `CullBackend`, it validates every `id`, `name` and `stem` itself: the
/// server passes path input through verbatim and never builds a file path from
/// it.
public protocol UploadReceiver: Sendable {
    /// Largest original partial upload accepted per request.
    var maxFileBytes: Int64 { get }
    /// Largest preview body accepted.
    var maxPreviewBytes: Int { get }
    /// Largest manifest body accepted.
    var maxManifestBytes: Int { get }

    /// Creates or resumes the session and declares its files. Idempotent.
    func declare(_ manifest: UploadManifestBody) async throws -> UploadSessionResponse
    /// Per-file upload state and preview readiness of one session.
    func uploadStatus(sessionID: String) async throws -> UploadSessionResponse
    /// Stores a client-rendered preview, so it can be served before the original.
    func storePreview(sessionID: String, stem: String, jpeg: Data) async throws
    /// Opens `name` for writing at `offset`, which must equal the bytes held.
    func beginUpload(sessionID: String, name: String, offset: Int64) async throws -> any UploadSink
}

/// One upload request's destination. Owned by one request; blocking writes.
public protocol UploadSink: AnyObject {
    func write(_ bytes: UnsafeRawBufferPointer) throws
    /// Verifies and commits a complete file, or reports the bytes held.
    func finish() throws -> UploadFileStatusResponse
}

/// Finalizes a session where its photos live (docs/REMOTE-CULL.md §8).
///
/// Only hosts that own the files hand one to the server, so only
/// `photocull-serve` has the route: the Mac app keeps finalizing through its
/// own UI, and its embedded API answers 404 there.
public protocol SessionFinalizer: Sendable {
    /// Moves the session's photos as §8 describes and returns the summary of
    /// what moved (the folder itself is gone afterwards). The host resolves the
    /// id to its session itself, like every other backend call.
    /// `expectedRev`, when given, is the session revision the caller reviewed:
    /// the claim is refused (409) if the session has changed since.
    func finalize(sessionID: String, expectedRev: Int64?) async throws -> SessionSummary
}

extension SessionFinalizer {
    public func finalize(sessionID: String) async throws -> SessionSummary {
        try await finalize(sessionID: sessionID, expectedRev: nil)
    }
}

/// The Immich uploader's queue, as the API asks about it
/// (docs/ARCHITECTURE.md §3.1, §5). Handed to the server only by a host with a
/// configured Immich target, so `/api/immich/*` and the `immich` health field
/// exist exactly where uploads do.
///
/// `ImmichUploader` is the production implementation: it owns the queue and the
/// worker, so a retry triggered here becomes a real attempt rather than a queue
/// edit nobody drains.
public protocol ImmichQueueHost: Sendable {
    /// Pending/done/failed counts plus the failed rows and their reasons.
    func immichStatus() async throws -> ImmichStatusResponse
    /// Requeues every failed row and returns how many are pending again.
    func retryFailedImmich() async throws -> Int
}

/// One upload request's destination. Owned by one request; blocking writes.
public protocol SyncUploadSink: AnyObject {
    func write(_ bytes: UnsafeRawBufferPointer) throws
    /// Verifies and commits a complete file, or reports the bytes held.
    func finish() throws -> SyncFileStatus
}

/// Receiver failures beyond `CullBackendError`.
public enum SyncReceiverError: Error, Sendable, Equatable {
    /// 413 — more bytes than declared or allowed.
    case tooLarge(String)
    /// 422 — the complete file's SHA-256 did not match; the staged bytes are gone.
    case hashMismatch(String)
}
