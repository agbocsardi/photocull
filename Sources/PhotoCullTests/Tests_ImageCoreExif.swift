import Foundation
import PhotoCullImage

// Tests_ImageCoreExif.swift — the portable EXIF summary (docs/IMAGE-PIPELINE.md
// §7 slice (f)). Runs on macOS and Linux: both the JPEG and its EXIF block are
// built here, byte by byte, so no ImageIO and no fixture files are needed. The
// golden check (image-core/examples/golden.rs) covers real encoded JPEGs and
// the RAW containers; this suite covers the Swift face of the same API.

// MARK: - A little-endian TIFF/EXIF writer (the subset the summary reads)

private struct ExifEntry {
    let tag: UInt16
    let type: UInt16
    let count: UInt32
    var value: [UInt8]
    /// Set for values longer than four bytes, which live in the data area.
    var offset: UInt32?
}

private func le16(_ value: UInt16) -> [UInt8] {
    [UInt8(value & 0xFF), UInt8(value >> 8)]
}

private func le32(_ value: UInt32) -> [UInt8] {
    [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8(value >> 24)]
}

private func be16(_ value: UInt16) -> [UInt8] {
    [UInt8(value >> 8), UInt8(value & 0xFF)]
}

private func asciiEntry(_ tag: UInt16, _ text: String) -> ExifEntry {
    var value = Array(text.utf8)
    value.append(0)
    return ExifEntry(tag: tag, type: 2, count: UInt32(value.count), value: value, offset: nil)
}

private func shortEntry(_ tag: UInt16, _ value: UInt16) -> ExifEntry {
    ExifEntry(tag: tag, type: 3, count: 1, value: le16(value), offset: nil)
}

private func longEntry(_ tag: UInt16, _ value: UInt32) -> ExifEntry {
    ExifEntry(tag: tag, type: 4, count: 1, value: le32(value), offset: nil)
}

private func rationalEntry(_ tag: UInt16, _ num: UInt32, _ denom: UInt32) -> ExifEntry {
    ExifEntry(tag: tag, type: 5, count: 1, value: le32(num) + le32(denom), offset: nil)
}

private func ifdSize(_ entries: [ExifEntry]) -> UInt32 {
    UInt32(2 + 12 * entries.count + 4)
}

private func appendIFD(_ out: inout [UInt8], _ entries: [ExifEntry]) {
    out += le16(UInt16(entries.count))
    for entry in entries {
        out += le16(entry.tag)
        out += le16(entry.type)
        out += le32(entry.count)
        if let offset = entry.offset {
            out += le32(offset)
        } else {
            var field = [UInt8](repeating: 0, count: 4)
            field.replaceSubrange(0..<entry.value.count, with: entry.value)
            out += field
        }
    }
    out += le32(0)  // no next IFD
}

/// IFD0 (Make, Model, Orientation, EXIF pointer) + the EXIF IFD (ISO,
/// ExposureTime, FNumber, DateTimeOriginal, OffsetTimeOriginal, LensModel,
/// FocalLength). Returned as an APP1 payload including `Exif\0\0`.
private func syntheticExif() -> Data {
    var ifd0 = [
        asciiEntry(0x010F, "PhotoCull Test"),
        asciiEntry(0x0110, "PC-1"),
        shortEntry(0x0112, 6),
        longEntry(0x8769, 0),  // EXIF IFD pointer, patched below
    ]
    var exifIFD = [
        shortEntry(0x8827, 400),
        rationalEntry(0x829A, 1, 250),
        rationalEntry(0x829D, 28, 10),
        rationalEntry(0x920A, 23, 1),
        asciiEntry(0x9003, "2026:12:06 10:00:00"),
        asciiEntry(0x9011, "+02:00"),
        asciiEntry(0xA434, "XF23mmF2 R WR"),
    ]
    ifd0.sort { $0.tag < $1.tag }
    exifIFD.sort { $0.tag < $1.tag }

    let ifd0Offset: UInt32 = 8
    let exifOffset = ifd0Offset + ifdSize(ifd0)
    var cursor = exifOffset + ifdSize(exifIFD)
    var data: [UInt8] = []
    for index in ifd0.indices where ifd0[index].value.count > 4 {
        ifd0[index].offset = cursor
        data += ifd0[index].value
        cursor += UInt32(ifd0[index].value.count)
        if ifd0[index].value.count % 2 == 1 {
            data.append(0)
            cursor += 1
        }
    }
    for index in exifIFD.indices where exifIFD[index].value.count > 4 {
        exifIFD[index].offset = cursor
        data += exifIFD[index].value
        cursor += UInt32(exifIFD[index].value.count)
        if exifIFD[index].value.count % 2 == 1 {
            data.append(0)
            cursor += 1
        }
    }
    if let index = ifd0.firstIndex(where: { $0.tag == 0x8769 }) {
        ifd0[index].value = le32(exifOffset)
    }

    var tiff: [UInt8] = Array("II".utf8) + le16(42) + le32(ifd0Offset)
    appendIFD(&tiff, ifd0)
    appendIFD(&tiff, exifIFD)
    tiff += data
    return Data(Array("Exif".utf8) + [0, 0] + tiff)
}

/// A marker-only JPEG: SOI, optional APP1 EXIF, a SOF0 frame header and EOI.
/// There is no scan data because every reader here stops before the scan, and
/// `probe` only needs the frame header's dimensions.
private func markerJPEG(width: UInt16, height: UInt16, exif: Data?) -> Data {
    var out: [UInt8] = [0xFF, 0xD8]
    if let exif {
        out += [0xFF, 0xE1] + be16(UInt16(2 + exif.count)) + [UInt8](exif)
    }
    out += [0xFF, 0xC0] + be16(11)  // segment length: 2 + 9 payload bytes
    out += [8]                    // sample precision
    out += be16(height)
    out += be16(width)
    out += [1, 1, 0x11, 0x00]     // one component, its spec and quant table
    out += [0xFF, 0xD9]           // EOI
    return Data(out)
}

// MARK: - Suite

func suiteImageCoreExif() throws {
    let jpeg = markerJPEG(width: 640, height: 480, exif: syntheticExif())
    let summary = try ImageCore.exif(jpeg)

    check(summary.make == "PhotoCull Test", "exif: make (got \(summary.make ?? "nil"))")
    check(summary.model == "PC-1", "exif: model (got \(summary.model ?? "nil"))")
    check(summary.lensModel == "XF23mmF2 R WR", "exif: lens model (got \(summary.lensModel ?? "nil"))")
    check(summary.iso == 400, "exif: ISO (got \(String(describing: summary.iso)))")
    check(summary.exposureTime == "1/250", "exif: exposure rational (got \(summary.exposureTime ?? "nil"))")
    checkClose(summary.exposureTimeSeconds ?? 0, 1.0 / 250.0, 1e-9, "exif: exposure seconds")
    checkClose(summary.fNumber ?? 0, 2.8, 1e-9, "exif: f-number")
    checkClose(summary.focalLengthMm ?? 0, 23, 1e-9, "exif: focal length")
    check(summary.dateTimeOriginal == "2026-12-06T10:00:00+02:00",
          "exif: ISO date + offset (got \(summary.dateTimeOriginal ?? "nil"))")
    check(summary.orientation == 6, "exif: orientation (got \(String(describing: summary.orientation)))")
    check(summary.pixelWidth == 480 && summary.pixelHeight == 640,
          "exif: oriented pixel size swaps for orientation 6 (got \(String(describing: summary.pixelWidth))x\(String(describing: summary.pixelHeight)))")
    check(!summary.isRaw, "exif: a JPEG is not a RAW")

    // The raw JSON is the portable contract: stable keys, no nulls.
    let json = try ImageCore.exifJSON(jpeg)
    let text = String(decoding: json, as: UTF8.self)
    check(text.hasPrefix("{\"make\":\"PhotoCull Test\""), "exifJSON: stable key order (got \(text.prefix(40)))")
    check(text.contains("\"exposure_time\":\"1/250\""), "exifJSON: rational exposure (got \(text))")
    check(!text.contains("null"), "exifJSON: absent fields omitted, not null")

    // A JPEG without EXIF is an empty summary, not an error.
    let plain = markerJPEG(width: 320, height: 200, exif: nil)
    let empty = try ImageCore.exif(plain)
    check(empty.make == nil && empty.iso == nil && empty.dateTimeOriginal == nil,
          "no EXIF: summary fields stay nil")
    check(empty.pixelWidth == 320 && empty.pixelHeight == 200, "no EXIF: probe still gives the size")
    check(!empty.isRaw, "no EXIF: not a RAW")

    // Hostile bytes: a typed error, no crash.
    do {
        _ = try ImageCore.exifJSON(Data(repeating: 0x42, count: 4096))
        check(false, "garbage bytes: exifJSON throws")
    } catch let error as ImageCoreError {
        checkEqual(error.status, 3, "garbage bytes: PC_UNSUPPORTED")
    } catch {
        check(false, "garbage bytes: unexpected error \(error)")
    }
}
