import Foundation

enum Mark: String, Codable, CaseIterable {
    case fresh = "Unseen", keep = "Kept", reject = "Set aside", later = "Later"

    init(_ decision: DecisionValue) {
        switch decision {
        case .keep: self = .keep
        case .reject: self = .reject
        case .undecided: self = .fresh
        }
    }

    var serverName: String {
        switch self {
        case .reject: "Rejected"
        case .fresh: "Undecided"
        case .keep: "Kept"
        case .later: "Skipped"
        }
    }

    var decision: DecisionValue {
        switch self {
        case .keep: .keep
        case .reject: .reject
        default: .undecided
        }
    }
}

struct Frame: Identifiable, Equatable, Sendable {
    let id: String
    var date: Date?
    var width = 0
    var height = 0
    var favorite = false
    var located = false
    var kinds: Set<Kind> = []
    var remote: SessionPhoto?
    var sample: Int?
    var edits = PhotoEdits()

    var displayRatio: CGFloat? {
        guard width > 0, height > 0 else { return nil }
        let size = edits.turnedSize(CGSize(width: width, height: height))
        return (size.width * (edits.crop?.w ?? 1)) / (size.height * (edits.crop?.h ?? 1))
    }

    mutating func setEdits(_ value: PhotoEdits) {
        edits = value
        if value.isEmpty { kinds.remove(.edited) } else { kinds.insert(.edited) }
    }

    static let samples = [
        ("Tabby", "An afternoon in the sun"), ("Breakers", "Sea spray"), ("Village", "The hillside"),
        ("Lemons", "Lemon season"), ("Parasol", "A spot in the shade"), ("Afterglow", "Last light")
    ]

    var caption: String {
        if let remote {
            let exif = remote.exif
            return [remote.stem, exif?.model, exif?.fNumber.map { "ƒ\($0.formatted())" },
                    exif?.exposureTime.map { "\($0)s" }, exif?.iso.map { "ISO \($0)" }]
                .compactMap { $0 }.joined(separator: " · ")
        }
        if let sample { return Self.samples[sample].1 }
        return date?.formatted(date: .abbreviated, time: .shortened) ?? "Apple Photos"
    }
}

enum Kind: String, CaseIterable, Codable {
    case screenshot = "Screenshots", live = "Live Photos", panorama = "Panoramas"
    case depth = "Portrait mode", hdr = "HDR", fast = "Taken seconds apart"
    case raw = "RAW", edited = "Edited"
    static let local: [Kind] = [.screenshot, .live, .depth, .panorama, .hdr, .fast, .edited]
    static let server: [Kind] = [.raw, .edited]
}

enum ShapeFilter: String, CaseIterable { case any = "Any shape", tall = "Vertical", wide = "Horizontal", square = "Square" }
enum FavoriteFilter: String, CaseIterable { case protect = "Skip favorites", any = "Include favorites", only = "Only favorites" }
enum Place: String, CaseIterable { case any = "Any", tagged = "With location", none = "No location" }
enum Period: String, CaseIterable { case all = "Any time", oneDay = "One random day", month = "This month", memories = "This month in past years", custom = "Date range" }
enum Order: String, CaseIterable { case newest = "Newest first", oldest = "Oldest first", mix = "Shuffle" }

struct Recipe {
    var count = 10
    var mark: Mark? = .fresh
    var kind: Kind?
    var shape = ShapeFilter.any
    var favorites = FavoriteFilter.protect
    var place = Place.any
    var order = Order.newest
    var period = Period.all
    var start = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    var end = Date()
    var album: String?
    var camera: String?
    var search = ""

    func select(_ frames: [Frame], marks: [String: Mark], members: Set<String>? = nil,
                recent: Set<String> = [], now: Date = Date(), calendar: Calendar = .current) -> [Frame] {
        let lower = calendar.startOfDay(for: start)
        let upper = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: end)) ?? end
        let thisMonth = calendar.component(.month, from: now)
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var matches = frames.filter { photo in
            let current = photo.remote.map { Mark($0.decision) } ?? marks[photo.id] ?? .fresh
            if let mark, mark != current { return false }
            if let kind, !photo.kinds.contains(kind) { return false }
            if let members, !members.contains(photo.id) { return false }
            if let camera, photo.remote?.exif?.model != camera { return false }
            if !needle.isEmpty && !photo.id.localizedCaseInsensitiveContains(needle) { return false }
            if favorites == .protect && photo.favorite || favorites == .only && !photo.favorite { return false }
            if place == .tagged && !photo.located || place == .none && photo.located { return false }
            if shape != .any {
                guard let ratio = photo.displayRatio else { return false }
                let square = abs(ratio - 1) < 0.001
                if shape == .square && !square || shape == .wide && (square || ratio < 1) ||
                    shape == .tall && (square || ratio > 1) { return false }
            }
            if period != .all {
                guard let date = photo.date else { return false }
                switch period {
                case .custom: return date >= lower && date < upper
                case .month: return calendar.isDate(now, equalTo: date, toGranularity: .month)
                case .memories: return calendar.component(.month, from: date) == thisMonth &&
                    calendar.component(.year, from: date) < calendar.component(.year, from: now)
                case .all, .oneDay: break
                }
            }
            return true
        }
        if period == .oneDay {
            let days = Set(matches.compactMap { $0.date.map { calendar.startOfDay(for: $0) } })
            if let day = days.randomElement() {
                matches = matches.filter { photo in
                    photo.date.map { calendar.isDate($0, inSameDayAs: day) } ?? false
                }
            }
        }
        // Local inventory is newest first. Server order is the host's stem order.
        switch order {
        case .oldest: matches.reverse()
        case .mix: matches.shuffle()
        case .newest: break
        }
        // Don't strand the user on the same first page when revisiting keeps
        // or skipping a server preview. Only wrap once the rest have been seen.
        if !recent.isEmpty {
            let unseen = matches.filter { !recent.contains($0.id) }
            if !unseen.isEmpty { matches = unseen }
        }
        return Array(matches.prefix(count))
    }
}

struct Round: Identifiable {
    let id = UUID()
    let title: String
    var frames: [Frame]
    var cursor = 0
    struct Step {
        let before: Mark
        let choice: Mark
    }
    var history: [Step] = []
    var current: Frame? { frames.indices.contains(cursor) ? frames[cursor] : nil }
    var isSample: Bool { frames.first?.sample != nil }
    var isRemote: Bool { frames.first?.remote != nil }

    mutating func record(_ choice: Mark, before: Mark) {
        guard current != nil else { return }
        history.append(Step(before: before, choice: choice))
        cursor += 1
    }

    mutating func undo() -> Step? {
        guard let last = history.popLast() else { return nil }
        cursor -= 1
        return last
    }
}

extension SessionPhoto {
    var frame: Frame {
        var kinds: Set<Kind> = []
        if hasRaw || rawName != nil { kinds.insert(.raw) }
        var result = Frame(id: stem, width: Int(exif?.pixelWidth ?? 0), height: Int(exif?.pixelHeight ?? 0),
                           kinds: kinds, remote: self)
        result.setEdits(PhotoEdits(rotation: rotation, tilt: tilt, crop: crop))
        return result
    }
}
