#if canImport(ImageIO)
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// ImagePipeline.swift — decode, downsample, orient, crop, encode.
// ImageIO-backed: macOS only. A host without it serves cached previews only.

public enum ImagePipeline {
    /// Decode `url` downsampled so the longest edge is <= `maxPixel`,
    /// with EXIF orientation already applied.
    public static func load(url: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Return only an embedded thumbnail; never synthesize one from full pixels.
    public static func embeddedThumbnail(url: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: false,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Fast thumbnail (ImageIO thumbnail path, orientation applied).
    public static func thumbnail(url: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Pixel size of the file with EXIF orientation applied.
    public static func orientedPixelSize(url: URL) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        guard let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        if (5...8).contains(orientation) {
            return (width: h, height: w)
        }
        return (width: w, height: h)
    }

    /// Crop an already orientation-corrected image using a normalized rect.
    public static func crop(_ image: CGImage, to rect: CropRect) -> CGImage? {
        if rect.isFullFrame { return image }
        // Clamp the normalized rect into the frame.
        let x = min(max(rect.x, 0), 1)
        let y = min(max(rect.y, 0), 1)
        let w = min(max(rect.w, 0), 1 - x)
        let h = min(max(rect.h, 0), 1 - y)
        if w <= 0 || h <= 0 { return nil }
        let pw = CGFloat(image.width)
        let ph = CGFloat(image.height)
        // CGImage cropping uses top-left origin pixel space, same as the
        // oriented display space, so the conversion is a direct scale.
        var px = Int((x * pw).rounded(.down))
        var py = Int((y * ph).rounded(.down))
        var pwid = Int((w * pw).rounded())
        var phei = Int((h * ph).rounded())
        px = min(max(px, 0), image.width - 1)
        py = min(max(py, 0), image.height - 1)
        pwid = min(max(pwid, 1), image.width - px)
        phei = min(max(phei, 1), image.height - py)
        return image.cropping(to: CGRect(x: px, y: py, width: pwid, height: phei))
    }

    /// Decode `data` downsampled so the longest edge is <= `maxPixel`,
    /// with EXIF orientation already applied (never touches the filesystem).
    public static func load(data: Data, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Encode a CGImage as JPEG bytes in memory (never touches the filesystem).
    public static func encodeJPEG(_ image: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw pipelineError("could not create JPEG data destination") }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw pipelineError("could not finalize JPEG data")
        }
        return data as Data
    }

    /// True when `data` can be decoded by ImageIO via the same path as `load`.
    public static func canDecode(data: Data) -> Bool {
        load(data: data, maxPixel: 64) != nil
    }

    /// Write a CGImage as JPEG. `metadata` is the property dictionary to write
    /// beside the pixels (`preservedMetadata`); nil writes none.
    public static func writeJPEG(_ image: CGImage, to url: URL, quality: Double,
                                 metadata: [CFString: Any]? = nil) throws {
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw pipelineError("could not create JPEG destination at \(url.path)") }
        var opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let metadata { opts.merge(metadata) { _, new in new } }
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw pipelineError("could not finalize JPEG at \(url.path)")
        }
    }

    /// The original's EXIF / TIFF / GPS / IPTC properties, ready to write into
    /// a re-encoded JPEG of `pixelWidth` × `pixelHeight`. The rendered pixels
    /// are already upright and cropped, so every orientation tag is normalised
    /// to 1 and the EXIF pixel dimensions describe the render. Reads only the
    /// source's properties; the image data is not decoded.
    public static func preservedMetadata(url: URL, pixelWidth: Int, pixelHeight: Int) -> [CFString: Any]? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        else { return nil }
        var out: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            var copy = tiff
            copy[kCGImagePropertyTIFFOrientation] = 1
            out[kCGImagePropertyTIFFDictionary] = copy
        }
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            var copy = exif
            // Orientation is a top-level/TIFF key, not an EXIF-dictionary one:
            // setting it here would be silently ignored.
            copy[kCGImagePropertyExifPixelXDimension] = pixelWidth
            copy[kCGImagePropertyExifPixelYDimension] = pixelHeight
            out[kCGImagePropertyExifDictionary] = copy
        }
        if let aux = props[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] {
            out[kCGImagePropertyExifAuxDictionary] = aux
        }
        if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] {
            out[kCGImagePropertyGPSDictionary] = gps
        }
        if let iptc = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
            out[kCGImagePropertyIPTCDictionary] = iptc
        }
        return out
    }

    /// Quality of every edited export: Finalize's `.applyCrop` dump output and
    /// the Immich render of an edited keeper (`ImmichEdits`). One constant, so
    /// "byte-identical to Finalize's export" holds by construction.
    public static let exportQuality = 0.9

    /// Read `src`, apply `quarterTurns` then `tilt` then `crop` (whichever are
    /// set), write JPEG to `dst`. When nothing is set, copies the file bytes
    /// unchanged. This is the single edit pipeline the preview also renders,
    /// so what you see while culling is what gets exported.
    ///
    /// `requireMetadata` turns an unreadable source's property dictionary into a
    /// failure instead of writing a metadata-less re-encode. Finalize's archive
    /// copy sets it: that JPEG stands in for the original, so losing the capture
    /// date, camera and GPS is a render failure, not a silent downgrade (review
    /// L3). Dump and Immich exports keep the permissive behaviour.
    public static func export(src: URL, crop: CropRect?, to dst: URL, quality: Double,
                              tilt: Double = 0, quarterTurns: Int = 0,
                              requireMetadata: Bool = false) throws {
        let edited = (crop?.isFullFrame == false) || tilt != 0 || quarterTurns != 0
        guard edited else {
            try FileManager.default.copyItem(at: src, to: dst)
            return
        }
        guard let size = orientedPixelSize(url: src) else {
            throw pipelineError("could not read dimensions of \(src.path)")
        }
        let maxPixel = max(size.width, size.height)
        guard var image = load(url: src, maxPixel: maxPixel) else {
            throw pipelineError("could not decode \(src.path)")
        }
        image = rotateQuarter(image, turns: quarterTurns)
        image = rotateToFill(image, degrees: tilt)
        if let crop, !crop.isFullFrame {
            guard let cropped = ImagePipeline.crop(image, to: crop) else {
                throw pipelineError("invalid crop rect \(crop)")
            }
            image = cropped
        }
        // The edit is a copy of the photo, not a new one: capture date, camera,
        // lens and GPS travel with the re-encoded pixels (Finalize archives
        // this JPEG in place of the original, docs/CORE-SPEC.md §7).
        let metadata = preservedMetadata(url: src, pixelWidth: image.width, pixelHeight: image.height)
        if requireMetadata, metadata == nil {
            throw pipelineError("could not read the metadata of \(src.path)")
        }
        try writeJPEG(image, to: dst, quality: quality, metadata: metadata)
    }

    /// Rotate `image` by quarter turns (1 = 90° clockwise on screen).
    /// Reuses the EXIF orientation machinery: rotating an upright image 90°
    /// CW on screen is the same pixel rearrangement as applying EXIF 6, etc.
    public static func rotateQuarter(_ image: CGImage, turns: Int) -> CGImage {
        switch ((turns % 4) + 4) % 4 {
        case 1: return applyOrientation(image, orientation: 6)
        case 2: return applyOrientation(image, orientation: 3)
        case 3: return applyOrientation(image, orientation: 8)
        default: return image
        }
    }

    /// The scale factor that keeps a `width` × `height` canvas covered when
    /// its content is rotated by `degrees` about the center. Shared by the
    /// CPU `rotateToFill` and the GPU live-tilt preview, so both paths render
    /// the exact same normalized geometry.
    public static func coverScale(width: Double, height: Double, degrees: Double) -> Double {
        let theta = degrees * .pi / 180
        let w = width, h = height
        let c = abs(cos(theta)), s = abs(sin(theta))
        return max((w * c + h * s) / w, (w * s + h * c) / h)
    }

    /// Rotate `image` by `degrees` (positive = clockwise on screen), scaling
    /// it up just enough that the same-sized canvas stays covered, so there
    /// are no empty corners to crop around. Bounded to a hair under 45° by
    /// the caller; extreme angles zoom in hard by construction.
    public static func rotateToFill(_ image: CGImage, degrees: Double) -> CGImage {
        let theta = CGFloat(degrees) * .pi / 180
        guard abs(theta) > 0.0005 else { return image }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let scale = CGFloat(coverScale(width: Double(w), height: Double(h), degrees: degrees))
        guard let cs = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: image.width, height: image.height,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }
        // CGContext space is y-up while the display is y-down, so a clockwise
        // screen rotation is a negative angle in context space.
        ctx.translateBy(x: w / 2, y: h / 2)
        ctx.rotate(by: -theta)
        ctx.scaleBy(x: scale, y: scale)
        ctx.draw(image, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    /// Rotate/flip `image` according to EXIF orientation 1...8.
    public static func applyOrientation(_ image: CGImage, orientation: Int) -> CGImage {
        guard (2...8).contains(orientation) else { return image }
        let w = image.width
        let h = image.height
        let swapped = (5...8).contains(orientation)
        let outW = swapped ? h : w
        let outH = swapped ? w : h

        // CGContext space has a bottom-left origin, so the flips/rotations
        // below are expressed in that space (verified against EXIF matrices).
        var t = CGAffineTransform.identity
        switch orientation {
        case 2: // flip horizontal
            t = CGAffineTransform(translationX: CGFloat(w), y: 0).scaledBy(x: -1, y: 1)
        case 3: // rotate 180
            t = CGAffineTransform(translationX: CGFloat(w), y: CGFloat(h)).rotated(by: .pi)
        case 4: // flip vertical
            t = CGAffineTransform(translationX: 0, y: CGFloat(h)).scaledBy(x: 1, y: -1)
        case 5: // transpose: display (x, y) -> (y, x)
            t = CGAffineTransform(translationX: CGFloat(h), y: CGFloat(w))
                .rotated(by: .pi / 2).scaledBy(x: -1, y: 1)
        case 6: // rotate 90 CW: display (x, y) -> (H - y, x)
            t = CGAffineTransform(translationX: 0, y: CGFloat(w)).rotated(by: -.pi / 2)
        case 7: // transverse: display (x, y) -> (H - y, W - x)
            t = CGAffineTransform.identity.rotated(by: -.pi / 2).scaledBy(x: -1, y: 1)
        case 8: // rotate 90 CCW: display (x, y) -> (y, W - x)
            t = CGAffineTransform(translationX: CGFloat(h), y: 0).rotated(by: .pi / 2)
        default:
            return image
        }

        guard let cs = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) else { return image }
        guard let ctx = CGContext(data: nil, width: outW, height: outH,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }
        ctx.concatenate(t)
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
        return ctx.makeImage() ?? image
    }

    static func pipelineError(_ msg: String) -> NSError {
        NSError(domain: "PhotoCullCore.ImagePipeline", code: 1,
                userInfo: [NSLocalizedDescriptionKey: msg])
    }
}

/// Thread-safe LRU cache for decoded images, keyed by (path, maxPixel).
/// Bounded by both an entry cap and an approximate byte budget (decoded RGBA
/// ≈ width·height·4), whichever trips first — a 16-entry cap alone would let
/// 4096px photos pin ~1 GB.
public final class ImageCache: @unchecked Sendable {
    private let capacity: Int
    private let byteBudget: Int
    private var lock = NSLock()
    /// Oldest first.
    private var order: [String] = []
    private var images: [String: CGImage] = [:]
    private var totalBytes = 0

    public init(capacity: Int, byteBudget: Int = .max) {
        self.capacity = max(0, capacity)
        self.byteBudget = max(0, byteBudget)
    }

    private func approxBytes(_ image: CGImage) -> Int {
        image.width * image.height * 4
    }

    public func image(for key: String) -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        guard let img = images[key] else { return nil }
        // Touch: move to the most-recently-used end.
        order.removeAll { $0 == key }
        order.append(key)
        return img
    }

    public func store(_ image: CGImage, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        guard capacity > 0 else { return }
        if let old = images[key] { totalBytes -= approxBytes(old) }
        images[key] = image
        order.removeAll { $0 == key }
        order.append(key)
        totalBytes += approxBytes(image)
        // Evict oldest-first while over either limit, but never evict the
        // entry just stored: callers store then immediately read back, so
        // dropping it would pin a decode loop.
        while order.count > capacity || totalBytes > byteBudget {
            guard order.count > 1, let evictedImage = images.removeValue(forKey: order.removeFirst())
            else { break }
            totalBytes -= approxBytes(evictedImage)
        }
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        images.removeAll()
        order.removeAll()
        totalBytes = 0
    }

    /// Cache key helper: "<path>|<maxPixel>".
    public static func key(url: URL, maxPixel: Int) -> String { "\(url.path)|\(maxPixel)" }
}

#endif
