import Foundation

// Wire types for HTTP API v1 as specified in docs/REMOTE-CULL.md §3.
// Field names, value ranges and null-ness are part of that contract: do not
// rename a property without changing the contract and the PWA together.

/// Immich hand-off queue depth for `GET /api/health` (docs/REMOTE-CULL.md §3).
/// Present only on a host with the §9 hand-off configured.
public struct ImmichHealth: Codable, Sendable, Equatable {
    /// Dates queued and still to upload.
    public var pending: Int
    /// Dates dropped because retrying cannot help (their reason is on disk).
    public var failed: Int

    public init(pending: Int, failed: Int) {
        self.pending = pending
        self.failed = failed
    }
}

/// Body of `GET /api/health`.
public struct HealthResponse: Codable, Sendable, Equatable {
    public var ok: Bool
    public var api: Int
    public var name: String
    /// The host's library mode: `dev`, `real` or `fixture` (§7: an uploader
    /// only syncs to a host in its own mode).
    public var mode: String
    /// Whether `/api/sync` upload routes exist on this host.
    public var upload: Bool
    /// Optional and additive: absent unless the host has the Immich hand-off
    /// configured, so a client that does not know it sees the old body.
    public var immich: ImmichHealth?
    /// Optional and additive: `true` only on a host that registers
    /// `POST /api/sessions/{date}/finalize` (§8); absent everywhere else, so the
    /// Mac's embedded API keeps its old body and the PWA hides Finalize there.
    public var finalize: Bool?

    public init(ok: Bool = true, api: Int = 1, name: String, mode: String, upload: Bool,
                immich: ImmichHealth? = nil, finalize: Bool? = nil) {
        self.ok = ok
        self.api = api
        self.name = name
        self.mode = mode
        self.upload = upload
        self.immich = immich
        self.finalize = finalize
    }
}

/// One original in a sync status (docs/REMOTE-CULL.md §7).
public struct SyncFileStatus: Codable, Sendable, Equatable {
    /// `missing`, `partial`, `complete` or `present`.
    public var state: String
    public var name: String
    /// Bytes the host holds: the offset the next upload of this file starts at.
    public var received: Int64

    public init(name: String, state: String, received: Int64) {
        self.name = name
        self.state = state
        self.received = received
    }
}

/// Body of `GET /api/sync/sessions/{date}` and `PUT …/manifest`.
public struct SyncStatusResponse: Codable, Sendable, Equatable {
    public var date: String
    /// Stems whose stored preview matches the manifest's preview source.
    public var previews: [String]
    /// Stems whose rendered edited keeper this host holds (§7). Additive: a
    /// client that does not use it loses nothing, and an absent key reads as
    /// an empty list.
    public var edits: [String]
    public var files: [SyncFileStatus]

    public init(date: String, previews: [String], edits: [String] = [], files: [SyncFileStatus]) {
        self.date = date
        self.previews = previews
        self.edits = edits
        self.files = files
    }

    private enum CodingKeys: String, CodingKey {
        case date, previews, edits, files
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.date = try container.decode(String.self, forKey: .date)
        self.previews = try container.decode([String].self, forKey: .previews)
        self.files = try container.decode([SyncFileStatus].self, forKey: .files)
        // §7 additive field: a host that does not hold edits sends no key.
        self.edits = try container.decodeIfPresent([String].self, forKey: .edits) ?? []
    }
}

/// Session rollup shown by `GET /api/sessions`.
public enum SessionStatus: String, Codable, Sendable, CaseIterable {
    case empty
    case unstarted
    case inProgress = "in progress"
    case complete
}

public struct SessionSummary: Codable, Sendable, Equatable {
    public var date: String
    public var total: Int
    public var keep: Int
    public var reject: Int
    public var undecided: Int
    public var status: SessionStatus

    public init(date: String, total: Int, keep: Int, reject: Int, undecided: Int, status: SessionStatus) {
        self.date = date
        self.total = total
        self.keep = keep
        self.reject = reject
        self.undecided = undecided
        self.status = status
    }
}

/// Body of `GET /api/sessions`.
public struct SessionsResponse: Codable, Sendable, Equatable {
    public var sessions: [SessionSummary]

    public init(sessions: [SessionSummary]) {
        self.sessions = sessions
    }
}

/// A decision as stored in the sidecar.
public enum DecisionValue: String, Codable, Sendable, CaseIterable {
    case keep
    case reject
    case undecided
}

/// Crop rectangle as the sidecar stores it: normalized 0…1 fractions with the
/// origin top-left, in the frame the photo is shown in after EXIF orientation,
/// quarter turns and tilt (the same rect `CropRect` in `PhotoCullCore.Session`
/// documents).
public struct CropRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double

    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }
}

/// Per-field sidecar stamps of the fields API v1 can change
/// (docs/REMOTE-CULL.md §2, §3): a client that knows them can tell which side
/// of a shared session last wrote a decision, a rotation, a crop or a tilt.
/// Additive — a client that ignores the key loses nothing — and an absent field
/// means the sidecar never stamped it.
public struct SessionStamps: Codable, Sendable, Equatable {
    public var decision: Int64?
    public var rotation: Int64?
    public var crop: Int64?
    public var tilt: Int64?

    /// Nil (no key at all) when no field carries a stamp; a field without one
    /// is omitted, not sent as 0.
    public init?(decision: Int64, rotation: Int64, crop: Int64 = 0, tilt: Int64 = 0) {
        guard decision > 0 || rotation > 0 || crop > 0 || tilt > 0 else { return nil }
        self.decision = decision > 0 ? decision : nil
        self.rotation = rotation > 0 ? rotation : nil
        self.crop = crop > 0 ? crop : nil
        self.tilt = tilt > 0 ? tilt : nil
    }
}

/// One photo inside `GET /api/sessions/{date}`.
///
/// `crop` is encoded as an explicit `null` when unset, as the contract requires.
public struct SessionPhoto: Codable, Sendable, Equatable {
    public var stem: String
    public var hasRaw: Bool
    /// Always present; `undecided` when the sidecar has no decision.
    public var decision: DecisionValue
    public var rotation: Int
    public var tilt: Double
    public var crop: CropRect?
    /// Preview URL including the `?v=<etag>` cache buster.
    public var preview: String
    /// Per-field stamps for `decision`, `rotation`, `crop` and `tilt`; absent when none has one.
    public var stamps: SessionStamps?

    public init(stem: String, hasRaw: Bool, decision: DecisionValue, rotation: Int,
                tilt: Double, crop: CropRect?, preview: String, stamps: SessionStamps? = nil) {
        self.stem = stem
        self.hasRaw = hasRaw
        self.decision = decision
        self.rotation = rotation
        self.tilt = tilt
        self.crop = crop
        self.preview = preview
        self.stamps = stamps
    }

    private enum CodingKeys: String, CodingKey {
        case stem, hasRaw, decision, rotation, tilt, crop, preview, stamps
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.stem = try container.decode(String.self, forKey: .stem)
        self.hasRaw = try container.decode(Bool.self, forKey: .hasRaw)
        self.decision = try container.decodeIfPresent(DecisionValue.self, forKey: .decision) ?? .undecided
        self.rotation = try container.decodeIfPresent(Int.self, forKey: .rotation) ?? 0
        self.tilt = try container.decodeIfPresent(Double.self, forKey: .tilt) ?? 0
        self.crop = try container.decodeIfPresent(CropRect.self, forKey: .crop)
        self.preview = try container.decode(String.self, forKey: .preview)
        self.stamps = try container.decodeIfPresent(SessionStamps.self, forKey: .stamps)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.stem, forKey: .stem)
        try container.encode(self.hasRaw, forKey: .hasRaw)
        try container.encode(self.decision, forKey: .decision)
        try container.encode(self.rotation, forKey: .rotation)
        try container.encode(self.tilt, forKey: .tilt)
        if let crop = self.crop {
            try container.encode(crop, forKey: .crop)
        } else {
            try container.encodeNil(forKey: .crop)
        }
        try container.encode(self.preview, forKey: .preview)
        try container.encodeIfPresent(self.stamps, forKey: .stamps)
    }
}

/// Body of `GET /api/sessions/{date}` and `POST /api/sessions/{date}/changes`.
public struct SessionDetail: Codable, Sendable, Equatable {
    public var date: String
    /// Opaque revision that changes whenever the sidecar, manifest, or preview availability changes.
    public var rev: String
    public var lastIndex: Int
    /// Ascending stem, the order the Mac app shows.
    public var photos: [SessionPhoto]

    public init(date: String, rev: String, lastIndex: Int, photos: [SessionPhoto]) {
        self.date = date
        self.rev = rev
        self.lastIndex = lastIndex
        self.photos = photos
    }

    private enum CodingKeys: String, CodingKey {
        case date, rev, photos
        case lastIndex = "last_index"
    }
}

/// A validated change ready to be applied by a backend.
///
/// `at` is already clamped to the server clock and the value normalized (the
/// Mac's crop clamping and tilt grid, §3) by the time a backend sees it.
public struct SessionChange: Sendable, Equatable {
    public enum Value: Sendable, Equatable {
        case decision(DecisionValue)
        case rotation(Int)
        /// `nil` clears the crop.
        case crop(CropRect?)
        /// Degrees on the Mac's 0.25 grid; 0 clears the tilt.
        case tilt(Double)
    }

    public var stem: String
    public var value: Value
    /// Unix milliseconds, clamped to at most the server's now + 60 s.
    public var at: Int64

    public init(stem: String, value: Value, at: Int64) {
        self.stem = stem
        self.value = value
        self.at = at
    }
}
