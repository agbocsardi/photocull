#if canImport(Darwin)
import Darwin
import Foundation
import PhotoCullCore
import PhotoCullImage
import PhotoCullServer

// RemoteEventStream.swift — the Home Server client's live sync: the
// `GET /api/events` SSE reader with reconnect backoff, and the `rev` poll that
// stands in for it while the stream is down (docs/ARCHITECTURE.md §3.1).
extension RemoteLibraryClient {
    // MARK: - SSE reader

    /// One subscription's reader: connect, parse frames, reconnect with backoff
    /// until the consumer stops iterating. A successful connect after the first
    /// yields `.resync` (the bus has no replay) and drains the outbox.
    ///
    /// Static, holding the client weakly: only for one connection (or one
    /// poll) at a time, never across the reconnect wait, so a client nobody
    /// holds is not kept alive by its own reader.
    static func readEvents(client weakClient: WeakClient, into continuation: ChangeRelay) async {
        var delay = initialReconnectDelay
        // §3.1: while the stream is down, the session list's `rev`s stand in
        // for it. Nil until the first poll of an outage.
        var polledRevs: [String: Int64]?
        while !Task.isCancelled {
            guard let connected = await connectOnce(weakClient, polledRevs: &polledRevs,
                                                    delay: delay, into: continuation) else {
                return
            }
            // A host that answered and then dropped starts from the first wait,
            // so a flapping connection is not punished with minutes of silence.
            delay = connected ? initialReconnectDelay : min(delay * 2, maxReconnectDelay)
            if Task.isCancelled { return }
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
        }
    }

    /// One connection (or, failing that, one `rev` poll) with the client held
    /// strongly for its duration only. Nil when the client is gone.
    private static func connectOnce(_ weakClient: WeakClient, polledRevs: inout [String: Int64]?,
                                    delay: Double, into continuation: ChangeRelay) async -> Bool? {
        guard let client = weakClient.value else { return nil }
        let connected: Bool
        do {
            connected = try await client.streamEvents(into: continuation)
        } catch {
            if Task.isCancelled { return nil }
            client.log("events: \(error.localizedDescription); reconnecting in \(Int(delay))s")
            connected = false
        }
        if connected {
            polledRevs = nil
        } else if !Task.isCancelled {
            polledRevs = await client.pollRevs(previous: polledRevs, into: continuation)
        }
        return connected
    }

    final class WeakClient: @unchecked Sendable {
        weak var value: RemoteLibraryClient?
        init(_ value: RemoteLibraryClient) { self.value = value }
    }

    /// One `rev` poll while the event stream is down: the first successful
    /// poll of an outage says `.resync` (what happened before it is unknown),
    /// later ones name each session whose `rev` moved, and a session that
    /// appeared or left the list is a `.resync` too. An unreachable host
    /// keeps the previous baseline.
    func pollRevs(previous: [String: Int64]?,
                          into continuation: ChangeRelay) async -> [String: Int64]? {
        guard let reply = try? await send("GET", path: "/api/sessions"), reply.status == 200,
              let body = try? JSONDecoder().decode(SessionsResponse.self, from: reply.body) else {
            return previous
        }
        var revs: [String: Int64] = [:]
        for summary in body.sessions { revs[summary.id] = summary.rev }
        guard let previous, Set(previous.keys) == Set(revs.keys) else {
            // A spool session the host stopped listing is asked about: only
            // its `410` (in `fetchDetail`) drops the local copy.
            let spoolIDs = Set(((try? store.spoolSessions()) ?? []).filter(\.registered).map(\.id))
            for id in spoolIDs.subtracting(revs.keys).sorted() {
                _ = try? await fetchDetail(id: id)
            }
            continuation.push(.resync)
            return revs
        }
        for (id, rev) in revs.sorted(by: { $0.key < $1.key }) where previous[id] != rev {
            continuation.push(.sessionChanged(id: id, rev: rev))
        }
        return revs
    }

    /// Reads one connection until it ends: `true` once the host answered with a
    /// stream (however it ended), throws when no stream was had at all.
    func streamEvents(into continuation: ChangeRelay) async throws -> Bool {
        try await requireHealth()
        // However this connection ends, the next one re-checks the host.
        defer { forgetHealth() }
        return try await transport.stream(path: "/api/events") { bytes, response in
            guard let http = response as? HTTPURLResponse else {
                throw RemoteLibraryError.serverError(status: 0,
                                                     message: "the event response is not HTTP")
            }
            guard http.statusCode == 200 else {
                throw RemoteLibraryError.serverError(status: http.statusCode,
                                                     message: "the event stream answered HTTP "
                                                         + "\(http.statusCode)")
            }
            let reconnected: Bool = withStateLock { () -> Bool in
                let seen = sawEventConnect
                sawEventConnect = true
                return seen
            }
            if reconnected {
                // Whatever happened while the stream was down is not replayed.
                continuation.push(.resync)
            }
            withStateLock { liveEventStreams += 1 }
            defer { withStateLock { liveEventStreams -= 1 } }
            kickOutboxFlush()
            kickUploader()
            log("events: connected")

            // Frames are split on the blank line that ends them. They are read from
            // the byte stream rather than through `AsyncBytes.lines`, which would
            // keep the frame delimiter to itself: a frame's last line would then
            // never look complete to a line-at-a-time parser.
            var pending: [UInt8] = []
            for try await byte in bytes {
                if Task.isCancelled { return true }
                pending.append(byte)
                guard let end = Self.frameTerminator(ending: pending) else { continue }
                let frame = String(decoding: pending.dropLast(end), as: UTF8.self)
                pending.removeAll(keepingCapacity: true)
                handleFrame(frame, into: continuation)
            }
            return true
        }
    }

    /// How many bytes end `pending` as an SSE frame terminator: a blank line,
    /// LF or CRLF. Nil while the frame is still arriving.
    static func frameTerminator(ending pending: [UInt8]) -> Int? {
        let count = pending.count
        if count >= 2, pending[count - 1] == 0x0A, pending[count - 2] == 0x0A { return 2 }
        if count >= 3, pending[count - 1] == 0x0A, pending[count - 2] == 0x0D,
           pending[count - 3] == 0x0A {
            return 3
        }
        return nil
    }

    /// One complete frame: its `event:` name and `data:` payload. A `:` line is
    /// the heartbeat, not an event.
    func handleFrame(_ frame: String,
                             into continuation: ChangeRelay) {
        var name = ""
        var data = ""
        for raw in frame.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(raw)
            if line.hasSuffix("\r") { line.removeLast() }
            if line.isEmpty || line.hasPrefix(":") { continue }
            if line.hasPrefix("event:") {
                name = line.dropFirst("event:".count).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
                if !data.isEmpty { data += "\n" }
                data += line.dropFirst("data:".count).trimmingCharacters(in: .whitespaces)
            }
        }
        if !name.isEmpty || !data.isEmpty {
            dispatch(event: name, data: data, into: continuation)
        }
    }

    func dispatch(event name: String, data: String,
                          into continuation: ChangeRelay) {
        let payload = Data(data.utf8)
        switch name {
        case "session_updated":
            guard let body = try? JSONDecoder().decode(EventBody.self, from: payload),
                  let id = body.id else { return }
            continuation.push(.sessionChanged(id: id, rev: body.rev ?? 0))
        case "session_finalized":
            guard let body = try? JSONDecoder().decode(EventBody.self, from: payload),
                  let id = body.id else { return }
            // The host no longer serves its photos: drop what is cached for it
            // and the spool copy, whose rejected RAWs were the only bytes left.
            guard commit({ () -> Void in
                purgeSessionCaches(sessionID: id)
                dropSpool(sessionID: id)
            }) != nil else { return }
            continuation.push(.sessionFinalized(id: id))
        case "upload_progress":
            guard let body = try? JSONDecoder().decode(EventBody.self, from: payload),
                  let id = body.id else { return }
            continuation.push(.uploadProgress(id: id,
                                               verified: body.verified ?? 0,
                                               required: body.required ?? 0))
        case "immich_updated":
            // The Immich frame is the only one with no session.
            guard let body = try? JSONDecoder().decode(EventBody.self, from: payload) else { return }
            continuation.push(.immichChanged(pending: body.pending ?? 0,
                                              failed: body.failed ?? 0))
        default:
            break
        }
    }

    /// The union of the fields the four `GET /api/events` frames carry; each
    /// case reads only the ones it documents.
    struct EventBody: Decodable {
        var id: String?
        var rev: Int64?
        var verified: Int?
        var required: Int?
        var pending: Int64?
        var failed: Int64?
    }
}
#endif
