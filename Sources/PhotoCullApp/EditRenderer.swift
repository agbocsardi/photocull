import SwiftUI
import PhotoCullCore
import PhotoCullImage

struct EditRenderKey: Equatable {
    let source: ObjectIdentifier
    let url: URL?
    let quarterTurns: Int
    let cpuTilt: Double
    let crop: CropRect?

    init(source: CGImage, url: URL?, quarterTurns: Int, cpuTilt: Double, crop: CropRect?) {
        self.source = ObjectIdentifier(source)
        self.url = url
        self.quarterTurns = ((quarterTurns % 4) + 4) % 4
        self.cpuTilt = cpuTilt == 0 ? 0 : cpuTilt
        self.crop = crop.flatMap { $0.isFullFrame ? nil : $0 }
    }
}

struct EditRenderRequest {
    let key: EditRenderKey
    let source: CGImage
}

/// One running exact-pipeline render and one replaceable latest request.
@MainActor
final class EditRenderer: ObservableObject {
    @Published private(set) var ready: (key: EditRenderKey, image: CGImage, source: CGImage)?

    private let transform: (EditRenderRequest, @escaping () async -> Bool,
                            (@Sendable (String) -> Void)?) async -> CGImage?
    private let stageObserver: (@Sendable (String) -> Void)?
    private var desiredKey: EditRenderKey?
    private var running = false
    private var pending: EditRenderRequest?
    var isRendering: Bool { running }
    private var serial = 0

    init(transform: @escaping (EditRenderRequest, @escaping () async -> Bool,
                               (@Sendable (String) -> Void)?) async -> CGImage? = EditRenderer.render,
         stageObserver: (@Sendable (String) -> Void)? = nil) {
        self.transform = transform
        self.stageObserver = stageObserver
    }

    func submit(_ request: EditRenderRequest) {
        if ready?.key == request.key {
            if desiredKey != request.key {
                serial += 1
                desiredKey = request.key
                pending = nil
            }
            return
        }
        if desiredKey == request.key {
            if running && pending?.key != request.key { return }
            if pending?.key == request.key { return }
        }
        serial += 1
        desiredKey = request.key
        if running {
            pending = request
        } else {
            start(request, serial: serial)
        }
    }

    func reset() {
        serial += 1
        desiredKey = nil
        pending = nil
        ready = nil
    }

    private func isCurrent(_ key: EditRenderKey, serial requestSerial: Int) -> Bool {
        desiredKey == key && serial == requestSerial
    }

    private func start(_ request: EditRenderRequest, serial requestSerial: Int) {
        running = true
        let transform = self.transform
        let stageObserver = self.stageObserver
        let renderer = self
        Task.detached(priority: .userInitiated) {
            let output = await transform(request, {
                await MainActor.run { renderer.isCurrent(request.key, serial: requestSerial) }
            }, stageObserver)
            await MainActor.run { renderer.finish(output, for: request, serial: requestSerial) }
        }
    }

    private func finish(_ output: CGImage?, for request: EditRenderRequest, serial requestSerial: Int) {
        if isCurrent(request.key, serial: requestSerial), let output {
            ready = (request.key, output, request.source)
        }
        running = false
        if let next = pending {
            pending = nil
            let nextSerial = serial
            start(next, serial: nextSerial)
        }
    }

    nonisolated private static func render(_ request: EditRenderRequest,
                                           isCurrent: @escaping () async -> Bool,
                                           stageObserver: (@Sendable (String) -> Void)?) async -> CGImage? {
        guard await isCurrent() else { return nil }
        stageObserver?("render")
        let source = request.source
        // The core renders one fused pass over packed RGBA8, so the display
        // preview takes the source pixels and the edit geometry only — the
        // same sampler the export runs, at display resolution.
        // RGBA8 needs an RGB space: a grayscale source (monochrome JPEGs) would
        // give a gray+alpha context and a nil output image, so it is drawn into
        // sRGB instead. RGB sources keep their own space (P3 stays P3).
        let space = source.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let width = source.width, height = source.height
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let buffer = ctx.data
        else { return nil }
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        let edit = Edit(quarterTurns: Int32(request.key.quarterTurns),
                        tiltDegrees: request.key.cpuTilt,
                        crop: request.key.crop.map {
                            Edit.Crop(x: $0.x, y: $0.y, w: $0.w, h: $0.h)
                        })
        guard let pixels = try? ImageCore.renderRGBA(
                Data(bytes: buffer, count: ctx.bytesPerRow * height),
                width: UInt32(width), height: UInt32(height),
                stride: ctx.bytesPerRow, edit: edit),
              let provider = CGDataProvider(data: pixels.data as CFData),
              let image = CGImage(width: Int(pixels.width), height: Int(pixels.height),
                                  bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: Int(pixels.width) * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent)
        else { return nil }
        guard await isCurrent() else { return nil }
        return image
    }
}
