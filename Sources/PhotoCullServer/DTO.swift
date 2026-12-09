import Foundation

// Wire types for HTTP API v1 as specified in docs/REMOTE-CULL.md §3.
// Field names, value ranges and null-ness are part of that contract: do not
// rename a property without changing the contract and the PWA together.

/// Immich queue depth for `GET /api/health` (docs/ARCHITECTURE.md §3.1, §5).
/// Present only on a host with a configured Immich target.
public struct ImmichHealth: Codable, Sendable, Equatable {
    /// Files still to upload.
    public var pending: Int
    /// Files given up on for good (each retryable from `POST /api/immich/retry`).
    public var failed: Int

    public init(pending: Int, failed: Int) {
        self.pending = pending
        self.failed = failed
    }
}

/// One `failed` file in the Immich queue (`GET /api/immich/status`).
public struct ImmichFailedItem: Codable, Sendable, Equatable {
    /// UPPERCASED photo stem: the queue row's id for that photo's file.
    public var stem: String
    /// The archive folder the file was queued from.
    public var date: String
    /// Why it was given up on, already scrubbed of the API key.
    public var lastError: String?

    public init(stem: String, date: String, lastError: String?) {
        self.stem = stem
        self.date = date
        self.lastError = lastError
    }

    private enum CodingKeys: String, CodingKey {
        case stem, date
        case lastError = "last_error"
    }
}

/// Body of `GET /api/immich/status` (docs/ARCHITECTURE.md §3.1, §5): the queue's
/// depth plus the rows that failed, so an owner can see why without SSHing in.
public struct ImmichStatusResponse: Codable, Sendable, Equatable {
    public var pending: Int
    public var done: Int
    public var failed: Int
    /// The `failed` rows (oldest first), at most `ImmichStatusResponse.failedItemLimit`.
    public var items: [ImmichFailedItem]

    /// A status body is a diagnostic, not an archive of every failure.
    public static let failedItemLimit = 200

    public init(pending: Int, done: Int, failed: Int, items: [ImmichFailedItem]) {
        self.pending = pending
        self.done = done
        self.failed = failed
        self.items = items
    }
}

/// Body of `POST /api/immich/retry`: how many failed rows were requeued, and the
/// queue's depth afterwards.
public struct ImmichRetryResponse: Codable, Sendable, Equatable {
    public var requeued: Int
    public var pending: Int
    public var failed: Int

    public init(requeued: Int, pending: Int, failed: Int) {
        self.requeued = requeued
        self.pending = pending
        self.failed = failed
    }
}

/// Body of `GET /api/health`.
public struct HealthResponse: Codable, Sendable, Equatable {
    public var ok: Bool
    /// The API generation this host serves (docs/ARCHITECTURE.md §3.1): `2`
    /// since the session-id routes, while the legacy `/api/sync` routes the
    /// Mac's `SyncClient` still uses stay registered until Slice 5.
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

    public init(ok: Bool = true, api: Int = 2, name: String, mode: String, upload: Bool,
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
    public var files: [SyncFileStatus]

    public init(date: String, previews: [String], files: [SyncFileStatus]) {
        self.date = date
        self.previews = previews
        self.files = files
    }
}

/// One session as `GET /api/sessions` lists it.
///
/// Sessions are addressed by the opaque `id` (docs/ARCHITECTURE.md §2.3), never
/// by `date`: two shoots on the same calendar day have different ids, and a
/// finalized session's id is never reused.
public struct SessionSummary: Codable, Sendable, Equatable {
    /// Opaque session id, the key of every session route.
    public var id: String
    /// `YYYY-MM-DD` or `undated`: display only, never an address.
    public var date: String
    /// The store's status: `open`, `recovering` in a list, `finalized` in a
    /// finalize summary.
    public var status: String
    /// The store's monotonic revision: changes whenever the session's photos or
    /// decisions do.
    public var rev: Int64
    public var total: Int
    public var keep: Int
    public var reject: Int
    public var undecided: Int
    /// §3.1 upload progress: declared files that are `complete` on the host.
    /// Optional and additive, so a client that ignores it decodes the old body.
    public var verified: Int?
    /// Declared files that must still arrive. A rejected photo's RAW is never
    /// sent, so it is not required (the same rule the finalize refusal applies).
    public var required: Int?
    /// The session's folder name on the host (`sessions.folder_name`), which is
    /// what the Mac keys its sidebar by and what this session's archive/trash
    /// folders are named. Additive: a client that ignores it falls back to `id`.
    public var folder: String?

    public init(id: String, date: String, status: String, rev: Int64,
                total: Int, keep: Int, reject: Int, undecided: Int,
                verified: Int? = nil, required: Int? = nil, folder: String? = nil) {
        self.id = id
        self.date = date
        self.status = status
        self.rev = rev
        self.total = total
        self.keep = keep
        self.reject = reject
        self.undecided = undecided
        self.verified = verified
        self.required = required
        self.folder = folder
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

/// The cached EXIF summary of a photo (`photos.exif_json`), decoded from
/// `image-core`'s stable JSON (docs/ARCHITECTURE.md §3.1). Additive: it is
/// absent until the host has derived it, and a client that ignores it sees the
/// old photo body.
public struct PhotoExifSummary: Codable, Sendable, Equatable {
    public var make: String?
    public var model: String?
    public var lensModel: String?
    public var iso: UInt32?
    /// Exposure as the camera wrote it, reduced: "1/250", or "2" for whole seconds.
    public var exposureTime: String?
    public var exposureTimeSeconds: Double?
    public var fNumber: Double?
    public var focalLengthMm: Double?
    public var dateTimeOriginal: String?
    /// EXIF orientation 1...8, when present.
    public var orientation: UInt8?
    /// Oriented pixel size (width and height swap for 5...8).
    public var pixelWidth: UInt32?
    public var pixelHeight: UInt32?
    public var isRaw: Bool?

    public init(make: String? = nil, model: String? = nil, lensModel: String? = nil,
                iso: UInt32? = nil, exposureTime: String? = nil,
                exposureTimeSeconds: Double? = nil, fNumber: Double? = nil,
                focalLengthMm: Double? = nil, dateTimeOriginal: String? = nil,
                orientation: UInt8? = nil, pixelWidth: UInt32? = nil,
                pixelHeight: UInt32? = nil, isRaw: Bool? = nil) {
        self.make = make
        self.model = model
        self.lensModel = lensModel
        self.iso = iso
        self.exposureTime = exposureTime
        self.exposureTimeSeconds = exposureTimeSeconds
        self.fNumber = fNumber
        self.focalLengthMm = focalLengthMm
        self.dateTimeOriginal = dateTimeOriginal
        self.orientation = orientation
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.isRaw = isRaw
    }

    /// The stored JSON object, or nil when there is none or it does not decode.
    public static func decode(_ text: String?) -> PhotoExifSummary? {
        guard let text, !text.isEmpty, let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PhotoExifSummary.self, from: data)
    }

    private enum CodingKeys: String, CodingKey {
        case make, model, iso, orientation
        case lensModel = "lens_model"
        case exposureTime = "exposure_time"
        case exposureTimeSeconds = "exposure_time_seconds"
        case fNumber = "f_number"
        case focalLengthMm = "focal_length_mm"
        case dateTimeOriginal = "date_time_original"
        case pixelWidth = "pixel_width"
        case pixelHeight = "pixel_height"
        case isRaw = "is_raw"
    }
}

/// One photo inside `GET /api/sessions/{id}`.
///
/// `crop` is encoded as an explicit `null` when unset, as the contract requires.
public struct SessionPhoto: Codable, Sendable, Equatable {
    public var stem: String
    public var hasRaw: Bool
    /// The JPG slot's upload state (`missing`, `partial`, `complete`); absent
    /// when the stem has no JPG slot at all.
    public var jpgState: String?
    /// The RAW slot's upload state; absent when the stem has no RAW slot.
    public var rawState: String?
    /// The host's cached EXIF summary; absent until it has been derived.
    public var exif: PhotoExifSummary?
    /// Always present; `undecided` when the store has no decision row.
    public var decision: DecisionValue
    public var rotation: Int
    public var tilt: Double
    public var crop: CropRect?
    /// Preview URL including the `?v=<etag>` cache buster.
    public var preview: String
    /// Full-res JPG URL (`…/original`) when the session holds a complete JPG for
    /// this stem; absent while the JPG is missing, partial, or never declared.
    public var original: String?
    /// Per-field stamps for `decision`, `rotation`, `crop` and `tilt`; absent when none has one.
    public var stamps: SessionStamps?

    public init(stem: String, hasRaw: Bool, decision: DecisionValue, rotation: Int,
                tilt: Double, crop: CropRect?, preview: String, original: String? = nil,
                stamps: SessionStamps? = nil, jpgState: String? = nil, rawState: String? = nil,
                exif: PhotoExifSummary? = nil) {
        self.stem = stem
        self.hasRaw = hasRaw
        self.jpgState = jpgState
        self.rawState = rawState
        self.exif = exif
        self.decision = decision
        self.rotation = rotation
        self.tilt = tilt
        self.crop = crop
        self.preview = preview
        self.original = original
        self.stamps = stamps
    }

    private enum CodingKeys: String, CodingKey {
        case stem, hasRaw, decision, rotation, tilt, crop, preview, original, stamps
        case jpgState, rawState, exif
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.stem = try container.decode(String.self, forKey: .stem)
        self.hasRaw = try container.decode(Bool.self, forKey: .hasRaw)
        self.jpgState = try container.decodeIfPresent(String.self, forKey: .jpgState)
        self.rawState = try container.decodeIfPresent(String.self, forKey: .rawState)
        self.exif = try container.decodeIfPresent(PhotoExifSummary.self, forKey: .exif)
        self.decision = try container.decodeIfPresent(DecisionValue.self, forKey: .decision) ?? .undecided
        self.rotation = try container.decodeIfPresent(Int.self, forKey: .rotation) ?? 0
        self.tilt = try container.decodeIfPresent(Double.self, forKey: .tilt) ?? 0
        self.crop = try container.decodeIfPresent(CropRect.self, forKey: .crop)
        self.preview = try container.decode(String.self, forKey: .preview)
        self.original = try container.decodeIfPresent(String.self, forKey: .original)
        self.stamps = try container.decodeIfPresent(SessionStamps.self, forKey: .stamps)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.stem, forKey: .stem)
        try container.encode(self.hasRaw, forKey: .hasRaw)
        try container.encodeIfPresent(self.jpgState, forKey: .jpgState)
        try container.encodeIfPresent(self.rawState, forKey: .rawState)
        try container.encodeIfPresent(self.exif, forKey: .exif)
        try container.encode(self.decision, forKey: .decision)
        try container.encode(self.rotation, forKey: .rotation)
        try container.encode(self.tilt, forKey: .tilt)
        if let crop = self.crop {
            try container.encode(crop, forKey: .crop)
        } else {
            try container.encodeNil(forKey: .crop)
        }
        try container.encode(self.preview, forKey: .preview)
        try container.encodeIfPresent(self.original, forKey: .original)
        try container.encodeIfPresent(self.stamps, forKey: .stamps)
    }
}

/// Body of `GET /api/sessions/{id}` and `POST /api/sessions/{id}/changes`.
public struct SessionDetail: Codable, Sendable, Equatable {
    /// Opaque session id, the key of every session route.
    public var id: String
    /// `YYYY-MM-DD` or `undated`: display only.
    public var date: String
    /// The store's status (`open`, `finalizing`, `recovering`).
    public var status: String
    /// The store's monotonic revision (docs/ARCHITECTURE.md §2.4).
    public var rev: Int64
    /// The legacy sidecar cursor has no equivalent in `state.db`; always 0.
    public var lastIndex: Int
    /// Ascending stem, the order the Mac app shows.
    public var photos: [SessionPhoto]
    /// The session's folder name on the host (`sessions.folder_name`). The
    /// session list and the Finalize result carry it too; it is additive and a
    /// client that ignores it falls back to `id`.
    public var folder: String?

    public init(id: String, date: String, status: String, rev: Int64,
                lastIndex: Int, photos: [SessionPhoto], folder: String? = nil) {
        self.id = id
        self.date = date
        self.status = status
        self.rev = rev
        self.lastIndex = lastIndex
        self.photos = photos
        self.folder = folder
    }

    private enum CodingKeys: String, CodingKey {
        case id, date, status, rev, photos, folder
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

// MARK: - Upload sessions (docs/ARCHITECTURE.md §3.2)

// Wire types for the v2 upload routes. A client (the Mac in Home Server mode)
// chooses the session id, declares exactly which bytes it will send, and then
// streams them. Field names are part of the contract.

/// One declared file: the bytes the client will send and how to check them.
public struct UploadFileBody: Codable, Sendable, Equatable {
    /// File name inside the session folder, e.g. `DSCF1234.RAF`.
    public var name: String
    public var size: Int64
    /// 64 lowercase hex digits.
    public var sha256: String
    /// Modification time to stamp on the landed file, nanoseconds since the epoch.
    public var mtimeNS: Int64

    public init(name: String, size: Int64, sha256: String, mtimeNS: Int64) {
        self.name = name
        self.size = size
        self.sha256 = sha256
        self.mtimeNS = mtimeNS
    }

    private enum CodingKeys: String, CodingKey {
        case name, size, sha256
        case mtimeNS = "mtime_ns"
    }
}

/// One declared photo pair. At least one of `jpg`/`raw` is normally set.
public struct UploadPhotoBody: Codable, Sendable, Equatable {
    public var stem: String
    public var jpg: UploadFileBody?
    public var raw: UploadFileBody?

    public init(stem: String, jpg: UploadFileBody? = nil, raw: UploadFileBody? = nil) {
        self.stem = stem
        self.jpg = jpg
        self.raw = raw
    }
}

/// Body of `POST /api/uploads/sessions`. Declaring the same manifest again is a
/// no-op, which is what makes the route safe to retry.
public struct UploadManifestBody: Codable, Sendable, Equatable {
    /// Client-generated opaque id; also the session's `inbox/` folder name.
    public var id: String
    /// `YYYY-MM-DD` or `undated`.
    public var date: String
    public var photos: [UploadPhotoBody]

    public init(id: String, date: String, photos: [UploadPhotoBody]) {
        self.id = id
        self.date = date
        self.photos = photos
    }
}

/// Upload state of one declared file.
public struct UploadFileStatusResponse: Codable, Sendable, Equatable {
    /// `jpg` or `raw`.
    public var slot: String
    public var name: String
    public var size: Int64
    /// `missing`, `partial` or `complete`.
    public var state: String
    /// Bytes accepted so far; equals `size` once `state` is `complete`.
    public var received: Int64

    public init(slot: String, name: String, size: Int64, state: String, received: Int64) {
        self.slot = slot
        self.name = name
        self.size = size
        self.state = state
        self.received = received
    }
}

/// Upload state of one stem.
public struct UploadPhotoStatusResponse: Codable, Sendable, Equatable {
    public var stem: String
    public var jpg: UploadFileStatusResponse?
    public var raw: UploadFileStatusResponse?

    public init(stem: String, jpg: UploadFileStatusResponse?, raw: UploadFileStatusResponse?) {
        self.stem = stem
        self.jpg = jpg
        self.raw = raw
    }
}

/// Body of `POST /api/uploads/sessions` and `GET /api/uploads/sessions/{id}`.
public struct UploadSessionResponse: Codable, Sendable, Equatable {
    /// The opaque session id the client chose.
    public var id: String
    /// `YYYY-MM-DD` or `undated`: display only.
    public var date: String
    /// The store's status (`open`, `finalizing`, `recovering`, `finalized`).
    public var status: String
    /// The store's monotonic revision.
    public var rev: Int64
    /// Sorted by stem.
    public var photos: [UploadPhotoStatusResponse]
    /// Stems whose preview the host holds and would serve right now, sorted.
    public var previews: [String]

    public init(id: String, date: String, status: String, rev: Int64,
                photos: [UploadPhotoStatusResponse], previews: [String]) {
        self.id = id
        self.date = date
        self.status = status
        self.rev = rev
        self.photos = photos
        self.previews = previews
    }
}
