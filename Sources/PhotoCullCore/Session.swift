import Foundation

// Session.swift — read/write `.photocull.json` sidecar.
// JSON round-trips with the Go implementation:
//   {"version":1,"decisions":{"DSCF1234":"keep"},"last_index":12}
// `crops` is an additive key the Go app ignores.

public enum Decision: String, Codable, Sendable, CaseIterable {
    case keep, reject, undecided
}

/// Normalized crop rectangle, origin top-left, in the frame the photo is shown
/// in after EXIF orientation, quarter turns and tilt (the export applies it
/// last). Values are 0...1 fractions of that frame's width/height.
public struct CropRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double
    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x; self.y = y; self.w = w; self.h = h
    }

    /// Full-frame crop (0, 0, 1, 1).
    public static let full = CropRect(x: 0, y: 0, w: 1, h: 1)

    /// True when this rect covers the whole frame (within 0.5% tolerance).
    public var isFullFrame: Bool {
        let tol = 0.005
        return abs(x) <= tol && abs(y) <= tol && abs(w - 1) <= tol && abs(h - 1) <= tol
    }

    /// Clamp into 0...1 and enforce a minimum size on each axis, keeping the
    /// rect inside the frame.
    public func clamped(minSize: Double) -> CropRect {
        var w = min(max(self.w, minSize), 1)
        var h = min(max(self.h, minSize), 1)
        var x = min(max(self.x, 0), 1 - w)
        var y = min(max(self.y, 0), 1 - h)
        x = max(x, 0); y = max(y, 0)
        if w.isNaN { w = minSize }; if h.isNaN { h = minSize }
        return CropRect(x: x, y: y, w: w, h: h)
    }

    /// Aspect ratio w/h in oriented space.
    public var aspect: Double { h == 0 ? 0 : w / h }
}

/// A per-stem field that carries its own sync stamp.
public enum SessionField: String, Sendable, CaseIterable {
    case decision, crop, tilt, rotation
}

/// One change from another writer (the HTTP layer maps its JSON into this).
public struct SessionChange: Sendable, Equatable {
    public enum Value: Sendable, Equatable {
        case decision(Decision)
        case crop(CropRect?)
        case tilt(Double)
        case rotation(Int)
    }
    /// UPPERCASED stem.
    public var stem: String
    public var field: SessionField
    public var value: Value
    /// Unix milliseconds of the change; the merge rule compares this against
    /// the stored stamp.
    public var at: Int64

    public init(stem: String, field: SessionField, value: Value, at: Int64) {
        self.stem = stem; self.field = field; self.value = value; self.at = at
    }
}

/// A host's stamp for a field this Mac pushed (docs/REMOTE-CULL.md §7).
/// `change` carries the value and the stamp the host reports it stored;
/// `pushedAt` is the stamp the push itself carried. A sidecar adopts the host's
/// stamp only while that field still holds `change`'s value at `pushedAt`, so a
/// local edit made in between is never regressed.
public struct SessionStampAlignment: Sendable, Equatable {
    public var change: SessionChange
    public var pushedAt: Int64

    public init(change: SessionChange, pushedAt: Int64) {
        self.change = change
        self.pushedAt = pushedAt
    }
}

public enum FolderStatus: String, Sendable {
    case empty
    case unstarted
    case inProgress = "in progress"
    case complete
}

public final class Session {
    public static let fileName = ".photocull.json"

    public var version: Int
    /// Keys are UPPERCASED stems.
    public var decisions: [String: Decision]
    public var lastIndex: Int
    /// Keys are UPPERCASED stems. Empty when nothing is cropped.
    public var crops: [String: CropRect]
    /// Fine straightening angle per stem, in degrees. Positive tilts the photo
    /// clockwise on screen. Empty when nothing is tilted.
    public var tilts: [String: Double]
    /// Quarter turns per stem (1 = 90° clockwise on screen). Empty when none.
    public var rotations: [String: Int]
    /// Per-(stem, field) Unix-ms stamps of the last change. Keys are
    /// UPPERCASED stems; a missing stamp reads as 0. Written as the additive
    /// `stamps` key, and only when non-empty.
    public private(set) var stamps: [String: [SessionField: Int64]]

    public init(version: Int, decisions: [String: Decision], lastIndex: Int, crops: [String: CropRect],
                tilts: [String: Double] = [:], rotations: [String: Int] = [:],
                stamps: [String: [SessionField: Int64]] = [:]) {
        self.version = version; self.decisions = decisions
        self.lastIndex = lastIndex; self.crops = crops
        self.tilts = tilts; self.rotations = rotations
        var normalized: [String: [SessionField: Int64]] = [:]
        for (stem, fields) in stamps {
            let kept = fields.filter { $0.value > 0 }
            guard !kept.isEmpty else { continue }
            normalized[stem.uppercased(), default: [:]].merge(kept) { current, _ in current }
        }
        self.stamps = normalized
    }

    /// Fresh empty session (version 1, no decisions, lastIndex 0).
    public static func fresh() -> Session {
        Session(version: 1, decisions: [:], lastIndex: 0, crops: [:])
    }

    /// Load from `folder/.photocull.json`; returns a fresh session when absent.
    /// A corrupt file also yields a fresh session; only I/O errors throw.
    public static func load(folder: URL, strict: Bool = false) throws -> Session {
        try loadWithBytes(folder: folder, strict: strict).session
    }

    /// Load from `folder/.photocull.json`, returning both the decoded session
    /// and the exact bytes that were decoded (or nil when the sidecar is absent).
    /// When `strict` is true, opens the sidecar through a pinned no-follow
    /// directory FD and reads that complete inode to EOF, tolerating a
    /// concurrent atomic save replacing the directory entry.
    public static func loadWithBytes(folder: URL, strict: Bool = false) throws -> (session: Session, bytes: Data?) {
        if strict {
            let dir = try FinalizeDirectory(folder)
            let fd = openat(dir.fd, Session.fileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            if fd < 0 {
                if errno == ENOENT { return (Session.fresh(), nil) }
                throw finalizePOSIX("open sidecar")
            }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
                throw SidecarError.invalid("sidecar is not a regular non-symlink file")
            }
            var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw finalizePOSIX("read sidecar")
                }
                if count == 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            return (try decode(data: data, strict: true), data)
        }
        let url = folder.appendingPathComponent(Session.fileName)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            // Missing file → fresh (Go: os.IsNotExist → newSession()).
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError {
                return (Session.fresh(), nil)
            }
            if ns.domain == NSPOSIXErrorDomain && ns.code == ENOENT {
                return (Session.fresh(), nil)
            }
            throw error
        }

        return (try decode(data: data, strict: false), data)
    }

    /// Destructive callers decode the exact bytes captured from their pinned input.
    package static func decode(data: Data, strict: Bool) throws -> Session {
        guard !data.isEmpty else {
            if strict { throw SidecarError.invalid("empty sidecar") }
            return Session.fresh()
        }

        struct RawShape: Decodable {
            var version: Int?
            var decisions: [String: Decision]?
            var last_index: Int?
            var crops: [String: CropRect]?
            var tilts: [String: Double]?
            var rotations: [String: Int]?
            var stamps: [String: [String: Int64]]?
        }
        guard let raw = try? JSONDecoder().decode(RawShape.self, from: data) else {
            if strict { throw SidecarError.invalid("malformed sidecar") }
            return Session.fresh() // corrupt JSON must not crash
        }
        if strict, raw.version != 1 {
            throw SidecarError.invalid("unsupported sidecar version \(raw.version.map(String.init) ?? "missing")")
        }
        if strict {
            for keys in [Array((raw.decisions ?? [:]).keys), Array((raw.crops ?? [:]).keys),
                         Array((raw.tilts ?? [:]).keys), Array((raw.rotations ?? [:]).keys),
                         Array((raw.stamps ?? [:]).keys)] {
                guard Set(keys.map { $0.uppercased() }).count == keys.count else {
                    throw SidecarError.invalid("ambiguous case-folded stem keys")
                }
            }
        }
        var decisions: [String: Decision] = [:]
        for (k, v) in raw.decisions ?? [:] { decisions[k.uppercased()] = v }
        var crops: [String: CropRect] = [:]
        for (k, v) in raw.crops ?? [:] { crops[k.uppercased()] = v }
        var tilts: [String: Double] = [:]
        for (k, v) in raw.tilts ?? [:] where v.isFinite {
            let clamped = min(max(v, -45), 45)
            if abs(clamped) >= 0.05 { tilts[k.uppercased()] = clamped }
        }
        var rotations: [String: Int] = [:]
        for (k, v) in raw.rotations ?? [:] { rotations[k.uppercased()] = v }
        var stamps: [String: [SessionField: Int64]] = [:]
        for (stem, fields) in raw.stamps ?? [:] {
            var parsed: [SessionField: Int64] = [:]
            // Unknown field names are additive keys from a later writer; ignore them.
            for (name, at) in fields { if let field = SessionField(rawValue: name) { parsed[field] = at } }
            stamps[stem.uppercased(), default: [:]].merge(parsed) { current, _ in current }
        }
        return Session(version: raw.version ?? 0,
                       decisions: decisions,
                       lastIndex: raw.last_index ?? 0,
                       crops: crops,
                       tilts: tilts,
                       rotations: rotations,
                       stamps: stamps)
    }

    /// Serializes this session to UTF-8 JSON bytes with sorted keys and
    /// 2-space indent, byte-compatible with Go's `json.MarshalIndent`.
    public func encodedData() -> Data {
        var parts: [String] = []
        parts.append("  \"version\": \(version)")
        parts.append("  \"decisions\": \(Self.decisionsJSON(decisions))")
        parts.append("  \"last_index\": \(lastIndex)")
        if !crops.isEmpty { parts.append("  \"crops\": \(Self.cropsJSON(crops))") }
        if !tilts.isEmpty { parts.append("  \"tilts\": \(Self.tiltsJSON(tilts))") }
        if !rotations.isEmpty { parts.append("  \"rotations\": \(Self.rotationsJSON(rotations))") }
        if !stamps.isEmpty { parts.append("  \"stamps\": \(Self.stampsJSON(stamps))") }
        let out = "{\n" + parts.joined(separator: ",\n") + "\n}"
        return Data(out.utf8)
    }

    /// Write to `folder/.photocull.json` with sorted keys and 2-space indent,
    /// byte-compatible with Go's `json.MarshalIndent`. `crops`, `tilts`,
    /// `rotations` and `stamps` are additive keys the Go app ignores; each is
    /// included only when non-empty.
    public func save(folder: URL) throws {
        let url = folder.appendingPathComponent(Session.fileName)
        try encodedData().write(to: url, options: .atomic)
    }

    public enum SidecarError: Error, LocalizedError {
        case invalid(String)
        public var errorDescription: String? {
            if case .invalid(let reason) = self { return "Unsafe Finalize sidecar: \(reason)" }
            return nil
        }
    }

    public func get(_ stem: String) -> Decision {
        decisions[stem.uppercased()] ?? .undecided
    }

    // ── Sync stamps ────────────────────────────────────────────────────────

    /// Unix milliseconds "now" — the stamp a local change carries.
    public static func nowStamp() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }

    /// Stamp of the last change to a field; 0 when the field was never stamped.
    public func stamp(_ stem: String, _ field: SessionField) -> Int64 {
        stamps[stem.uppercased()]?[field] ?? 0
    }

    /// Record `at` as the field's stamp. Clearing a value keeps its stamp, so
    /// a clear can win over an older set.
    private func recordStamp(_ stem: String, _ field: SessionField, _ at: Int64) {
        guard at > 0 else { return }
        stamps[stem, default: [:]][field] = at
    }

    /// Next monotonic local stamp for `(stem, field)`: strictly greater than any
    /// previously stored stamp (even if a peer's clock was slightly ahead).
    public func nextStamp(for stem: String, _ field: SessionField) -> Int64 {
        let stored = stamp(stem, field)
        // A corrupt or hostile Int64.max stamp must not trap on overflow.
        return max(Self.nowStamp(), stored == .max ? .max : stored + 1)
    }

    /// Set a decision. `at` defaults to a monotonic local stamp; pass an
    /// explicit stamp when replaying someone else's change.
    public func set(_ stem: String, _ decision: Decision, at stamp: Int64? = nil) {
        let key = stem.uppercased()
        let effective = stamp ?? nextStamp(for: key, .decision)
        decisions[key] = decision
        recordStamp(key, .decision, effective)
    }

    public func crop(for stem: String) -> CropRect? {
        crops[stem.uppercased()]
    }

    public func setCrop(_ stem: String, _ rect: CropRect?, at stamp: Int64? = nil) {
        let key = stem.uppercased()
        let effective = stamp ?? nextStamp(for: key, .crop)
        if let rect { crops[key] = rect } else { crops.removeValue(forKey: key) }
        recordStamp(key, .crop, effective)
    }

    public func tilt(for stem: String) -> Double {
        tilts[stem.uppercased()] ?? 0
    }

    /// `nil` (or a near-zero angle) removes the entry. Clamped to [-45, 45].
    public func setTilt(_ stem: String, _ degrees: Double?, at stamp: Int64? = nil) {
        let key = stem.uppercased()
        let effective = stamp ?? nextStamp(for: key, .tilt)
        if let degrees, degrees.isFinite {
            let clamped = min(max(degrees, -45), 45)
            if abs(clamped) >= 0.05 { tilts[key] = clamped } else { tilts.removeValue(forKey: key) }
        } else {
            tilts.removeValue(forKey: key)
        }
        recordStamp(key, .tilt, effective)
    }

    public func quarterTurns(for stem: String) -> Int {
        rotations[stem.uppercased()] ?? 0
    }

    /// `nil` (or a multiple of 4) removes the entry.
    public func setQuarter(_ stem: String, _ turns: Int?, at stamp: Int64? = nil) {
        let key = stem.uppercased()
        let effective = stamp ?? nextStamp(for: key, .rotation)
        let normalized = ((turns ?? 0) % 4 + 4) % 4
        if normalized != 0 { rotations[key] = normalized } else { rotations.removeValue(forKey: key) }
        recordStamp(key, .rotation, effective)
    }

    // ── Merge ─────────────────────────────────────────────────────────────

    /// Deterministic tie-break string for equal-stamp conflict convergence.
    private func canonicalValue(for stem: String, field: SessionField) -> String {
        switch field {
        case .decision: return get(stem).rawValue
        case .rotation: return String(quarterTurns(for: stem))
        case .tilt: return Self.exact(Session.normalizedTilt(tilt(for: stem)))
        case .crop: return Self.exact(Session.normalizedCrop(crop(for: stem)))
        }
    }

    private static func canonicalValue(of change: SessionChange) -> String {
        switch (change.field, change.value) {
        case (.decision, .decision(let d)): return d.rawValue
        case (.rotation, .rotation(let t)): return String(((t % 4) + 4) % 4)
        case (.tilt, .tilt(let d)): return exact(Session.normalizedTilt(d))
        case (.crop, .crop(let r)): return exact(Session.normalizedCrop(r))
        default: return ""
        }
    }

    /// Round-trip-exact spellings: values that differ in any bit never tie,
    /// so equal-stamp conflicts always pick one winner on both peers.
    private static func exact(_ value: Double) -> String { "\(value)" }
    private static func exact(_ crop: CropRect?) -> String {
        guard let c = crop else { return "" }
        return [c.x, c.y, c.w, c.h].map(exact).joined(separator: ",")
    }

    /// Merge `incoming` into the receiver. Per (stem, field) the larger stamp
    /// wins; on equal non-zero stamps with differing values, the lexicographically
    /// greater canonical value wins deterministically so both peers converge.
    public func merged(with incoming: Session) -> Session {
        let out = Session(version: version, decisions: decisions, lastIndex: incoming.lastIndex,
                          crops: crops, tilts: tilts, rotations: rotations, stamps: stamps)
        for field in SessionField.allCases {
            for stem in fieldStems(field).union(incoming.fieldStems(field)) {
                let theirs = incoming.stamp(stem, field)
                let mine = stamp(stem, field)
                if theirs > mine {
                    out.assign(field, from: incoming, stem: stem)
                    out.recordStamp(stem, field, theirs)
                } else if theirs == mine, theirs > 0,
                          incoming.canonicalValue(for: stem, field: field) > canonicalValue(for: stem, field: field) {
                    out.assign(field, from: incoming, stem: stem)
                    out.recordStamp(stem, field, theirs)
                }
            }
        }
        return out
    }

    /// Apply one incoming change with the merge rule: a larger stamp wins; an
    /// equal non-zero stamp breaks ties deterministically by canonical value.
    @discardableResult
    public func apply(_ change: SessionChange) -> Bool {
        let mine = stamp(change.stem, change.field)
        let wins = change.at > mine
            || (change.at == mine && change.at > 0
                && Self.canonicalValue(of: change) > canonicalValue(for: change.stem, field: change.field))
        guard wins else { return false }
        switch (change.field, change.value) {
        case (.decision, .decision(let decision)): set(change.stem, decision, at: change.at)
        case (.crop, .crop(let rect)): setCrop(change.stem, rect, at: change.at)
        case (.tilt, .tilt(let degrees)): setTilt(change.stem, degrees, at: change.at)
        case (.rotation, .rotation(let turns)): setQuarter(change.stem, turns, at: change.at)
        default: return false
        }
        return true
    }

    /// Record a host's stamp for a field this sidecar last changed at
    /// `alignment.pushedAt` — and only then. Used after a push: the host clamps
    /// `at` to its own now + 60 s (§3, §7), so a client whose clock runs ahead
    /// would otherwise keep a higher stamp than the host and send the same
    /// field on every pass. A local edit that landed between the push and this
    /// call moved the stamp past `pushedAt` and is left alone, so adoption never
    /// regresses a newer local stamp; the next pass pushes that one instead.
    @discardableResult
    public func alignStamp(_ alignment: SessionStampAlignment) -> Bool {
        let change = alignment.change
        guard change.at > 0, alignment.pushedAt > 0, change.at != alignment.pushedAt,
              stamp(change.stem, change.field) == alignment.pushedAt,
              holdsValue(of: change) else { return false }
        recordStamp(change.stem.uppercased(), change.field, change.at)
        return true
    }

    /// True when this session already stores `change`'s normalized value.
    private func holdsValue(of change: SessionChange) -> Bool {
        switch (change.field, change.value) {
        case (.decision, .decision(let decision)): return get(change.stem) == decision
        case (.rotation, .rotation(let turns)):
            return quarterTurns(for: change.stem) == ((turns % 4) + 4) % 4
        case (.crop, .crop(let rect)):
            let mine = Session.normalizedCrop(crop(for: change.stem))
            let theirs = Session.normalizedCrop(rect)
            switch (mine, theirs) {
            case (nil, nil): return true
            case let (a?, b?):
                return abs(a.x - b.x) < 1e-9 && abs(a.y - b.y) < 1e-9
                    && abs(a.w - b.w) < 1e-9 && abs(a.h - b.h) < 1e-9
            default: return false
            }
        case (.tilt, .tilt(let degrees)):
            // The host puts a tilt on the Mac's 0.25° grid (§3), so compare the
            // stored value with the normalized one it would have stored.
            return abs(Session.normalizedTilt(tilt(for: change.stem)) - Session.normalizedTilt(degrees)) < 1e-9
        default: return false
        }
    }

    /// The crop a store keeps: clamped to the Mac's minimum size (0.02), with a
    /// full-frame rect (within 0.005) normalized to `nil` (cleared).
    public static func normalizedCrop(_ rect: CropRect?) -> CropRect? {
        guard let rect,
              rect.x.isFinite, rect.y.isFinite, rect.w.isFinite, rect.h.isFinite else { return nil }
        let clamped = rect.clamped(minSize: 0.02)
        return clamped.isFullFrame ? nil : clamped
    }

    /// The tilt a store keeps: on the Mac's 0.25° grid, and 0 below 0.05°.
    /// `setTilt` already drops a near-zero angle; the grid is what the Mac's
    /// slider and the API's `tilt` validation both use.
    public static func normalizedTilt(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0 }
        let clamped = min(max(degrees, -45), 45)
        let rounded = (clamped * 4).rounded() / 4
        return abs(rounded) < 0.05 ? 0 : rounded
    }

    /// Copy every field of `other` into this instance, keeping the object
    /// identity that undo edits and views capture.
    public func adopt(_ other: Session) {
        version = other.version
        decisions = other.decisions
        lastIndex = other.lastIndex
        crops = other.crops
        tilts = other.tilts
        rotations = other.rotations
        stamps = other.stamps
    }

    /// Content equality, ignoring object identity.
    public func hasSameContent(as other: Session) -> Bool {
        version == other.version && decisions == other.decisions && lastIndex == other.lastIndex
            && crops == other.crops && tilts == other.tilts && rotations == other.rotations
            && stamps == other.stamps
    }

    /// Stems that carry a value or a stamp for `field`, so a clear (no value,
    /// stamp kept) still takes part in the merge.
    private func fieldStems(_ field: SessionField) -> Set<String> {
        var stems = Set<String>()
        switch field {
        case .decision: stems.formUnion(decisions.keys)
        case .crop: stems.formUnion(crops.keys)
        case .tilt: stems.formUnion(tilts.keys)
        case .rotation: stems.formUnion(rotations.keys)
        }
        for (stem, fields) in stamps where fields[field] != nil { stems.insert(stem) }
        return stems
    }

    /// Copy one field's value (possibly a removal) from `other`.
    private func assign(_ field: SessionField, from other: Session, stem: String) {
        switch field {
        case .decision: decisions[stem] = other.decisions[stem]
        case .crop: crops[stem] = other.crops[stem]
        case .tilt: tilts[stem] = other.tilts[stem]
        case .rotation: rotations[stem] = other.rotations[stem]
        }
    }

    /// (keep, reject, undecided) counts over the given stems.
    public func statusCounts(stems: [String]) -> (keep: Int, reject: Int, undecided: Int) {
        var keep = 0, reject = 0, undecided = 0
        for stem in stems {
            switch get(stem) {
            case .keep: keep += 1
            case .reject: reject += 1
            case .undecided: undecided += 1
            }
        }
        return (keep, reject, undecided)
    }

    /// Folder-level rollup used by the sessions list. Only real decisions
    /// (keep/reject) count as decided — toggle-to-clear writes an `.undecided`
    /// value back into `decisions`, and a session where that happened must drop
    /// out of `complete`. (Deliberate divergence from Go, which counted mere
    /// presence as seen.)
    public func folderStatus(stems: [String]) -> FolderStatus {
        if stems.isEmpty { return .empty }
        let decided = stems.filter { get($0) != .undecided }.count
        if decided == 0 { return .unstarted }
        if decided == stems.count { return .complete }
        return .inProgress
    }

    // ── JSON serialization (hand-rolled for Go byte-compatibility) ──────────

    static func jsonEscape(_ s: String) -> String {
        var out = ""
        for ch in s.unicodeScalars {
            switch ch {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if ch.value < 0x20 {
                    out += String(format: "\\u%04x", ch.value)
                } else {
                    out.unicodeScalars.append(ch)
                }
            }
        }
        return out
    }

    /// Shortest numeric form, like Go's JSON encoder for float64.
    static func jsonNumber(_ v: Double) -> String {
        if v.isNaN || v.isInfinite { return "0" }
        if v == v.rounded() && abs(v) < 1e15 {
            return String(Int64(v))
        }
        return "\(v)"
    }

    static func decisionsJSON(_ decisions: [String: Decision]) -> String {
        if decisions.isEmpty { return "{}" }
        var lines: [String] = []
        for key in decisions.keys.sorted() {
            lines.append("    \"\(jsonEscape(key))\": \"\(decisions[key]!.rawValue)\"")
        }
        return "{\n" + lines.joined(separator: ",\n") + "\n  }"
    }

    static func cropJSON(_ rect: CropRect) -> String {
        "{\n" +
        "      \"x\": \(jsonNumber(rect.x)),\n" +
        "      \"y\": \(jsonNumber(rect.y)),\n" +
        "      \"w\": \(jsonNumber(rect.w)),\n" +
        "      \"h\": \(jsonNumber(rect.h))\n" +
        "    }"
    }

    static func cropsJSON(_ crops: [String: CropRect]) -> String {
        if crops.isEmpty { return "{}" }
        var lines: [String] = []
        for key in crops.keys.sorted() {
            lines.append("    \"\(jsonEscape(key))\": \(cropJSON(crops[key]!))")
        }
        return "{\n" + lines.joined(separator: ",\n") + "\n  }"
    }

    static func tiltsJSON(_ tilts: [String: Double]) -> String {
        if tilts.isEmpty { return "{}" }
        var lines: [String] = []
        for key in tilts.keys.sorted() {
            lines.append("    \"\(jsonEscape(key))\": \(jsonNumber(tilts[key]!))")
        }
        return "{\n" + lines.joined(separator: ",\n") + "\n  }"
    }

    static func rotationsJSON(_ rotations: [String: Int]) -> String {
        if rotations.isEmpty { return "{}" }
        var lines: [String] = []
        for key in rotations.keys.sorted() {
            lines.append("    \"\(jsonEscape(key))\": \(rotations[key]!)")
        }
        return "{\n" + lines.joined(separator: ",\n") + "\n  }"
    }

    static func stampsJSON(_ stamps: [String: [SessionField: Int64]]) -> String {
        if stamps.isEmpty { return "{}" }
        var lines: [String] = []
        for key in stamps.keys.sorted() {
            let fields = (stamps[key] ?? [:]).sorted { $0.key.rawValue < $1.key.rawValue }
            let inner = fields.map { "      \"\($0.key.rawValue)\": \($0.value)" }.joined(separator: ",\n")
            lines.append("    \"\(jsonEscape(key))\": {\n\(inner)\n    }")
        }
        return "{\n" + lines.joined(separator: ",\n") + "\n  }"
    }
}
