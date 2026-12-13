import XCTest
@testable import PhotoCull

final class RoundTests: XCTestCase {
    func testTenThousandPhotosStillMakeSmallRounds() {
        let frames = (0..<10_000).map { Frame(id: String($0)) }
        let first = Recipe().select(frames, marks: [:])
        XCTAssertEqual(first.count, 10)
        let seen = Set(first.map(\.id))
        let second = Recipe().select(frames, marks: [:], recent: seen)
        XCTAssertEqual(second.first?.id, "10")
        XCTAssertTrue(seen.isDisjoint(with: second.map(\.id)))
        XCTAssertEqual(Recipe(count: 5, order: .oldest).select(frames, marks: [:]).first?.id, "9999")
        let mix = Recipe(count: 20, order: .mix).select(frames, marks: [:])
        XCTAssertEqual(Set(mix.map(\.id)).count, 20)
    }

    func testCombinedFiltersAndProtectedFavorites() {
        let photos = [
            Frame(id: "a", width: 10, height: 20, located: true, kinds: [.live, .hdr]),
            Frame(id: "b", width: 10, height: 20, favorite: true, located: true, kinds: [.live]),
            Frame(id: "c", width: 10, height: 20, located: true, kinds: [.screenshot]),
            Frame(id: "d", width: 20, height: 10, located: true, kinds: [.live]),
            Frame(id: "e", width: 10, height: 20, kinds: [.live])
        ]
        let recipe = Recipe(kind: .live, shape: .tall, place: .tagged)
        XCTAssertEqual(recipe.select(photos, marks: [:]).map(\.id), ["a"])
        XCTAssertTrue(recipe.select(photos, marks: ["a": .later]).isEmpty)
        XCTAssertTrue(recipe.select(photos, marks: [:], members: ["b", "c"]).isEmpty)
        XCTAssertEqual(Recipe(mark: .later).select(photos, marks: ["a": .later]).map(\.id), ["a"])
        XCTAssertEqual(Recipe(favorites: .only).select(photos, marks: [:]).map(\.id), ["b"])
    }

    func testCalendarDaysAndMemories() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Amsterdam"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 29)))
        let yearAgo = try XCTUnwrap(calendar.date(byAdding: .year, value: -1, to: now))
        let photos = [Frame(id: "tomorrow", date: now.addingTimeInterval(23 * 3600)),
                      Frame(id: "late", date: now.addingTimeInterval(23 * 3600 - 1)),
                      Frame(id: "morning", date: now), Frame(id: "past", date: yearAgo), Frame(id: "missing")]
        let range = Recipe(period: .custom, start: now, end: now)
        XCTAssertEqual(range.select(photos, marks: [:], calendar: calendar).map(\.id), ["late", "morning"])
        let memories = Recipe(period: .memories).select(photos, marks: [:], now: now, calendar: calendar)
        XCTAssertEqual(memories.map(\.id), ["past"])
        let day = Recipe(period: .oneDay).select(photos, marks: [:], calendar: calendar)
        XCTAssertFalse(day.isEmpty)
        XCTAssertEqual(Set(day.compactMap { $0.date.map { calendar.startOfDay(for: $0) } }).count, 1)
    }

    func testUndoFromEndRestoresPriorChoice() {
        var round = Round(title: "Test", frames: [Frame(id: "a"), Frame(id: "b")])
        round.record(.later, before: .fresh)
        round.record(.keep, before: .reject)
        XCTAssertNil(round.current)
        XCTAssertEqual(round.undo()?.before, .reject)
        XCTAssertEqual(round.current?.id, "b")
        XCTAssertEqual(round.undo()?.choice, .later)
        XCTAssertNil(round.undo())
        XCTAssertEqual(round.cursor, 0)
    }

    func testArtworkAndOriginalAspectRatios() async throws {
        for name in ["Clearing", "LastLight"] {
            let image = try XCTUnwrap(UIImage(named: name))
            XCTAssertEqual(image.size.width / image.size.height, 1.5, accuracy: 0.0001)
        }
        for name in ["Aperture", "Bilberry", "Edelweiss1", "Edelweiss2", "Edelweiss3", "Edelweiss4", "Edelweiss5"] { XCTAssertNotNil(UIImage(named: name)) }
        let ratios: [CGFloat] = [4/5, 16/9, 5/7, 1, 3/2, 7/3]
        XCTAssertEqual(Frame.samples.count, ratios.count)
        for (i, ratio) in ratios.enumerated() {
            let frame = Frame(id: "sample", sample: i)
            let image = try await Preview.load(frame, server: nil, small: false)
            XCTAssertEqual(image.size.width / image.size.height, ratio, accuracy: 0.0001)
            let rotated = Preview.render(image, edits: PhotoEdits(rotation: 1, tilt: 12))
            XCTAssertEqual(rotated.size.width / rotated.size.height, 1 / ratio, accuracy: 0.0001)
        }
        XCTAssertEqual(Photos.previewSize(width: 7200, height: 2400, edge: 360), CGSize(width: 360, height: 120))
        XCTAssertEqual(Photos.previewSize(width: 2000, height: 3000, edge: 360), CGSize(width: 240, height: 360))
    }

    func testPresetsRemainLockedWhileDraggingAndTurning() throws {
        let source = CGSize(width: 360, height: 540)
        for preset in CropAspect.allCases where preset != .free {
            var draft = CropDraft(PhotoEdits())
            draft.constrain(preset, size: source)
            for _ in 0..<4 {
                let size = draft.edits.turnedSize(source)
                let lock = try XCTUnwrap(preset.normalizedRatio(for: size))
                for i in [0.0, 0.5, 1.0] {
                    for j in [0.0, 0.5, 1.0] {
                        let box = draft.region
                        let grip = CGPoint(x: (box.minX + box.width * i) * size.width,
                                           y: (box.minY + box.height * j) * size.height)
                        draft.drag(from: box, point: grip, delta: CGSize(width: 32, height: 24), size: size)
                        XCTAssertEqual(draft.region.width / draft.region.height, lock, accuracy: 1e-8)
                        XCTAssertGreaterThanOrEqual(draft.region.minX, 0)
                        XCTAssertGreaterThanOrEqual(draft.region.minY, 0)
                        XCTAssertLessThanOrEqual(draft.region.maxX, 1.00001)
                        XCTAssertLessThanOrEqual(draft.region.maxY, 1.00001)
                    }
                }
                draft.turn(-1, source: source)
            }
            XCTAssertEqual(draft.rotation, 0)
        }
    }

    func testEditNormalizationAndFieldDeltas() {
        var draft = CropDraft(PhotoEdits())
        draft.region = CGRect(x: 0.001, y: 0, width: 0.998, height: 1)
        draft.tilt = -0.13
        XCTAssertNil(draft.edits.crop)
        XCTAssertEqual(draft.edits.tilt, -0.25)
        XCTAssertEqual(draft.edits.changes(from: PhotoEdits()), [.tilt(-0.25)])
        let before = draft.edits
        draft.region = CGRect(x: 0.5, y: 0, width: 0.01, height: 1)
        XCTAssertEqual(draft.edits.crop?.w, 0.02)
        XCTAssertEqual(draft.edits.changes(from: before), [.crop(draft.edits.crop)])
        XCTAssertEqual(before.changes(from: draft.edits), [.crop(nil)])
        draft.tilt = 51
        XCTAssertEqual(draft.edits.tilt, 45)
    }

    func testLocalEditsMigrateIndependentlyOfDecisions() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let old = Notebook(marks: ["photo": .keep])
        let data = try encoder.encode(old)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("adjustments"))
        var book = try decoder.decode(Notebook.self, from: data)
        let edits = PhotoEdits(rotation: 1, tilt: 2.5, crop: CropRect(x: 0.2, y: 0.1, w: 0.5, h: 0.7))
        book.save(edits, for: "photo")
        var reloaded = try decoder.decode(Notebook.self, from: encoder.encode(book))
        XCTAssertEqual(reloaded.adjustments?["photo"], edits)
        reloaded.save(PhotoEdits(), for: "photo")
        XCTAssertNil(reloaded.adjustments?["photo"])
        XCTAssertTrue(reloaded.outbox.changes.isEmpty)
        XCTAssertEqual(reloaded.marks["photo"], .keep)
    }

}

final class SyncTests: XCTestCase {
    func testPairingUsesOnlyOriginAndRestrictsPreviewRequests() throws {
        let pairing = try Pairing(link: " https://photos.example:8443/#token=sample_123-4 ")
        let preview = try pairing.request("/api/sessions/id/photos/A/preview?v=2")
        XCTAssertEqual(preview.url?.absoluteString, "https://photos.example:8443/api/sessions/id/photos/A/preview?v=2")
        XCTAssertEqual(preview.value(forHTTPHeaderField: "Authorization"), "Bearer sample_123-4")
        for path in ["https://other.example/api", "//other.example/api", "/api/../../index.html"] {
            XCTAssertThrowsError(try pairing.request(path))
        }
        for link in ["http://photos.example/#token=x", "https://photos.example/", "https://photos.example/?token=x",
                     "https://photos.example/#token=", "https://photos.example/#token=a%0Ab"] {
            XCTAssertThrowsError(try Pairing(link: link))
        }
    }

    func testAcknowledgementPreservesChangesMadeInFlightAndAcrossSessions() throws {
        var outbox = Outbox()
        outbox.enqueue(.decision(.keep), session: "one", stem: "A", now: 50)
        let sent = outbox.changes
        outbox.enqueue(.decision(.undecided), session: "one", stem: "A", now: 40)
        outbox.enqueue(.rotation(1), session: "one", stem: "A", now: 40)
        outbox.enqueue(.decision(.reject), session: "two", stem: "A", now: 40)
        outbox.acknowledge(sent)
        XCTAssertEqual(outbox.changes.map(\.at), [51, 52, 53])
        let persisted = try JSONEncoder().encode(outbox)
        let restored = try JSONDecoder().decode(Outbox.self, from: persisted)
        var detail = try JSONDecoder().decode(SessionDetail.self, from: FakeHost.detail)
        let photo = restored.overlay(detail).photos[0]
        XCTAssertEqual(photo.rotation, 1)
        XCTAssertEqual(photo.decision, .undecided)
        detail.id = "two"
        XCTAssertEqual(restored.overlay(detail).photos[0].decision, .reject)
        XCTAssertEqual(restored.overlay(detail).photos[0].rotation, 0)
    }

    func testRemoteFilterUsesHostMetadataAndTurnedDimensions() throws {
        var photo = try JSONDecoder().decode(SessionDetail.self, from: FakeHost.detail).photos[0]
        photo.rotation = 1
        photo.exif = PhotoExifSummary(model: "Example", pixelWidth: 800, pixelHeight: 600)
        let recipe = Recipe(mark: .keep, kind: .raw, shape: .tall, camera: "Example", search: "a")
        XCTAssertEqual(recipe.select([photo.frame], marks: ["A": .reject]).count, 1)
        XCTAssertTrue(photo.frame.kinds.contains(.edited))
        photo.rotation = 0
        XCTAssertTrue(recipe.select([photo.frame], marks: [:]).isEmpty)
    }

    func testCropClearIsExplicitNull() throws {
        var outbox = Outbox()
        outbox.enqueue(.crop(nil), session: "one", stem: "A")
        let wire = try JSONEncoder().encode(Edit.Wire(edit: outbox.changes[0]))
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [String: Any])
        XCTAssertTrue(value["value"] is NSNull)
        XCTAssertNil(value["session"])
    }

    func testV2RoundTrip() async throws {
        let server = try FakeHost.client()
        let health = try await server.connect()
        XCTAssertEqual(health.finalize, true)
        let sessions = try await server.sessions()
        XCTAssertEqual(sessions.map(\.id), ["one"])
        let detail = try await server.session("one")
        XCTAssertEqual(detail.photos[0].frame.kinds, [.raw])
        var outbox = Outbox()
        outbox.enqueue(.decision(.keep), session: detail.id, stem: "A")
        let reply = try await server.session(detail.id, changes: outbox.changes)
        XCTAssertEqual(reply.photos[0].decision, .keep)
        let summary = try await server.finalize(reviewed: reply)
        XCTAssertEqual(summary.status, "finalized")
    }

    func testFinalizeRejectsStaleAndUnfinishedSessions() async throws {
        let server = try FakeHost.client()
        var detail = try await server.session("one")
        detail.rev -= 1
        do {
            _ = try await server.finalize(reviewed: detail)
            XCTFail("Must not finalize a stale session")
        } catch CullError.message(let message) { XCTAssertTrue(message.contains("changed")) }
        detail.status = "recovering"
        XCTAssertFalse(detail.readyToFinalize)
        detail.status = "open"
        detail.photos[0].decision = .undecided
        XCTAssertFalse(detail.readyToFinalize)
    }

    func testLockedSessionDoesNotAcknowledge() async throws {
        do {
            _ = try await FakeHost.client().session("locked")
            XCTFail("Expected lock")
        } catch CullError.server(let code) { XCTAssertEqual(code, 409) }
    }

    func testSessionFilteringSortingSearchAndGroupingParity() {
        let sessions = [
            SessionSummary(id: "u", date: "undated", status: "open", rev: 1, total: 8, keep: 0, reject: 0, undecided: 8),
            SessionSummary(id: "d", date: "2026-03-10", status: "open", rev: 2, total: 5, keep: 3, reject: 2, undecided: 0, folder: "2026-03-10"),
            SessionSummary(id: "p", date: "2026-03-15", status: "open", rev: 3, total: 20, keep: 5, reject: 3, undecided: 12, folder: "Carpathians"),
            SessionSummary(id: "n", date: "2026-03-20", status: "open", rev: 4, total: 4, keep: 0, reject: 0, undecided: 4),
            SessionSummary(id: "a", date: "2026-03-18", status: "open", rev: 5, total: 10, keep: 0, reject: 0, undecided: 10, verified: 3, required: 10),
            SessionSummary(id: "e", date: "2026-03-01", status: "open", rev: 6, total: 0, keep: 0, reject: 0, undecided: 0),
            SessionSummary(id: "r", date: "2026-03-12", status: "recovering", rev: 7, total: 6, keep: 6, reject: 0, undecided: 0)
        ]

        // Newest puts undated last
        XCTAssertEqual(SessionQuery(filter: .all, sort: .newest).apply(to: sessions).map(\.id),
                       ["n", "a", "p", "r", "d", "e", "u"])
        // Oldest also puts undated last
        XCTAssertEqual(SessionQuery(filter: .all, sort: .oldest).apply(to: sessions).map(\.id),
                       ["e", "d", "r", "p", "a", "n", "u"])
        // Most undecided & Largest
        XCTAssertEqual(SessionQuery(filter: .all, sort: .mostUndecided).apply(to: sessions).prefix(3).map(\.id),
                       ["p", "a", "u"])
        XCTAssertEqual(SessionQuery(filter: .all, sort: .largest).apply(to: sessions).prefix(3).map(\.id),
                       ["p", "a", "u"])

        // Filter parity with macOS (All / Active / Done) + finer active states
        XCTAssertEqual(Set(SessionQuery(filter: .done).apply(to: sessions).map(\.id)), ["d"])
        XCTAssertEqual(Set(SessionQuery(filter: .active).apply(to: sessions).map(\.id)), ["u", "p", "n", "a", "e", "r"])
        XCTAssertEqual(Set(SessionQuery(filter: .inProgress).apply(to: sessions).map(\.id)), ["p"])
        XCTAssertEqual(Set(SessionQuery(filter: .unstarted).apply(to: sessions).map(\.id)), ["u", "n", "a", "e"])

        // Search matches folder name, raw ISO date, and trims whitespace
        XCTAssertEqual(SessionQuery(search: "  carpath ").apply(to: sessions).map(\.id), ["p"])
        XCTAssertEqual(SessionQuery(search: "2026-03-10").apply(to: sessions).map(\.id), ["d"])

        // Status grouping order
        let sections = SessionQuery(groupByStatus: true).sections(from: sessions)
        XCTAssertEqual(sections.map(\.group), [.readOnly, .arriving, .inProgress, .unstarted, .done])
        XCTAssertEqual(sections.first(where: { $0.group == .readOnly })?.items.map(\.id), ["r"])
        XCTAssertEqual(sections.first(where: { $0.group == .arriving })?.items.map(\.id), ["a"])
        XCTAssertEqual(sections.first(where: { $0.group == .done })?.items.map(\.id), ["d"])

        // Clear empty filter messages
        XCTAssertEqual(SessionQuery(filter: .done).emptyFilterMessage, "No sessions match “Done”.")
        XCTAssertEqual(SessionQuery(search: "autumn").emptyFilterMessage, "No sessions match “autumn”.")
        XCTAssertEqual(SessionQuery(filter: .active, search: "autumn").emptyFilterMessage, "No active sessions match “autumn”.")
    }

    func testPreviewCacheReusesAndClears() async throws {
        PreviewCache.shared.clear()
        let base = Frame(id: "sample-0", sample: 0)
        var rotated = base
        rotated.setEdits(PhotoEdits(rotation: 1))

        let pair = try await Preview.loadPair(base, server: nil)
        XCTAssertNotNil(PreviewCache.shared.cachedPair(for: base))
        XCTAssertNil(PreviewCache.shared.cachedDisplay(for: rotated, small: false))

        let editedPair = try await Preview.loadPair(rotated, server: nil)
        XCTAssertEqual(editedPair.display.size.width, pair.source.size.height, accuracy: 1)
        XCTAssertNotNil(PreviewCache.shared.cachedPair(for: rotated))

        PreviewCache.shared.clear()
        XCTAssertNil(PreviewCache.shared.cachedPair(for: base))
        XCTAssertNil(PreviewCache.shared.cachedPair(for: rotated))
    }
}

private final class FakeHost: URLProtocol {
    static let detail = Data(#"{"id":"one","date":"2026-01-01","rev":7,"status":"open","last_index":0,"photos":[{"stem":"A","hasRaw":true,"decision":"keep","preview":"/api/sessions/one/photos/A/preview?v=123"}]}"#.utf8)
    static func client() throws -> Server {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeHost.self]
        return Server(pairing: try Pairing(link: "https://mock.invalid/#token=sample"), transport: URLSession(configuration: config))
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        XCTAssertEqual(url.host, "mock.invalid")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sample")
        let summary = SessionSummary(id: "one", date: "2026-01-01", status: "open", rev: 7,
                                     total: 1, keep: 1, reject: 0, undecided: 0)
        var data = Data()
        var status = 200
        do {
            switch (request.httpMethod, url.path) {
            case ("GET", "/api/health"):
                data = try JSONEncoder().encode(HealthResponse(name: "Host", mode: "fixture", upload: true, finalize: true))
            case ("GET", "/api/sessions"):
                data = try JSONEncoder().encode(SessionsResponse(sessions: [summary]))
            case ("GET", "/api/sessions/one"): data = Self.detail
            case ("GET", "/api/sessions/locked"): status = 409
            case ("POST", "/api/sessions/one/changes"):
                let body = try requestBody()
                let changes = try XCTUnwrap(body["changes"] as? [[String: Any]])
                XCTAssertEqual(changes.first?["value"] as? String, "keep")
                XCTAssertEqual(changes.first?["stem"] as? String, "A")
                data = Self.detail
            case ("POST", "/api/sessions/one/finalize"):
                let body = try requestBody()
                XCTAssertEqual(body["rev"] as? Int, 7)
                XCTAssertEqual(body["confirm"] as? Bool, true)
                var result = summary
                result.status = "finalized"
                data = try JSONEncoder().encode(result)
            default: XCTFail("Unexpected request"); status = 404
            }
        } catch { XCTFail(error.localizedDescription); status = 400 }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestBody() throws -> [String: Any] {
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: stream) as? [String: Any])
    }
}
