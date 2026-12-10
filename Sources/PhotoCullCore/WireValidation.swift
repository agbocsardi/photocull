import Foundation

// WireValidation.swift — the rules every API request is checked against before
// it can name a file (docs/ARCHITECTURE.md §3.1, §3.2).
//
// Two families live here:
//   • the wire contract's size limits, which the routes and the upload receiver
//     accept and report, and
//   • the checks that turn request input into path components and file bytes:
//     a plain single component on UTF-8 bytes (no separators, no NUL, no ASCII
//     control bytes, no leading dot), a session folder name (`YYYY-MM-DD` or
//     `undated`), an acceptable server origin, and a structurally valid preview
//     JPEG.
//
// Everything is checked on UTF-8 bytes, never on `String` equality, so Linux
// hosts never treat two canonically equivalent spellings as one name.

public enum WireValidation {
    /// Largest original accepted (a RAW is typically 20–100 MB).
    public static let maxFileBytes: Int64 = 1 << 30
    /// Largest uploaded preview.
    public static let maxPreviewBytes = 16 << 20
    /// Largest manifest body.
    public static let maxManifestBytes = 8 << 20

    // MARK: - Origins

    /// An HTTPS origin, or an explicit loopback HTTP address in DEV. Reject
    /// pairing links and credentials in the URL (which is stored in preferences).
    public static func serverOrigin(_ value: String, mode: LibraryMode) -> URL? {
        guard mode != .fixture, var url = URLComponents(string: value), let host = url.host, !host.isEmpty,
              let scheme = url.scheme?.lowercased(),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/",
              url.port.map({ (1...65535).contains($0) }) ?? true,
              scheme == "https" || (mode == .dev && scheme == "http"
                  && ["127.0.0.1", "::1", "[::1]"].contains(host)) else { return nil }
        url.scheme = scheme
        url.path = ""
        return url.url
    }

    // MARK: - Names

    /// A session folder name as Ingest creates it: `YYYY-MM-DD` or `undated`.
    public static func validDate(_ date: String) -> Bool {
        if date == "undated" { return true }
        let bytes = Array(date.utf8)
        guard bytes.count == 10 else { return false }
        for (index, byte) in bytes.enumerated() {
            if index == 4 || index == 7 {
                guard byte == UInt8(ascii: "-") else { return false }
            } else {
                guard (48...57).contains(byte) else { return false }
            }
        }
        return true
    }

    /// Plain single path component on UTF-8 bytes: no separators, no NUL, no
    /// ASCII control bytes, no leading dot, <= 255 UTF-8 bytes.
    public static func plainComponent(_ value: String) -> Bool {
        (try? PreviewStore.validate(value, name: "name")) != nil
            && value.utf8.count <= 255
            && !value.utf8.contains(where: { $0 < 0x20 || $0 == 0x7f })
    }

    // MARK: - Preview bytes

    /// Cheap structural JPEG validation without an image library: starts with
    /// SOI (`FF D8`), ends with EOI (`FF D9`), valid marker framing, a SOF
    /// marker with dimensions in `1...maxPixel`, and at least one framed SOS
    /// (`FF DA`) followed by non-empty entropy-coded scan data before EOI.
    public static func isValidPreviewJPEG(_ data: Data, maxPixel: Int = PreviewStore.maxPixel) -> Bool {
        let count = data.count
        guard count >= 4 else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard bytes[0] == 0xFF, bytes[1] == 0xD8,
                  bytes[count - 2] == 0xFF, bytes[count - 1] == 0xD9 else {
                return false
            }
            var i = 2
            var foundSOF = false
            var foundSOS = false
            var hasScanData = false
            while i < count {
                guard bytes[i] == 0xFF else { return false }
                while i < count && bytes[i] == 0xFF { i += 1 }
                guard i < count else { return false }
                let marker = bytes[i]
                i += 1
                if marker == 0x00 || marker == 0xD8 { return false }
                if marker == 0xD9 {
                    return foundSOF && foundSOS && hasScanData && i == count
                }
                if marker == 0x01 || (0xD0...0xD7).contains(marker) {
                    continue
                }
                guard i + 2 <= count else { return false }
                let segLen = (Int(bytes[i]) << 8) | Int(bytes[i + 1])
                guard segLen >= 2, i + segLen <= count else { return false }
                if marker == 0xDA {
                    guard foundSOF, segLen >= 6 else { return false }
                    let components = Int(bytes[i + 2])
                    guard components >= 1, segLen == 6 + 2 * components else { return false }
                    i += segLen
                    foundSOS = true
                    var scanBytes = 0
                    while i < count {
                        if bytes[i] != 0xFF {
                            scanBytes += 1
                            i += 1
                            continue
                        }
                        let markerStart = i
                        while i < count && bytes[i] == 0xFF { i += 1 }
                        guard i < count else { return false }
                        let next = bytes[i]
                        if next == 0x00 {
                            scanBytes += 1
                            i += 1
                            continue
                        }
                        if (0xD0...0xD7).contains(next) {
                            i += 1
                            continue
                        }
                        i = markerStart
                        break
                    }
                    guard scanBytes > 0 else { return false }
                    hasScanData = true
                    continue
                }
                if isSOFMarker(marker) {
                    guard segLen >= 8 else { return false }
                    let height = (Int(bytes[i + 3]) << 8) | Int(bytes[i + 4])
                    let width = (Int(bytes[i + 5]) << 8) | Int(bytes[i + 6])
                    let components = Int(bytes[i + 7])
                    guard components >= 1, segLen == 8 + 3 * components,
                          (1...maxPixel).contains(width),
                          (1...maxPixel).contains(height) else {
                        return false
                    }
                    foundSOF = true
                }
                i += segLen
            }
            return false
        }
    }

    private static func isSOFMarker(_ marker: UInt8) -> Bool {
        switch marker {
        case 0xC0...0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF:
            return true
        default:
            return false
        }
    }
}
