import Photos
import PhotosUI
import UIKit

struct Album: Identifiable {
    let id: String
    let name: String
    let editable: Bool
}

final class LibraryChanges: NSObject, PHPhotoLibraryChangeObserver {
    var refresh: (() -> Void)?
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { self.refresh?() }
    }
}

enum Photos {
    static var access: PHAuthorizationStatus { PHPhotoLibrary.authorizationStatus(for: .readWrite) }
    static var readable: Bool { access == .limited || access == .authorized }

    @MainActor static func chooseMore() {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        guard var controller = scene?.keyWindow?.rootViewController else { return }
        while let next = controller.presentedViewController { controller = next }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: controller)
    }

    static func inventory() async -> ([Frame], [Album]) {
        await Task.detached(priority: .userInitiated) {
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(with: .image, options: options)
            var frames: [Frame] = []
            frames.reserveCapacity(result.count)
            result.enumerateObjects { asset, _, _ in
                var kinds: Set<Kind> = []
                let types = asset.mediaSubtypes
                if types.contains(.photoScreenshot) { kinds.insert(.screenshot) }
                if types.contains(.photoLive) { kinds.insert(.live) }
                if types.contains(.photoPanorama) { kinds.insert(.panorama) }
                if types.contains(.photoDepthEffect) { kinds.insert(.depth) }
                if types.contains(.photoHDR) { kinds.insert(.hdr) }
                if let date = asset.creationDate, let previous = frames.last?.date,
                   previous.timeIntervalSince(date) <= 5 {
                    frames[frames.count - 1].kinds.insert(.fast)
                    kinds.insert(.fast)
                }
                frames.append(Frame(id: asset.localIdentifier, date: asset.creationDate,
                                    width: asset.pixelWidth, height: asset.pixelHeight,
                                    favorite: asset.isFavorite, located: asset.location != nil, kinds: kinds))
            }
            var albums: [Album] = []
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
                .enumerateObjects { collection, _, _ in
                    if let title = collection.localizedTitle {
                        albums.append(Album(id: collection.localIdentifier, name: title, editable: collection.canPerform(.addContent)))
                    }
                }
            return (frames, albums.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
        }.value
    }

    static func members(of id: String) async -> Set<String> {
        await Task.detached(priority: .userInitiated) {
            guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil)
                .firstObject else { return Set<String>() }
            var members: Set<String> = []
            PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in
                members.insert(asset.localIdentifier)
            }
            return members
        }.value
    }

    static func add(_ ids: Set<String>, to album: Album?, newName: String) async throws {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil)
        guard !ids.isEmpty, assets.count == ids.count else {
            throw CullError.message("Some photos are no longer available. Review your selection again.")
        }
        if let album {
            guard let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [album.id], options: nil)
                .firstObject, collection.canPerform(.addContent) else {
                throw CullError.message("This album is no longer available.")
            }
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCollectionChangeRequest(for: collection)?.addAssets(assets)
            }
        } else {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: newName).addAssets(assets)
            }
        }
    }

    static func delete(_ ids: Set<String>) async throws {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil)
        guard !ids.isEmpty, assets.count == ids.count else {
            throw CullError.message("Some photos are no longer available. Review your selection again.")
        }
        for index in 0..<assets.count {
            let asset = assets.object(at: index)
            guard !asset.isFavorite, !asset.representsBurst, asset.canPerform(.delete) else {
                throw CullError.message("Favorites, bursts and read-only photos are protected. Deselect them and try again.")
            }
        }
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
    }

    static func previewSize(width: Int, height: Int, edge: CGFloat) -> CGSize {
        let factor = min(1, edge / CGFloat(max(width, height, 1)))
        return CGSize(width: max(1, CGFloat(width) * factor), height: max(1, CGFloat(height) * factor))
    }

    // Only the explicit copy action writes pixels to Photos. The source asset,
    // including any RAW or Live Photo resources, is never replaced.
    static func saveCopy(of frame: Frame) async throws {
        guard frame.remote == nil, frame.sample == nil, !frame.edits.isEmpty else {
            throw CullError.message("Choose an edited Apple Photos image.")
        }
        let input = try await image(id: frame.id, edge: nil)
        let result = Preview.render(input, edits: frame.edits)
        guard let data = result.jpegData(compressionQuality: 0.96) else {
            throw CullError.message("Couldn’t render the edited photo.")
        }
        try Task.checkCancellation()
        try await PHPhotoLibrary.shared().performChanges {
            let creation = PHAssetCreationRequest.forAsset()
            creation.creationDate = frame.date
            creation.addResource(with: .photo, data: data, options: nil)
        }
    }

    static func image(id: String, edge: CGFloat?) async throws -> UIImage {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            throw CullError.message("This photo is no longer available.")
        }
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        if let edge {
            options.resizeMode = edge <= 400 ? .fast : .exact
        } else {
            options.resizeMode = .none
        }
        let target = edge.map { previewSize(width: asset.pixelWidth, height: asset.pixelHeight, edge: $0) }
            ?? PHImageManagerMaximumSize
        let stream = AsyncThrowingStream<UIImage, Error> { continuation in
            let manager = PHImageManager.default()
            let request = manager.requestImage(for: asset, targetSize: target,
                                               contentMode: .aspectFit, options: options) { image, info in
                if let error = info?[PHImageErrorKey] as? Error { continuation.finish(throwing: error) }
                else if let image { continuation.yield(image); continuation.finish() }
                else { continuation.finish() }
            }
            continuation.onTermination = { _ in manager.cancelImageRequest(request) }
        }
        for try await image in stream { return image }
        throw CullError.message("Couldn’t load this photo from Photos.")
    }
}

/// Thread-safe, bounded memory cache of display-ready previews and thumbnails with
/// in-flight request deduplication so prefetch work is reused seamlessly on step.
final class PreviewCache: @unchecked Sendable {
    static let shared = PreviewCache()

    private let fullSources = NSCache<NSString, UIImage>()
    private let fullDisplays = NSCache<NSString, UIImage>()
    private let thumbs = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var inFlightSources: [String: Task<UIImage, Error>] = [:]
    private var inFlightDisplays: [String: Task<UIImage, Never>] = [:]
    private var generation = 0

    init() {
        fullSources.countLimit = 20
        fullSources.totalCostLimit = 96 * 1024 * 1024
        fullDisplays.countLimit = 20
        fullDisplays.totalCostLimit = 96 * 1024 * 1024
        thumbs.countLimit = 240
        thumbs.totalCostLimit = 28 * 1024 * 1024
    }

    static func sourceKey(for frame: Frame, small: Bool) -> String {
        "\(small ? "t" : "f")|\(frame.id)|\(frame.remote?.preview ?? "")|\(frame.sample ?? -1)"
    }

    static func displayKey(for frame: Frame, small: Bool) -> String {
        let base = sourceKey(for: frame, small: small)
        if frame.edits.isEmpty { return base }
        let crop = frame.edits.crop.map {
            String(format: "%.5f,%.5f,%.5f,%.5f", $0.x, $0.y, $0.w, $0.h)
        } ?? "-"
        return "\(base)|r\(frame.edits.rotation)|t\(frame.edits.tilt)|c\(crop)"
    }

    private static func imageCost(_ image: UIImage) -> Int {
        if let cg = image.cgImage { return cg.bytesPerRow * cg.height }
        let px = Int(image.size.width * image.scale) * Int(image.size.height * image.scale)
        return max(1, px * 4)
    }

    func cachedSource(for frame: Frame, small: Bool) -> UIImage? {
        let key = Self.sourceKey(for: frame, small: small) as NSString
        return (small ? thumbs : fullSources).object(forKey: key)
    }

    func cachedDisplay(for frame: Frame, small: Bool) -> UIImage? {
        let key = Self.displayKey(for: frame, small: small) as NSString
        if small { return thumbs.object(forKey: key) }
        return fullDisplays.object(forKey: key)
    }

    func cachedPair(for frame: Frame) -> (source: UIImage, display: UIImage)? {
        guard let source = cachedSource(for: frame, small: false) else { return nil }
        if frame.edits.isEmpty { return (source, source) }
        guard let display = cachedDisplay(for: frame, small: false) else { return nil }
        return (source, display)
    }

    func storeSource(_ image: UIImage, for frame: Frame, small: Bool, generation expected: Int) {
        lock.lock()
        let valid = expected == generation
        lock.unlock()
        guard valid else { return }
        let key = Self.sourceKey(for: frame, small: small) as NSString
        let cost = Self.imageCost(image)
        if small {
            thumbs.setObject(image, forKey: key, cost: cost)
        } else {
            fullSources.setObject(image, forKey: key, cost: cost)
            if frame.edits.isEmpty {
                fullDisplays.setObject(image, forKey: key, cost: cost)
            }
        }
    }

    func storeDisplay(_ image: UIImage, for frame: Frame, small: Bool, generation expected: Int) {
        lock.lock()
        let valid = expected == generation
        lock.unlock()
        guard valid else { return }
        let key = Self.displayKey(for: frame, small: small) as NSString
        let cost = Self.imageCost(image)
        if small {
            thumbs.setObject(image, forKey: key, cost: cost)
        } else {
            fullDisplays.setObject(image, forKey: key, cost: cost)
        }
    }

    func clear() {
        lock.lock()
        generation &+= 1
        let sources = inFlightSources.values
        let displays = inFlightDisplays.values
        inFlightSources.removeAll()
        inFlightDisplays.removeAll()
        lock.unlock()
        sources.forEach { $0.cancel() }
        displays.forEach { $0.cancel() }
        fullSources.removeAllObjects()
        fullDisplays.removeAllObjects()
        thumbs.removeAllObjects()
    }

    func source(_ frame: Frame, server: Server?, small: Bool, priority: TaskPriority = .userInitiated) async throws -> UIImage {
        if let hit = cachedSource(for: frame, small: small) { return hit }
        let key = Self.sourceKey(for: frame, small: small)

        let task: Task<UIImage, Error>
        lock.lock()
        let gen = generation
        if let existing = inFlightSources[key] {
            task = existing
        } else {
            let created = Task.detached(priority: priority) {
                let raw = try await Preview.fetchSource(frame, server: server, small: small)
                let ready = raw.preparingForDisplay() ?? raw
                self.storeSource(ready, for: frame, small: small, generation: gen)
                return ready
            }
            inFlightSources[key] = created
            task = created
        }
        lock.unlock()

        defer {
            lock.lock()
            if inFlightSources[key] == task { inFlightSources.removeValue(forKey: key) }
            lock.unlock()
        }
        return try await task.value
    }

    func display(for frame: Frame, source: UIImage, small: Bool, priority: TaskPriority = .userInitiated) async -> UIImage {
        if frame.edits.isEmpty { return source }
        if let hit = cachedDisplay(for: frame, small: small) { return hit }
        let key = Self.displayKey(for: frame, small: small)

        let task: Task<UIImage, Never>
        lock.lock()
        let gen = generation
        if let existing = inFlightDisplays[key] {
            task = existing
        } else {
            let edits = frame.edits
            let created = Task.detached(priority: priority) {
                let rendered = Preview.render(source, edits: edits)
                let ready = rendered.preparingForDisplay() ?? rendered
                self.storeDisplay(ready, for: frame, small: small, generation: gen)
                return ready
            }
            inFlightDisplays[key] = created
            task = created
        }
        lock.unlock()

        defer {
            lock.lock()
            if inFlightDisplays[key] == task { inFlightDisplays.removeValue(forKey: key) }
            lock.unlock()
        }
        return await task.value
    }
}

enum Preview {
    static func load(_ frame: Frame, server: Server?, small: Bool, priority: TaskPriority = .userInitiated) async throws -> UIImage {
        if let hit = PreviewCache.shared.cachedDisplay(for: frame, small: small) { return hit }
        let original = try await PreviewCache.shared.source(frame, server: server, small: small, priority: priority)
        return await PreviewCache.shared.display(for: frame, source: original, small: small, priority: priority)
    }

    static func loadPair(_ frame: Frame, server: Server?, priority: TaskPriority = .userInitiated) async throws -> (source: UIImage, display: UIImage) {
        if let hit = PreviewCache.shared.cachedPair(for: frame) { return hit }
        let original = try await PreviewCache.shared.source(frame, server: server, small: false, priority: priority)
        let shown = await PreviewCache.shared.display(for: frame, source: original, small: false, priority: priority)
        return (original, shown)
    }

    static func source(_ frame: Frame, server: Server?, small: Bool) async throws -> UIImage {
        try await PreviewCache.shared.source(frame, server: server, small: small)
    }

    fileprivate static func fetchSource(_ frame: Frame, server: Server?, small: Bool) async throws -> UIImage {
        if let n = frame.sample {
            guard let image = UIImage(named: Frame.samples[n].0) else {
                throw CullError.message("Sample unavailable.")
            }
            return image
        }
        if let remote = frame.remote {
            guard let server, let image = UIImage(data: try await server.fetch(remote.preview)) else {
                throw CullError.message("Preview unavailable.")
            }
            return image
        }
        return try await Photos.image(id: frame.id, edge: small ? 360 : 2560)
    }

    static func display(_ image: UIImage, edits: PhotoEdits) async -> UIImage {
        if edits.isEmpty { return image }
        return await Task.detached(priority: .userInitiated) {
            let rendered = render(image, edits: edits)
            return rendered.preparingForDisplay() ?? rendered
        }.value
    }

    static func render(_ image: UIImage, edits: PhotoEdits) -> UIImage {
        if edits.isEmpty { return image }
        return render(image, turns: edits.rotation, tilt: edits.tilt, crop: edits.crop)
    }

    // Same order as the server export: turn, rotate to fill, then normalized crop.
    static func render(_ image: UIImage, turns: Int, tilt: Double, crop: CropRect?) -> UIImage {
        let source = image.size
        let edits = PhotoEdits(rotation: turns, tilt: tilt, crop: crop)
        let size = edits.turnedSize(source)
        let angle = tilt * .pi / 180
        let scale = edits.coverScale(source)
        var rect = CGRect(origin: .zero, size: size)
        if let crop {
            let area = CGRect(x: crop.x * size.width, y: crop.y * size.height,
                              width: crop.w * size.width, height: crop.h * size.height).intersection(rect)
            if area.width >= 1 && area.height >= 1 { rect = area }
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
            let cg = context.cgContext
            cg.translateBy(x: size.width / 2 - rect.minX, y: size.height / 2 - rect.minY)
            cg.rotate(by: CGFloat(turns) * .pi / 2 + angle)
            cg.scaleBy(x: scale, y: scale)
            image.draw(at: CGPoint(x: -source.width / 2, y: -source.height / 2))
        }
    }
}
