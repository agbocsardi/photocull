import Foundation

// CullEvents.swift — the in-process live-sync broadcaster behind
// `GET /api/events` (docs/ARCHITECTURE.md §3.1).
//
// One `CullEventBus` per running host. Every component that changes state —
// the culling backend, the upload receiver, the finalizer and the Immich
// uploader — publishes after its write has committed; the SSE route hands those
// events to connected clients and nothing else reads them.
//
// The bus is deliberately small: no replay, no history, no server-side state
// worth recovering. A client that is disconnected gets no backlog and falls back
// to `rev` polling (§3.1); what it misses is a notification, never data.

/// One lightweight notification on `GET /api/events`. The wire form is one SSE
/// `event: <name>` frame with a JSON `data:` line; field names are the contract.
public enum CullEvent: Sendable, Equatable {
    /// A session's photos or decisions changed; `rev` is the store's new monotonic
    /// revision, so a client can tell whether it already has that state.
    case sessionUpdated(id: String, rev: Int64)
    /// A session finished finalizing: its folder and photos are gone.
    case sessionFinalized(id: String)
    /// An upload session advanced: `verified` of `required` declared files are
    /// complete on the host.
    case uploadProgress(id: String, verified: Int, required: Int)
    /// The Immich queue's depth changed (a row settled, or a finalize enqueued).
    case immichUpdated(pending: Int64, failed: Int64)

    public var name: String {
        switch self {
        case .sessionUpdated: return "session_updated"
        case .sessionFinalized: return "session_finalized"
        case .uploadProgress: return "upload_progress"
        case .immichUpdated: return "immich_updated"
        }
    }

    /// The `data:` JSON. Optional fields are left out entirely, so a listener
    /// that does not know `rev` still reads the `id`.
    public var data: String {
        switch self {
        case let .sessionUpdated(id, rev):
            return Self.json(Body(id: id, rev: rev))
        case let .sessionFinalized(id):
            return Self.json(Body(id: id))
        case let .uploadProgress(id, verified, required):
            return Self.json(Body(id: id, verified: verified, required: required))
        case let .immichUpdated(pending, failed):
            return Self.json(Body(pending: pending, failed: failed))
        }
    }

    /// One SSE frame. The trailing blank line is what ends the event.
    public var frame: String {
        "event: \(name)\ndata: \(data)\n\n"
    }

    /// The wire body: every key is optional, and the ones a case does not carry
    /// are omitted (synthesised `Optional` encoding), so the JSON is minimal.
    private struct Body: Encodable {
        var id: String?
        var rev: Int64?
        var verified: Int?
        var required: Int?
        var pending: Int64?
        var failed: Int64?
    }

    private static func json(_ body: Body) -> String {
        guard let data = try? JSONEncoder().encode(body) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Fans one host's events out to its connected SSE clients (docs/ARCHITECTURE.md
/// §3.1). Publishing is a cheap, lock-guarded yield to each subscriber's own
/// buffered stream, so it can be called from any thread or actor and never waits
/// on a slow client.
///
/// A client that disconnects is dropped: its continuation's `onTermination`
/// removes the subscription, and a subscriber whose buffer overflows simply
/// loses the oldest notification (a client resynchronises from `rev`).
public final class CullEventBus: @unchecked Sendable {
    /// Per-client buffer. Notifications are tiny and replaceable, so the newest
    /// ones are the ones worth keeping.
    private static let bufferSize = 256

    private let lock = NSLock()
    private var subscribers: [Int: AsyncStream<CullEvent>.Continuation] = [:]
    private var observers: [Int: @Sendable (CullEvent) -> Void] = [:]
    private var nextID = 1

    public init() {}

    /// Publishes to every connected client. Never blocks on a client.
    public func publish(_ event: CullEvent) {
        lock.lock()
        let live = Array(subscribers.values)
        let handlers = Array(observers.values)
        lock.unlock()
        for subscriber in live { subscriber.yield(event) }
        for handler in handlers { handler(event) }
    }

    /// Calls `handler` synchronously on the publishing thread for every event,
    /// with no buffer in between: for an in-process consumer that keeps its own
    /// bounded queue (a `LibraryClient` change stream). `handler` must be quick
    /// and never block. Returns a token for `removeObserver`.
    public func observe(_ handler: @escaping @Sendable (CullEvent) -> Void) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let id = nextID
        nextID += 1
        observers[id] = handler
        return id
    }

    public func removeObserver(_ id: Int) {
        lock.lock()
        observers[id] = nil
        lock.unlock()
    }

    /// One client's event stream. The subscription ends — and is forgotten —
    /// when the consumer stops (a disconnect) or calls `finish()`.
    ///
    /// The default buffer is the SSE policy: a slow HTTP client loses the oldest
    /// notification and resynchronises from `rev`.
    public func subscribe() -> AsyncStream<CullEvent> {
        subscribe(bufferingPolicy: .bufferingNewest(Self.bufferSize))
    }

    /// Same, with the subscriber's own buffer.
    public func subscribe(
        bufferingPolicy: AsyncStream<CullEvent>.Continuation.BufferingPolicy
    ) -> AsyncStream<CullEvent> {
        AsyncStream(bufferingPolicy: bufferingPolicy) { continuation in
            lock.lock()
            let id = nextID
            nextID += 1
            subscribers[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in self?.remove(id) }
        }
    }

    /// Connected clients right now. Diagnostics and tests only.
    public var subscriberCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return subscribers.count
    }

    private func remove(_ id: Int) {
        lock.lock()
        subscribers[id] = nil
        lock.unlock()
    }
}
