import Foundation

/// As on the host, crop coordinates refer to the oriented image after turns and tilt.
struct PhotoEdits: Codable, Equatable, Sendable {
    var rotation = 0
    var tilt: Double = 0
    var crop: CropRect?

    var isEmpty: Bool { self == PhotoEdits() }

    func changes(from base: Self) -> [SessionChange.Value] {
        var edits: [SessionChange.Value] = []
        if crop != base.crop { edits.append(.crop(crop)) }
        if tilt != base.tilt { edits.append(.tilt(tilt)) }
        if rotation != base.rotation { edits.append(.rotation(rotation)) }
        return edits
    }

    func turnedSize(_ source: CGSize) -> CGSize {
        rotation % 2 == 0 ? source : CGSize(width: source.height, height: source.width)
    }

    func coverScale(_ source: CGSize) -> CGFloat {
        let radians = tilt * .pi / 180
        return abs(cos(radians)) + abs(sin(radians)) * max(source.width / source.height, source.height / source.width)
    }
}

enum CropAspect: String, CaseIterable {
    case free = "Free", original = "Original", square = "1:1", fourThree = "4:3", threeTwo = "3:2", wide = "16:9"

    // A unit square in the overlay has the photo's own aspect on screen.
    func normalizedRatio(for size: CGSize) -> CGFloat? {
        let factor = size.height / size.width
        switch self {
        case .free: return nil
        case .original: return 1
        case .square: return factor
        case .fourThree: return 4 * factor / 3
        case .threeTwo: return 3 * factor / 2
        case .wide: return 16 * factor / 9
        }
    }
}

struct CropDraft {
    static let full = CGRect(x: 0, y: 0, width: 1, height: 1)
    private static let minimum = 0.02
    var region: CGRect
    var aspect = CropAspect.free
    var tilt: Double
    var rotation: Int

    init(_ edits: PhotoEdits) {
        region = edits.crop.map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) } ?? Self.full
        tilt = edits.tilt
        rotation = edits.rotation
    }

    var edits: PhotoEdits {
        let box = Self.clamp(region)
        let full = box.width >= 0.995 && box.height >= 0.995
        let crop = full ? nil : CropRect(x: box.minX, y: box.minY, w: box.width, h: box.height)
        return PhotoEdits(rotation: rotation, tilt: min(45, max(-45, (tilt * 4).rounded() / 4)), crop: crop)
    }

    mutating func turn(_ direction: Int, source: CGSize) {
        rotation = (rotation + direction + 4) % 4
        constrain(aspect, size: edits.turnedSize(source))
    }

    mutating func constrain(_ preset: CropAspect, size: CGSize) {
        aspect = preset
        guard let ratio = aspect.normalizedRatio(for: size) else { return }
        let dimensions = Self.locked(width: region.width, ratio: ratio)
        region = Self.clamp(CGRect(x: region.midX - dimensions.width / 2, y: region.midY - dimensions.height / 2,
                                   width: dimensions.width, height: dimensions.height))
    }

    private static func locked(width: CGFloat, ratio: CGFloat) -> CGSize {
        let w = min(1, ratio, max(width, minimum, minimum * ratio))
        return CGSize(width: max(minimum, w), height: max(minimum, w / ratio))
    }

    private static func clamp(_ rect: CGRect) -> CGRect {
        let width = min(1, max(minimum, rect.width)), height = min(1, max(minimum, rect.height))
        return CGRect(x: min(1 - width, max(0, rect.minX)), y: min(1 - height, max(0, rect.minY)),
                      width: width, height: height)
    }

    /// The eight grips and the move area share one gesture. Pick the closest
    /// edge at the start so the crop remains movable even when very small.
    mutating func drag(from start: CGRect, point: CGPoint, delta: CGSize, size: CGSize) {
        let rect = start.applying(.init(scaleX: size.width, y: size.height))
        func edge(_ p: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            let reach = min(22, (high - low) * 0.3)
            if p < low + reach { return -1 }
            if p > high - reach { return 1 }
            return 0
        }
        guard rect.insetBy(dx: -24, dy: -24).contains(point) else { return }
        let x = edge(point.x, rect.minX, rect.maxX), y = edge(point.y, rect.minY, rect.maxY)
        let dx = delta.width / size.width, dy = delta.height / size.height
        if x == 0 && y == 0 {
            region = Self.clamp(start.offsetBy(dx: dx, dy: dy))
            return
        }
        var w = start.width + x * dx, h = start.height + y * dy
        if let ratio = aspect.normalizedRatio(for: size) {
            let byHeight = x == 0 || (y != 0 && abs(delta.height) > abs(delta.width))
            let locked = Self.locked(width: byHeight ? h * ratio : w, ratio: ratio)
            w = locked.width
            h = locked.height
        }
        w = min(1, max(Self.minimum, w))
        h = min(1, max(Self.minimum, h))
        region = Self.clamp(CGRect(x: start.minX + (start.width - w) * (1 - x) / 2,
                                   y: start.minY + (start.height - h) * (1 - y) / 2,
                                   width: w, height: h))
    }
}
