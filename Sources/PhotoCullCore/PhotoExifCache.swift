import Foundation
import PhotoCullImage

// PhotoExifCache.swift — the lazy `photos.exif_json` fill
// (docs/ARCHITECTURE.md §3.1).
//
// The HTTP API derives a photo's EXIF summary the first time it serves that
// stem's preview, from the same source bytes the preview renders (the complete
// JPG, or the RAW whose embedded JPEG stands in for it), and caches it on the
// photo row. Only the portable image-core reader is used, so a Linux host fills
// the same summary a Mac would, without ImageIO.
//
// Derived data throughout: an unreadable source or a decode failure leaves the
// column NULL (the API omits `exif` and the next preview retries), and a source
// that changes drops the cache the same way every other derived artefact does
// (`InboxReconcile`).

public enum PhotoExifCache {
    /// The `image-core` EXIF summary of `bytes`, encoded with the same snake_case
    /// keys the API's `exif` object uses, or nil when the bytes cannot be read
    /// as an image.
    public static func json(for bytes: Data) -> String? {
        guard let summary = try? ImageCore.exif(bytes),
              let json = try? JSONEncoder().encode(summary) else { return nil }
        return String(decoding: json, as: UTF8.self)
    }

    /// The summary of the file at `url`, or nil. The caller has already checked
    /// that this is the source its preview was rendered from.
    public static func json(fileAt url: URL) -> String? {
        guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return json(for: bytes)
    }
}
