// The Swift face of image-core (docs/IMAGE-PIPELINE.md §4): bytes in, bytes
// out, no paths and no policy. Every call is a checked pass through the C ABI
// in CPhotoCullImage; buffers the core allocates are copied out and released
// with pc_free. The core is thread-safe, so callers only bound concurrency.
import CPhotoCullImage
import Foundation

/// Facts about a JPEG (or a RAW's embedded preview). Mirrors `PcProbe`.
public struct Probe: Sendable, Equatable {
    /// Stored (coded) size, before EXIF orientation.
    public var width: UInt32
    public var height: UInt32
    /// Size after EXIF orientation (width and height swap for 5...8).
    public var orientedWidth: UInt32
    public var orientedHeight: UInt32
    /// EXIF orientation 1...8; 1 when absent or invalid.
    public var orientation: UInt8
    public var hasICC: Bool
    /// The bytes were a RAW and this describes its embedded JPEG.
    public var isRaw: Bool
}

/// One edit in session-sidecar terms. Applied in this order: EXIF orientation,
/// quarter turns, tilt, crop. `nil` crop means the whole frame.
public struct Edit: Sendable, Equatable {
    /// Normalised crop rect, origin top-left, in the turned + tilted frame.
    public struct Crop: Sendable, Equatable {
        public var x: Double
        public var y: Double
        public var w: Double
        public var h: Double
        public init(x: Double, y: Double, w: Double, h: Double) {
            self.x = x; self.y = y; self.w = w; self.h = h
        }
    }

    /// Any integer; the core normalises it mod 4. 1 = 90 degrees clockwise.
    public var quarterTurns: Int32
    /// Positive = clockwise; |tilt| <= 45. Rotate-to-fill, same canvas size.
    public var tiltDegrees: Double
    public var crop: Crop?

    public init(quarterTurns: Int32 = 0, tiltDegrees: Double = 0, crop: Crop? = nil) {
        self.quarterTurns = quarterTurns
        self.tiltDegrees = tiltDegrees
        self.crop = crop
    }
}

/// RGBA8 pixels returned by `ImageCore.renderRGBA`, tightly packed.
public struct RenderedPixels: Sendable {
    public var data: Data
    public var width: UInt32
    public var height: UInt32
}

/// The portable EXIF summary (`ImageCore.exif`): the same fields on macOS and
/// Linux, so a headless host can fill `photos.exif_json` without ImageIO. It is
/// decoded from the core's stable JSON; the Mac's ImageIO reader
/// (`ExifReader`) stays the source for Ingest's `captureDate`.
public struct ImageCoreExif: Codable, Sendable, Equatable {
    public var make: String?
    public var model: String?
    public var lensModel: String?
    public var iso: UInt32?
    /// ExposureTime as the camera wrote it, reduced: "1/250", or "2" for whole seconds.
    public var exposureTime: String?
    public var exposureTimeSeconds: Double?
    public var fNumber: Double?
    public var focalLengthMm: Double?
    /// "YYYY-MM-DDTHH:MM:SS", plus OffsetTimeOriginal when valid.
    public var dateTimeOriginal: String?
    /// EXIF orientation 1...8, when present.
    public var orientation: UInt8?
    /// Oriented pixel size (width and height swap for 5...8).
    public var pixelWidth: UInt32?
    public var pixelHeight: UInt32?
    /// The bytes were a RAW container (not a JPEG).
    public var isRaw: Bool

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

/// A `PC_*` status and the core's static English message for it.
public struct ImageCoreError: Error, Equatable, CustomStringConvertible, LocalizedError {
    public var status: Int32
    public var message: String
    public var description: String { "image-core status \(status): \(message)" }
    public var errorDescription: String? { description }
}

public enum ImageCore {
    /// Bumped whenever preview or render bytes can change; fold it into cache
    /// versions and edit fingerprints so stale artefacts regenerate.
    public static var renderVersion: UInt32 { pc_render_version() }

    /// Probe a JPEG or a RAW's embedded JPEG.
    public static func probe(_ bytes: Data) throws -> Probe {
        var out = PcProbe()
        let status = bytes.withUnsafeBytes { raw in
            pc_probe(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out)
        }
        try check(status)
        return Probe(width: out.width,
                     height: out.height,
                     orientedWidth: out.oriented_width,
                     orientedHeight: out.oriented_height,
                     orientation: out.orientation,
                     hasICC: out.has_icc != 0,
                     isRaw: out.is_raw != 0)
    }

    /// Remote-cull preview: oriented, sRGB, long edge <= `maxEdge`, never upscaled.
    public static func preview(_ bytes: Data, maxEdge: UInt32) throws -> Data {
        var out = PcBuf()
        let status = bytes.withUnsafeBytes { raw in
            pc_preview(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, maxEdge, &out)
        }
        try check(status)
        return take(&out)
    }

    /// Portable EXIF summary as the core's compact JSON (stable key order,
    /// absent fields omitted). JPEG and the TIFF-based RAW containers (plus
    /// RAF) are supported; a CR3 gives an empty summary.
    public static func exifJSON(_ bytes: Data) throws -> Data {
        var out = PcBuf()
        let status = bytes.withUnsafeBytes { raw in
            pc_exif_json(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out)
        }
        try check(status)
        return take(&out)
    }

    /// The portable EXIF summary, decoded from `exifJSON`.
    public static func exif(_ bytes: Data) throws -> ImageCoreExif {
        try JSONDecoder().decode(ImageCoreExif.self, from: try exifJSON(bytes))
    }

    /// Full-resolution edited export of a JPEG at the core's export quality.
    public static func render(_ bytes: Data, edit: Edit) throws -> Data {
        var cEdit = edit.pcEdit
        var out = PcBuf()
        let status = bytes.withUnsafeBytes { raw in
            pc_render(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &cEdit, &out)
        }
        try check(status)
        return take(&out)
    }

    /// The same edit geometry on already-decoded, already-oriented RGBA8 pixels
    /// (the Mac editor's display-resolution preview). `stride` is bytes per row.
    public static func renderRGBA(_ pixels: Data, width: UInt32, height: UInt32,
                                  stride: Int, edit: Edit) throws -> RenderedPixels {
        // The core trusts `stride * height` as the readable length, so the
        // buffer must really be that long (checked without integer overflow).
        let (rowBytes, rowOverflow) = Int(width).multipliedReportingOverflow(by: 4)
        let (totalBytes, totalOverflow) = stride.multipliedReportingOverflow(by: Int(height))
        guard width > 0, height > 0, !rowOverflow, !totalOverflow,
              stride >= rowBytes, pixels.count >= totalBytes else {
            throw ImageCoreError(status: Int32(PC_INVALID_ARGUMENT), message: statusMessage(Int32(PC_INVALID_ARGUMENT)))
        }
        var cEdit = edit.pcEdit
        var out = PcBuf()
        var outWidth: UInt32 = 0
        var outHeight: UInt32 = 0
        let status = pixels.withUnsafeBytes { raw in
            pc_render_rgba(raw.bindMemory(to: UInt8.self).baseAddress, width, height, stride,
                           &cEdit, &out, &outWidth, &outHeight)
        }
        try check(status)
        return RenderedPixels(data: take(&out), width: outWidth, height: outHeight)
    }

    /// Scale that keeps a `width` x `height` canvas covered when rotated by
    /// `degrees`. Single-sourced with the editor overlay and the exporter.
    public static func coverScale(_ width: Double, _ height: Double, _ degrees: Double) -> Double {
        pc_cover_scale(width, height, degrees)
    }

    /// Normalised crop -> integer pixel rect {x, y, w, h}, with
    /// `ImagePipeline.crop`'s rounding.
    public static func cropRect(width: UInt32, height: UInt32, x: Double, y: Double,
                                w: Double, h: Double) throws -> (x: UInt32, y: UInt32, w: UInt32, h: UInt32) {
        var rect = [UInt32](repeating: 0, count: 4)
        let status = pc_crop_rect(width, height, x, y, w, h, &rect)
        try check(status)
        return (rect[0], rect[1], rect[2], rect[3])
    }

    /// The core's static English message for a status code.
    public static func statusMessage(_ status: Int32) -> String {
        String(cString: pc_status_message(status))
    }

    private static func check(_ status: Int32) throws {
        if status != PC_OK {
            throw ImageCoreError(status: status, message: statusMessage(status))
        }
    }

    /// Transfer ownership of a core-allocated buffer into a zero-copy `Data`
    /// whose custom deallocator releases it via `pc_free`.
    private static func take(_ buffer: inout PcBuf) -> Data {
        let ptr = buffer.ptr
        let len = buffer.len
        buffer = PcBuf(ptr: nil, len: 0)
        guard let ptr, len > 0 else {
            if ptr != nil { pc_free(PcBuf(ptr: ptr, len: len)) }
            return Data()
        }
        return Data(bytesNoCopy: ptr, count: len, deallocator: .custom { raw, size in
            pc_free(PcBuf(ptr: raw.assumingMemoryBound(to: UInt8.self), len: size))
        })
    }
}

private extension Edit {
    var pcEdit: PcEdit {
        var c = PcEdit()
        c.quarter_turns = quarterTurns
        c.tilt_degrees = tiltDegrees
        if let crop {
            c.has_crop = 1
            c.crop_x = crop.x
            c.crop_y = crop.y
            c.crop_w = crop.w
            c.crop_h = crop.h
        }
        return c
    }
}
