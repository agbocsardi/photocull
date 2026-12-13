import Foundation
import Photos
import Observation

enum Screen { case welcome, library, sessions, shoot }
enum Panel: String, Identifiable {
    case filters, pairing, libraryAccess, review, keepers, serverSettings
    var id: String { rawValue }
}

struct Notebook: Codable {
    var marks: [String: Mark] = [:]
    var outbox = Outbox()
    var destination: URL?
    // Optional so notebooks written before local editing still decode.
    var adjustments: [String: PhotoEdits]?

    mutating func save(_ edits: PhotoEdits, for id: String) {
        if adjustments == nil { adjustments = [:] }
        adjustments?[id] = edits.isEmpty ? nil : edits
    }

    static var file: URL { URL.applicationSupportDirectory.appending(path: "Rounds.json") }

    static func read() throws -> Notebook {
        guard FileManager.default.fileExists(atPath: file.path) else { return Notebook() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }

    func write() throws {
        try FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.file, options: [.atomic, .completeFileProtection])
    }
}

private actor NotebookWriter {
    private var latest: Notebook?
    private var writing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func enqueue(_ snapshot: Notebook, onError: @escaping @Sendable (Error) -> Void) {
        latest = snapshot
        guard !writing else { return }
        writing = true
        Task.detached(priority: .utility) { [weak self] in
            await self?.drain(onError: onError)
        }
    }

    func flush() async {
        guard writing || latest != nil else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func drain(onError: @escaping @Sendable (Error) -> Void) {
        while let next = latest {
            latest = nil
            do { try next.write() }
            catch { onError(error) }
        }
        writing = false
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

@Observable @MainActor
final class Studio {
    var screen: Screen = .welcome
    var panel: Panel?
    var round: Round?
    var notice: String?
    var busy = false
    var frames: [Frame] = []
    var albums: [Album] = []
    var limited = false
    var recipe = Recipe()
    var sessions: [SessionSummary] = []
    var detail: SessionDetail? {
        didSet { rebuildDetailIndex() }
    }
    var server: Server?
    var serverName = ""
    var supportsFinalize = false
    var finalizing = false
    private var recent: Set<String> = []
    var syncMessage: String?
    private(set) var listFailed = false
    private(set) var notes = Notebook()
    private var storageReady = false
    private var flushing = false
    private var observer: LibraryChanges?
    private var inventoryID = UUID()
    private var remoteID = UUID()
    private var flushTask: Task<Void, Never>?
    private let writer = NotebookWriter()
    @ObservationIgnored private var detailIndexByStem: [String: Int] = [:]

    var pending: Int { notes.outbox.changes.count }
    var isRemote: Bool { screen == .shoot }
    var canEdit: Bool { !isRemote || (detail?.status == "open" && !finalizing) }
    var canFinalize: Bool {
        supportsFinalize && canEdit && detail?.readyToFinalize == true && pending == 0 && syncMessage == nil
    }
    var hasKept: Bool { frames.contains { notes.marks[$0.id] == .keep } }
    var hasSetAside: Bool { frames.contains { notes.marks[$0.id] == .reject } }
    var hasLater: Bool { frames.contains { notes.marks[$0.id] == .later } }
    var kept: [Frame] { frames.filter { notes.marks[$0.id] == .keep } }
    var setAside: [Frame] { frames.filter { notes.marks[$0.id] == .reject } }
    var later: [Frame] { frames.filter { notes.marks[$0.id] == .later } }

    private func rebuildDetailIndex() {
        guard let photos = detail?.photos else {
            detailIndexByStem.removeAll(keepingCapacity: true)
            return
        }
        var map: [String: Int] = [:]
        map.reserveCapacity(photos.count)
        for (i, photo) in photos.enumerated() {
            map[photo.stem] = i
        }
        detailIndexByStem = map
    }

    init() {
        do {
            notes = try Notebook.read()
            storageReady = true
            if let pairing = try Keychain.read() {
                server = Server(pairing: pairing)
                serverName = pairing.origin.host ?? "Picnick"
            }
        } catch { notice = error.localizedDescription }
    }

    @discardableResult
    private func persist(_ update: (inout Notebook) -> Void) -> Bool {
        guard storageReady else { notice = "Couldn’t open saved decisions. Please reopen the app."; return false }
        var next = notes
        update(&next)
        notes = next
        let writer = self.writer
        Task {
            await writer.enqueue(next) { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.notice = error.localizedDescription
                }
            }
        }
        return true
    }

    func flushPersistence() async {
        await writer.flush()
    }

    func goHome() {
        remoteID = UUID()
        inventoryID = UUID()
        busy = false
        panel = nil
        round = nil
        detail = nil
        screen = .welcome
        recent.removeAll()
        frames = []
        albums = []
        PreviewCache.shared.clear()
        if let observer { PHPhotoLibrary.shared().unregisterChangeObserver(observer) }
        observer = nil
    }

    func openLibrary() async {
        if Photos.access == .notDetermined { _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        guard Photos.readable else { panel = .libraryAccess; return }
        screen = .library
        if observer == nil {
            let watcher = LibraryChanges()
            watcher.refresh = { [weak self] in Task { await self?.reloadLibrary() } }
            observer = watcher
            PHPhotoLibrary.shared().register(watcher)
        }
        await reloadLibrary()
    }

    func reloadLibrary() async {
        guard screen == .library else { return }
        guard Photos.readable else { goHome(); panel = .libraryAccess; return }
        limited = Photos.access == .limited
        let request = UUID()
        inventoryID = request
        busy = frames.isEmpty
        let result = await Photos.inventory()
        guard request == inventoryID else { return }
        var inventory = result.0
        if let adjustments = notes.adjustments, !adjustments.isEmpty {
            for i in inventory.indices {
                if let edits = adjustments[inventory[i].id] { inventory[i].setEdits(edits) }
            }
        }
        (frames, albums) = (inventory, result.1)
        // Discard cached previews if Photos access to any current frame was revoked.
        if let round, !round.isSample, !round.isRemote {
            let allowed = Set(frames.map(\.id))
            if !round.frames.allSatisfy({ allowed.contains($0.id) }) {
                PreviewCache.shared.clear()
                self.round = nil
                notice = "Some photos are no longer available. Your decisions have been saved."
            }
        }
        busy = false
    }

    func sample() {
        round = Round(title: "Practice round", frames: Frame.samples.indices.map { index in Frame(id: "sample-\(index)", sample: index) })
    }

    func filters() {
        recipe = Recipe()
        panel = .filters
    }

    func start(_ selection: Recipe, title: String) async {
        let source = screen
        let request = remoteID
        var members: Set<String>?
        if let album = selection.album { members = await Photos.members(of: album) }
        guard screen == source, request == remoteID, round == nil, !Task.isCancelled else { return }
        let pool = isRemote ? detail?.photos.map(\.frame) ?? [] : frames
        let chosen = selection.select(pool, marks: notes.marks, members: members, recent: recent)
        if let first = chosen.first, recent.contains(first.id) {
            recent.removeAll()
        }
        guard !chosen.isEmpty else {
            notice = "No matches this time. Try a different filter or include photos you’ve already reviewed."
            return
        }
        panel = nil
        round = Round(title: title, frames: chosen)
    }

    func quick(_ title: String, count: Int, kind: Kind? = nil, mark: Mark = .fresh,
               order: Order = .newest, period: Period = .all) {
        let selection = Recipe(count: count, mark: mark, kind: kind, favorites: mark == .fresh ? .protect : .any,
                               order: order, period: period)
        Task { await start(selection, title: title) }
    }

    func live(_ frame: Frame) -> Frame {
        if frame.remote != nil, let index = detailIndexByStem[frame.id],
           let photo = detail?.photos[index], photo.stem == frame.id {
            return photo.frame
        }
        return frame
    }

    @discardableResult
    func adjust(_ edits: PhotoEdits, for frame: Frame) -> Bool {
        guard canEdit, round?.current?.id == frame.id else { return false }
        let changes = edits.changes(from: frame.edits)
        guard !changes.isEmpty else { return true }
        if frame.remote != nil { return edit(changes, stem: frame.id) }
        if frame.sample == nil {
            guard let index = frames.firstIndex(where: { $0.id == frame.id }),
                  persist({ $0.save(edits, for: frame.id) }) else { return false }
            frames[index].setEdits(edits)
        }
        if let index = round?.cursor { round?.frames[index].setEdits(edits) }
        return true
    }

    func mark(of frame: Frame) -> Mark {
        if let photo = frame.remote { return Mark(photo.decision) }
        return notes.marks[frame.id] ?? .fresh
    }

    func choose(_ choice: Mark) {
        guard let frame = round?.current else { return }
        let photo = live(frame)
        let before = mark(of: photo)
        // Passing a remote photo never changes a decision another device made.
        if choice != .later || photo.remote == nil {
            guard apply(choice, to: photo) else { return }
        }
        if photo.sample == nil { recent.insert(photo.id) }
        round?.record(choice, before: before)
    }

    func undo() {
        guard var previous = round, let step = previous.undo(), let frame = previous.current else { return }
        if !(previous.isRemote && step.choice == .later), !apply(step.before, to: frame) { return }
        recent.remove(frame.id)
        round = previous
    }

    private func apply(_ mark: Mark, to frame: Frame) -> Bool {
        if frame.sample != nil { return true }
        if frame.remote != nil { return edit([.decision(mark.decision)], stem: frame.id) }
        return persist { $0.marks[frame.id] = mark == .fresh ? nil : mark }
    }

    func restore(_ ids: Set<String>) {
        persist { book in for id in ids { book.marks[id] = nil } }
    }

    func delete(_ ids: Set<String>) async {
        guard screen == .library, ids.isSubset(of: Set(setAside.map(\.id))) else { return }
        do {
            try await Photos.delete(ids)
            persist { book in
                for id in ids {
                    book.marks[id] = nil
                    book.adjustments?[id] = nil
                }
            }
            frames.removeAll { ids.contains($0.id) }
        } catch { notice = error.localizedDescription }
    }

    func pair(_ link: String) async throws {
        let pairing = try Pairing(link: link)
        if pending > 0 && pairing.origin != notes.destination {
            throw CullError.message("Sync or discard pending changes before switching servers.")
        }
        let candidate = Server(pairing: pairing)
        async let healthTask = candidate.connect()
        async let listTask = candidate.sessions()
        let (health, list) = try await (healthTask, listTask)
        try Task.checkCancellation()
        guard panel == .pairing else { return }
        try Keychain.save(pairing)
        remoteID = UUID()
        busy = false
        server?.transport.invalidateAndCancel()
        server = candidate
        sessions = list
        listFailed = false
        supportsFinalize = health.finalize == true
        serverName = health.name
        syncMessage = nil
        panel = nil
        screen = .sessions
        await flush()
    }

    func unpair() {
        do {
            try Keychain.save(nil)
            guard persist({ $0.outbox = Outbox(); $0.destination = nil }) else { return }
            server?.transport.invalidateAndCancel()
            server = nil
            sessions = []
            syncMessage = nil
            PreviewCache.shared.clear()
            goHome()
        } catch { notice = error.localizedDescription }
    }

    func list() async {
        guard let server else { panel = .pairing; return }
        screen = .sessions
        recent.removeAll()
        detail = nil
        let request = UUID()
        remoteID = request
        busy = true
        defer { if request == remoteID { busy = false } }
        do {
            async let healthTask = server.connect()
            async let listTask = server.sessions()
            let (health, list) = try await (healthTask, listTask)
            guard request == remoteID else { return }
            supportsFinalize = health.finalize == true
            serverName = health.name
            sessions = list
            listFailed = false
            if pending == 0 { syncMessage = nil }
        } catch {
            if request == remoteID {
                listFailed = true
                syncMessage = error.localizedDescription
            }
        }
    }

    func open(_ item: SessionSummary) async {
        guard let server else { return }
        let request = UUID()
        remoteID = request
        busy = true
        defer { if request == remoteID { busy = false } }
        do {
            let fresh = try await server.session(item.id)
            guard request == remoteID else { return }
            detail = notes.outbox.overlay(fresh)
            screen = .shoot
            if pending == 0 { syncMessage = nil }
        } catch { if request == remoteID { notice = error.localizedDescription } }
    }

    @discardableResult
    func edit(_ changes: [SessionChange.Value], stem: String) -> Bool {
        guard var current = detail, let server, canEdit, let index = detailIndexByStem[stem],
              current.photos.indices.contains(index), current.photos[index].stem == stem,
              pending == 0 || notes.destination == server.pairing.origin else { return false }
        guard persist({ book in
            book.destination = server.pairing.origin
            for change in changes { book.outbox.enqueue(change, session: current.id, stem: stem) }
        }) else { return false }
        for change in changes {
            switch change {
            case .decision(let mark): current.photos[index].decision = mark
            case .rotation(let turns): current.photos[index].rotation = turns
            case .crop(let crop): current.photos[index].crop = crop
            case .tilt(let degrees): current.photos[index].tilt = degrees
            }
        }
        self.detail = current
        flushTask?.cancel()
        flushTask = Task {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            flushTask = nil
            await flush()
        }
        return true
    }

    private func adopt(_ fresh: SessionDetail) {
        guard let current = detail, fresh.id == current.id, fresh.rev >= current.rev else { return }
        let updated = notes.outbox.overlay(fresh)
        if updated != current { detail = updated }
    }

    func finalize(_ reviewed: SessionDetail) async {
        guard let server, canFinalize, reviewed == detail else {
            notice = "The session changed. Check your connection and review the latest decisions."
            return
        }
        finalizing = true
        defer { finalizing = false }
        do {
            let result = try await server.finalize(reviewed: reviewed)
            await list()
            notice = "Finalized on the server. \(result.keep) kept and \(result.reject) sent to server trash."
        } catch {
            await list()
            switch error {
            case CullError.server(409): notice = "The server refused to finalize. Check for changes or unfinished uploads."
            case let refusal as CullError: notice = refusal.localizedDescription
            default: notice = "Couldn’t confirm the outcome. Check the server before trying again."
            }
        }
    }

    func tick() async {
        await flush()
        guard let server, let id = detail?.id, screen == .shoot, !flushing, !finalizing else { return }
        let request = remoteID
        do {
            let fresh = try await server.session(id)
            guard request == remoteID else { return }
            guard !finalizing else { return }
            adopt(fresh)
            if pending == 0 { syncMessage = nil }
        } catch {
            guard request == remoteID, !Task.isCancelled else { return }
            if case CullError.server(let code) = error, [404, 410].contains(code) {
                round = nil
                panel = nil
                await list()
                notice = "This session is no longer available."
            } else { syncMessage = error.localizedDescription }
        }
    }

    func flush() async {
        guard !flushing, let server, server.pairing.origin == notes.destination, pending > 0 else { return }
        flushing = true
        defer { flushing = false }
        var failed: Set<String> = []
        while let first = notes.outbox.changes.first(where: { !failed.contains($0.session) }) {
            let sent = Array(notes.outbox.changes.lazy.filter { $0.session == first.session }.prefix(100))
            do {
                let fresh = try await server.session(first.session, changes: sent)
                guard self.server?.pairing == server.pairing,
                      persist({ $0.outbox.acknowledge(sent) }) else { return }
                adopt(fresh)
                if pending == 0 { syncMessage = nil }
            } catch {
                guard self.server?.pairing == server.pairing, !Task.isCancelled else { return }
                if case CullError.server(410) = error {
                    let closed = notes.outbox.changes.filter { $0.session == first.session }
                    guard persist({ $0.outbox.acknowledge(closed) }) else { return }
                    notice = "A session was already finalized. The server couldn’t accept \(closed.count) pending changes."
                    if pending == 0 { syncMessage = nil }
                } else {
                    syncMessage = error.localizedDescription
                }
                failed.insert(first.session)
            }
        }
    }
}
