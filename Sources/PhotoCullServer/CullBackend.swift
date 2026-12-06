import Foundation

/// One preview image, either as a local file or as bytes.
public struct PreviewAsset: Sendable {
    /// Local file the server reads the JPEG from (Mac host).
    public var fileURL: URL?
    /// In-memory JPEG bytes (hosts without a local file).
    public var data: Data?
    /// Opaque cache token: the same etag means the same bytes. Quoting and
    /// `If-None-Match` matching are handled by the server.
    public var etag: String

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
    /// 500 — the backend failed.
    case failure(String)
}

/// Everything the HTTP layer needs from a culling host.
///
/// Path parameters (`date`, `stem`) are passed through verbatim: the backend
/// validates them and answers `CullBackendError.notFound`, so the server never
/// builds a file path from request input.
public protocol CullBackend: Sendable {
    /// Display name returned by `GET /api/health`.
    var hostName: String { get }

    /// Library mode returned by `GET /api/health`: `dev`, `real` or `fixture`.
    var libraryMode: String { get }

    /// Newest first.
    func listSessions() async throws -> [SessionSummary]

    func sessionDetail(date: String) async throws -> SessionDetail

    func preview(date: String, stem: String) async throws -> PreviewAsset

    /// Applies already validated and clock-clamped changes with the sidecar
    /// merge rules, then returns the full session body.
    func applyChanges(date: String, changes: [SessionChange]) async throws -> SessionDetail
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
    /// Largest rendered edit body accepted.
    var maxEditBytes: Int { get }
    /// Largest manifest body accepted.
    var maxManifestBytes: Int { get }

    func saveManifest(date: String, body: Data) async throws -> SyncStatusResponse
    func status(date: String) async throws -> SyncStatusResponse
    func storePreview(date: String, stem: String, jpeg: Data) async throws
    /// Stores a Mac-rendered edited keeper for `stem` (§7). `renderedRotation`
    /// is the quarter-turn count the Mac rendered it with (nil when the client
    /// sent none); it is stored beside the render so this host's Finalize can
    /// refuse a render the session has moved past (§8).
    func storeEdit(date: String, stem: String, jpeg: Data, renderedRotation: Int?) async throws
    /// Withdraws `stem`'s stored edit: the photo needs none any more.
    func withdrawEdit(date: String, stem: String) async throws
    /// Opens `name` for writing at `offset`, which must equal the bytes held.
    func beginUpload(date: String, name: String, offset: Int64) async throws -> any SyncUploadSink
}

/// Finalizes a session where its photos live (docs/REMOTE-CULL.md §8).
///
/// Only hosts that own the files hand one to the server, so only
/// `photocull-serve` has the route: the Mac app keeps finalizing through its
/// own UI, and its embedded API answers 404 there.
public protocol SessionFinalizer: Sendable {
    /// Moves the session's photos as §8 describes and returns the summary of
    /// what moved (the folder itself is gone afterwards). Validates `date`
    /// itself, like every other backend call.
    func finalize(date: String) async throws -> SessionSummary

    /// The Immich hand-off's queue depth, when this host has one (§9). A host
    /// without one returns nil, and `GET /api/health` omits the field (§3).
    func immichHealth() async -> ImmichHealth?
}

public extension SessionFinalizer {
    func immichHealth() async -> ImmichHealth? { nil }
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
