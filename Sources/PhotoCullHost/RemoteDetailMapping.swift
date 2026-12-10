#if canImport(Darwin)
import Darwin
import Foundation
import PhotoCullCore
import PhotoCullImage
import PhotoCullServer

// RemoteDetailMapping.swift — how the host's wire bodies (`SessionDetail`,
// `SessionSummary`) become the client's `LibrarySessionSnapshot`, records and
// Finalize summaries. Pure functions of the wire data.
extension RemoteLibraryClient {
    // MARK: - Detail mapping

    func fetchDetail(id: String) async throws -> SessionDetail {
        let reply = try await send("GET", path: "/api/sessions/\(try Self.component(id))")
        guard reply.status == 200 else {
            // 410 is the host's own word that the session is finalized.
            if reply.status == 410 { sessionGone(id) }
            throw Self.remoteError(reply, context: "session \(id)")
        }
        return try JSONDecoder().decode(SessionDetail.self, from: reply.body)
    }

    /// One wire detail as the client's own view. The Mac never resolves a
    /// photo by name here — its bytes come from the local cache — so the rows
    /// carry stems and slot states only.
    static func snapshot(from detail: SessionDetail) -> LibrarySessionSnapshot {
        var photos: [PhotoRecord] = []
        var decisions: [DecisionRecord] = []
        photos.reserveCapacity(detail.photos.count)
        decisions.reserveCapacity(detail.photos.count)
        var verified = 0
        var required = 0
        for photo in detail.photos {
            let stem = photo.stem.uppercased()
            // The names are what the UI reads a RAW's extension from (the +RAW
            // badge); the bytes still come from this client's own cache, never
            // from a path built out of them. The EXIF summary is kept in the
            // store's own `exif_json` shape.
            photos.append(PhotoRecord(sessionID: detail.id, stem: stem,
                                      jpgName: photo.jpgName,
                                      jpgState: state(photo.jpgState),
                                      rawName: photo.rawName,
                                      rawState: state(photo.rawState),
                                      exifJSON: photo.exif.flatMap(exifJSON)))
            if photo.jpgState == "complete" { verified += 1 }
            if photo.rawState == "complete" { verified += 1 }
            if photo.jpgState != nil { required += 1 }
            if photo.rawState != nil, decision(photo.decision) != .reject { required += 1 }
            let stamps = photo.stamps
            decisions.append(DecisionRecord(
                stem: stem,
                decision: decision(photo.decision),
                decisionAt: stamps?.decision ?? 0,
                rotation: photo.rotation,
                rotationAt: stamps?.rotation ?? 0,
                crop: photo.crop.map { PhotoCullCore.CropRect(x: $0.x, y: $0.y,
                                                              w: $0.w, h: $0.h) },
                cropAt: stamps?.crop ?? 0,
                tilt: photo.tilt,
                tiltAt: stamps?.tilt ?? 0))
        }
        return LibrarySessionSnapshot(
            session: record(fromDetail: detail),
            photos: photos,
            decisions: decisions,
            counts: counts(photos: photos, decisions: decisions),
            upload: SessionUploadProgress(verified: verified, required: required))
    }

    /// A stem in a listed session exists on the host, so a slot state the body
    /// leaves out means "no such slot" (never "still arriving"): it reads as
    /// complete here. Whether the slot exists at all is what the upload rollup
    /// and `hasRaw` below use the body's optional fields for.
    static func state(_ raw: String?) -> PhotoFileState {
        guard let raw else { return .complete }
        return PhotoFileState(rawValue: raw) ?? .complete
    }

    static func exifJSON(_ summary: PhotoExifSummary) -> String? {
        guard let data = try? JSONEncoder().encode(summary) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func decision(_ value: DecisionValue) -> Decision {
        switch value {
        case .keep: return .keep
        case .reject: return .reject
        case .undecided: return .undecided
        }
    }

    /// The rollup the sidebar shows, from the detail itself: `cropped` is the
    /// store's rule (`crop_json IS NOT NULL`).
    static func counts(photos: [PhotoRecord],
                               decisions: [DecisionRecord]) -> SessionCullCounts {
        var byStem: [String: DecisionRecord] = [:]
        for row in decisions { byStem[row.stem] = row }
        var keep = 0, reject = 0, cropped = 0
        for photo in photos {
            switch byStem[photo.stem]?.decision ?? .undecided {
            case .keep: keep += 1
            case .reject: reject += 1
            case .undecided: break
            }
            if byStem[photo.stem]?.crop != nil { cropped += 1 }
        }
        return SessionCullCounts(total: photos.count, keep: keep, reject: reject,
                                 cropped: cropped)
    }

    static func record(_ summary: SessionSummary) -> SessionRecord {
        record(id: summary.id, date: summary.date, folder: summary.folder,
               status: summary.status, rev: summary.rev)
    }

    static func record(fromDetail detail: SessionDetail) -> SessionRecord {
        record(id: detail.id, date: detail.date, folder: detail.folder,
               status: detail.status, rev: detail.rev)
    }

    static func record(id: String, date: String, folder: String?,
                               status: String, rev: Int64) -> SessionRecord {
        SessionRecord(id: id, date: date, folderName: folder ?? id,
                      status: LibrarySessionStatus(rawValue: status) ?? .open,
                      rev: rev, createdAt: 0)
    }

    /// A Core `Session` built from the server's decisions, so Finalize's own
    /// edit rule (`FinalizeStemEdit.effective`) decides the edits it would move —
    /// the same helper the store-backed hosts use, never a copy.
    static func sessionModel(from detail: SessionDetail) -> Session {
        var decisions: [String: Decision] = [:]
        var rotations: [String: Int] = [:]
        var crops: [String: PhotoCullCore.CropRect] = [:]
        var tilts: [String: Double] = [:]
        var stamps: [String: [SessionField: Int64]] = [:]
        for photo in detail.photos {
            let stem = photo.stem.uppercased()
            decisions[stem] = decision(photo.decision)
            if photo.rotation != 0 { rotations[stem] = photo.rotation }
            if let crop = photo.crop {
                crops[stem] = PhotoCullCore.CropRect(x: crop.x, y: crop.y, w: crop.w, h: crop.h)
            }
            if photo.tilt != 0 { tilts[stem] = photo.tilt }
            var row: [SessionField: Int64] = [:]
            if let value = photo.stamps?.decision, value > 0 { row[.decision] = value }
            if let value = photo.stamps?.rotation, value > 0 { row[.rotation] = value }
            if let value = photo.stamps?.crop, value > 0 { row[.crop] = value }
            if let value = photo.stamps?.tilt, value > 0 { row[.tilt] = value }
            if !row.isEmpty { stamps[stem] = row }
        }
        return Session(version: 1, decisions: decisions, lastIndex: 0, crops: crops,
                       tilts: tilts, rotations: rotations, stamps: stamps)
    }

    static func summary(from detail: SessionDetail) -> LibraryFinalizeSummary {
        let record = record(fromDetail: detail)
        let session = sessionModel(from: detail)
        var decisions: [String: Decision] = [:]
        for photo in detail.photos { decisions[photo.stem.uppercased()] = session.get(photo.stem) }
        let edits = decisions.keys.reduce(into: [String: FinalizeStemEdit]()) { edits, stem in
            edits[stem] = FinalizeStemEdit.effective(in: session, stem: stem)
        }
        let consent = FinalizeConsentSnapshot(date: record.folderName, decisions: decisions,
                                              fileIdentities: [:], edits: edits)
        var keep = 0, reject = 0, undecided = 0, keepRAW = 0, rejectRAW = 0
        for photo in detail.photos {
            switch session.get(photo.stem) {
            case .keep:
                keep += 1
                if photo.hasRaw { keepRAW += 1 }
            case .reject:
                reject += 1
                if photo.hasRaw { rejectRAW += 1 }
            case .undecided:
                undecided += 1
            }
        }
        let stats = FinalizeStats(date: record.folderName, keep: keep, reject: reject,
                                  undecided: undecided, keepRAW: keepRAW, rejectRAW: rejectRAW)
        return LibraryFinalizeSummary(session: record, stats: stats, consent: consent)
    }
}
#endif
