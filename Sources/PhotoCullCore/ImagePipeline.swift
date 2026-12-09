import Foundation
import PhotoCullImage

// ImagePipeline.swift — the edited export and the shared geometry.
//
// This part is portable (docs/IMAGE-PIPELINE.md §7c): Finalize's `.applyCrop`
// dump output and the Immich render of an edited keeper (Mac-made, or synced
// to the server) all call image-core, so every host writes the same bytes at the
// same quality (q95, docs §8). The ImageIO display helpers below stay on macOS.

public enum ImagePipeline {
    /// At most three full-resolution image-core decodes at once (~100–150 MB
    /// each), shared by edited exports and phone previews so a Finalize
    /// running beside a previewing phone cannot exhaust a small host.
    static let renderSlots = DispatchSemaphore(value: 3)

    /// Read `src`, apply `quarterTurns`, then `tilt`, then `crop` (whichever are
    /// set), and write the core's JPEG to `dst`. When nothing is set, the file
    /// bytes are copied unchanged. This is the single edit pipeline the editor
    /// preview also renders, so what you see while culling is what gets exported.
    ///
    /// `requireMetadata` turns an unpreservable source EXIF into a failure
    /// instead of writing a metadata-less re-encode: if the source JPEG carried
    /// an EXIF segment and `image-core` had to drop it whole, throw. Finalize's
    /// archive copy sets it because that JPEG replaces the original in the
    /// archive; dump and Immich exports keep the permissive behaviour.
    public static func export(src: URL, crop: CropRect?, to dst: URL,
                              tilt: Double = 0, quarterTurns: Int = 0,
                              requireMetadata: Bool = false) throws {
        let edited = (crop?.isFullFrame == false) || tilt != 0 || quarterTurns != 0
        guard edited else {
            try FileManager.default.copyItem(at: src, to: dst)
            return
        }
        // Bytes in, bytes out: Finalize verifies the source's identity before
        // and after this call, so the path read is the one it already resolved.
        let source = try Data(contentsOf: src)
        let turns = ((quarterTurns % 4) + 4) % 4
        let edit = Edit(quarterTurns: Int32(turns), tiltDegrees: tilt,
                        crop: crop.flatMap {
                            $0.isFullFrame ? nil : Edit.Crop(x: $0.x, y: $0.y, w: $0.w, h: $0.h)
                        })
        let rendered: Data
        do {
            renderSlots.wait()
            defer { renderSlots.signal() }
            rendered = try ImageCore.render(source, edit: edit)
        } catch {
            // The core's own error rides along as the underlying error, so a
            // caller can tell an input the core refused (`isInputDecided`) from
            // a failure of the source read or the destination write.
            throw pipelineError("could not render \(src.path): \(error)", underlying: error)
        }
        if requireMetadata, hasExifAPP1(source), !hasExifAPP1(rendered) {
            throw pipelineError("could not preserve EXIF metadata of \(src.path)")
        }
        // Durable atomic write: temp file + fsync + rename + dir fsync in the
        // destination folder so a symlink at `dst` is replaced and edited bytes
        // are durable before Finalize trashes the original.
        let parent = try FinalizeDirectory(dst.deletingLastPathComponent())
        try parent.writeAtomic(dst.lastPathComponent, data: rendered, mode: 0o644, durable: true)
    }

    /// True when a JPEG stream carries an APP1 Exif segment (`FF E1` with the
    /// `"Exif\0\0"` header) before SOS/EOI.
    static func hasExifAPP1(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            guard count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return false }
            var i = 2
            while i < count {
                guard bytes[i] == 0xFF else { return false }
                while i < count && bytes[i] == 0xFF { i += 1 }
                guard i < count else { return false }
                let marker = bytes[i]
                i += 1
                if marker == 0xD9 || marker == 0xDA { return false }
                if marker == 0x01 || (marker >= 0xD0 && marker <= 0xD8) { continue }
                guard i + 2 <= count else { return false }
                let segLen = (Int(bytes[i]) << 8) | Int(bytes[i + 1])
                guard segLen >= 2, i + segLen <= count else { return false }
                if marker == 0xE1 && segLen >= 8 {
                    let p = i + 2
                    if bytes[p] == 0x45 && bytes[p + 1] == 0x78 && bytes[p + 2] == 0x69
                        && bytes[p + 3] == 0x66 && bytes[p + 4] == 0x00 && bytes[p + 5] == 0x00 {
                        return true
                    }
                }
                i += segLen
            }
            return false
        }
    }

    /// The scale factor that keeps a `width` × `height` canvas covered when
    /// its content is rotated by `degrees` about the center. Single-sourced
    /// with the core, so the GPU live-tilt view, the editor overlay and the
    /// exporter render the exact same normalized geometry.
    public static func coverScale(width: Double, height: Double, degrees: Double) -> Double {
        ImageCore.coverScale(width, height, degrees)
    }

    /// A pipeline failure with a caller-readable message (ImageCoreError is not
    /// a LocalizedError, and Finalize surfaces `localizedDescription`).
    static func pipelineError(_ msg: String, underlying: Error? = nil) -> NSError {
        var info: [String: Any] = [NSLocalizedDescriptionKey: msg]
        if let underlying { info[NSUnderlyingErrorKey] = underlying }
        return NSError(domain: "PhotoCullCore.ImagePipeline", code: 1, userInfo: info)
    }

    /// Whether an `export` failure is decided by the input: image-core refused
    /// these bytes or this edit, so the same call fails the same way every time
    /// and there is nothing to wait for. Every other failure — reading the
    /// source, creating or writing the destination — belongs to the disk and
    /// may clear up on its own.
    ///
    /// This is the distinction the Immich uploader's render fallback turns on
    /// (docs/ARCHITECTURE.md §5): a JPG-only keeper whose edit can never render
    /// goes up as its archived original, while a render that failed on the way
    /// to disk takes the queue's ordinary retry path.
    public static func isInputDecided(_ error: Error) -> Bool {
        var current: Error? = error
        for _ in 0..<8 {
            guard let error = current else { return false }
            if error is ImageCoreError { return true }
            current = (error as NSError).userInfo[NSUnderlyingErrorKey] as? Error
        }
        return false
    }
}

#if canImport(ImageIO)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Display and inspection helpers: the Mac's interactive path only. A host
// without ImageIO serves cached previews and renders edits through the core.

extension ImagePipeline {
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

    /// Write a CGImage as JPEG.
    public static func writeJPEG(_ image: CGImage, to url: URL, quality: Double) throws {
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw pipelineError("could not create JPEG destination at \(url.path)") }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw pipelineError("could not finalize JPEG at \(url.path)")
        }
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

    /// Cache key helper: "<path>|<maxPixel>" plus file revision (inode, size,
    /// mtime) when the file exists on disk so reusing an inbox path after
    /// Finalize/Ingest never serves stale pixels from the previous capture.
    public static func key(url: URL, maxPixel: Int) -> String {
        var st = stat()
        if lstat(url.path, &st) == 0 {
            #if canImport(Darwin)
            let sec = st.st_mtimespec.tv_sec
            let nsec = st.st_mtimespec.tv_nsec
            #else
            let sec = st.st_mtim.tv_sec
            let nsec = st.st_mtim.tv_nsec
            #endif
            return "\(url.path)|\(maxPixel)|\(st.st_ino):\(st.st_size):\(sec).\(nsec)"
        }
        return "\(url.path)|\(maxPixel)"
    }
}

#endif
