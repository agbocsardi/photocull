import Foundation
import CoreGraphics
import CoreFoundation
import PhotoCullCore
import PhotoCullImage
@testable import PhotoCullAppChecks

private var checks = 0
private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    checks += 1
    if !condition() { fatalError("CHECK \(checks) failed: \(message)") }
}

private func image(width: Int, height: Int, colorSpace: CGColorSpace) -> CGImage {
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                       space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for y in 0..<height {
        for x in 0..<width {
            ctx.setFillColor(red: CGFloat(x % 251) / 250, green: CGFloat(y % 241) / 240,
                             blue: CGFloat((x + y) % 239) / 238, alpha: 1)
            ctx.fill(CGRect(x: x, y: y, width: 1, height: 1))
        }
    }
    return ctx.makeImage()!
}

private func bytes(_ image: CGImage) -> [UInt8] {
    guard let data = image.dataProvider?.data else { fatalError("missing pixel data") }
    let ptr = CFDataGetBytePtr(data)!
    return Array(UnsafeBufferPointer(start: ptr, count: CFDataGetLength(data)))
}

/// The geometry reference the preview must still match: the app's CPU helpers
/// give the dimensions and the colour space of the same edit.
private func geometry(_ source: CGImage, turns: Int, tilt: Double, crop: CropRect?) -> CGImage {
    var result = ImagePipeline.rotateQuarter(source, turns: turns)
    if tilt != 0 { result = ImagePipeline.rotateToFill(result, degrees: tilt) }
    if let crop { result = ImagePipeline.crop(result, to: crop) ?? result }
    return result
}

/// The pixels the preview must be: image-core's fused sampler over the same
/// packed RGBA8 buffer (the preview is that sampler, so this pins the
/// CGImage -> buffer -> CGImage plumbing rather than duplicating geometry).
private func coreReference(_ source: CGImage, turns: Int, tilt: Double, crop: CropRect?) -> CGImage {
    let space = source.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
    let width = source.width, height = source.height
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: width * 4, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
    let edit = Edit(quarterTurns: Int32(((turns % 4) + 4) % 4), tiltDegrees: tilt,
                    crop: crop.map { Edit.Crop(x: $0.x, y: $0.y, w: $0.w, h: $0.h) })
    let pixels = try! ImageCore.renderRGBA(Data(bytes: ctx.data!, count: ctx.bytesPerRow * height),
                                           width: UInt32(width), height: UInt32(height),
                                           stride: ctx.bytesPerRow, edit: edit)
    return CGImage(width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8,
                   bitsPerPixel: 32, bytesPerRow: Int(pixels.width) * 4, space: space,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: CGDataProvider(data: pixels.data as CFData)!, decode: nil,
                   shouldInterpolate: false, intent: .defaultIntent)!
}

private final class StageAffinity: @unchecked Sendable {
    private let lock = NSLock()
    private var observations: [(String, Bool)] = []
    func record(_ stage: String, isMainThread: Bool) {
        lock.withLock { observations.append((stage, isMainThread)) }
    }
    var snapshot: [(String, Bool)] { lock.withLock { observations } }
}

private final class StartCount: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int { lock.withLock { _value } }
    func increment() { lock.withLock { _value += 1 } }
}

private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var _starts = 0
    private var _active = 0
    private var _maximumActive = 0
    var starts: Int { lock.withLock { _starts } }
    var active: Int { lock.withLock { _active } }
    var maximumActive: Int { lock.withLock { _maximumActive } }

    func pause() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            _starts += 1
            _active += 1
            _maximumActive = max(_maximumActive, _active)
            self.continuation = continuation
            lock.unlock()
        }
        finishActive()
    }

    private func finishActive() { lock.withLock { _active -= 1 } }

    func release() {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }
}

@main
struct EditRenderingChecks {
    @MainActor static func main() async {
        for (spaceName, sizes) in [("sRGB", [(31, 20), (20, 31)]), ("Display P3", [(33, 22), (22, 33)])] {
            let space = CGColorSpace(name: spaceName == "sRGB" ? CGColorSpace.sRGB : CGColorSpace.displayP3)!
            for (width, height) in sizes {
                let source = image(width: width, height: height, colorSpace: space)
                for turns in 0...3 {
                    for tilt in [-4.25, 0, 3.5] {
                        let crop = CropRect(x: 0.13, y: 0.17, w: 0.71, h: 0.67)
                        let key = EditRenderKey(source: source, url: nil, quarterTurns: turns,
                                                cpuTilt: tilt, crop: crop)
                        let renderer = EditRenderer()
                        renderer.submit(EditRenderRequest(key: key, source: source))
                        let deadline = ContinuousClock.now + .seconds(5)
                        while renderer.ready?.key != key && ContinuousClock.now < deadline {
                            try? await Task.sleep(for: .milliseconds(5))
                        }
                        guard let actual = renderer.ready?.image else { fatalError("render timed out") }
                        let reference = geometry(source, turns: turns, tilt: tilt, crop: crop)
                        check(actual.width == reference.width && actual.height == reference.height,
                              "dimensions \(spaceName) \(width)x\(height), turns=\(turns), tilt=\(tilt)")
                        check(actual.colorSpace?.name == reference.colorSpace?.name, "color profile retained")
                        check(bytes(actual) == bytes(coreReference(source, turns: turns, tilt: tilt, crop: crop)),
                              "pixels are the core's render of the same edit")
                    }
                }
            }
        }

        // A grayscale display image (monochrome JPEG) renders in sRGB instead of
        // failing: an RGBA8 buffer cannot live in a gray colour space.
        let grayCtx = CGContext(data: nil, width: 21, height: 13, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        grayCtx.setFillColor(gray: 0.4, alpha: 1)
        grayCtx.fill(CGRect(x: 0, y: 0, width: 21, height: 13))
        let gray = grayCtx.makeImage()!
        let grayKey = EditRenderKey(source: gray, url: nil, quarterTurns: 1, cpuTilt: 2,
                                    crop: CropRect(x: 0.1, y: 0.1, w: 0.8, h: 0.8))
        let grayRenderer = EditRenderer()
        grayRenderer.submit(EditRenderRequest(key: grayKey, source: gray))
        let grayDeadline = ContinuousClock.now + .seconds(5)
        while grayRenderer.ready?.key != grayKey && ContinuousClock.now < grayDeadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        check(grayRenderer.ready?.image.colorSpace?.model == .rgb, "grayscale source renders (in sRGB)")

        let src = image(width: 8, height: 5, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        let idle = EditRenderKey(source: src, url: URL(fileURLWithPath: "/a"), quarterTurns: 0,
                                 cpuTilt: 0, crop: .full)
        let equivalent = EditRenderKey(source: src, url: URL(fileURLWithPath: "/a"), quarterTurns: 4,
                                      cpuTilt: -0.0, crop: nil)
        check(idle == equivalent, "key uses effective inputs and normalized turns")
        check(ObjectIdentifier(src) == idle.source, "unedited display preserves source identity")

        let affinity = StageAffinity()
        let actualKey = EditRenderKey(source: src, url: nil, quarterTurns: 1, cpuTilt: 2,
                                      crop: CropRect(x: 0.1, y: 0.1, w: 0.8, h: 0.8))
        let actualRenderer = EditRenderer(stageObserver: {
            affinity.record($0, isMainThread: Thread.isMainThread)
        })
        actualRenderer.submit(EditRenderRequest(key: actualKey, source: src))
        let actualDeadline = ContinuousClock.now + .seconds(5)
        while actualRenderer.ready?.key != actualKey && ContinuousClock.now < actualDeadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        check(actualRenderer.ready?.key == actualKey, "default renderer completed")
        check(actualRenderer.ready?.source === src, "ready result retains its identified source")
        check(affinity.snapshot.map(\.0) == ["render"],
              "affinity observed at the core render stage")
        check(affinity.snapshot.allSatisfy { !$0.1 }, "all actual transform stages run off main thread")

        let gate = Gate()
        let controlled = EditRenderer { request, isCurrent, _ in
            await gate.pause()
            guard await isCurrent() else { return nil }
            return request.source
        }
        func req(_ turns: Int) -> EditRenderRequest {
            let key = EditRenderKey(source: src, url: nil, quarterTurns: turns, cpuTilt: 1, crop: nil)
            return EditRenderRequest(key: key, source: src)
        }
        let first = req(1), middle = req(2), latest = req(3)
        controlled.submit(first)
        let firstStarted = ContinuousClock.now + .seconds(3)
        while gate.starts == 0 && ContinuousClock.now < firstStarted { try? await Task.sleep(for: .milliseconds(5)) }
        check(gate.starts == 1, "first request started")
        controlled.submit(first)
        controlled.submit(middle)
        controlled.submit(latest)
        check(gate.starts == 1, "only one job runs while pending request is replaced")
        gate.release()
        let secondStarted = ContinuousClock.now + .seconds(3)
        while gate.starts < 2 && ContinuousClock.now < secondStarted { try? await Task.sleep(for: .milliseconds(5)) }
        check(gate.starts == 2, "latest pending request started after current job")
        gate.release()
        let published = ContinuousClock.now + .seconds(3)
        while controlled.ready?.key != latest.key && ContinuousClock.now < published {
            try? await Task.sleep(for: .milliseconds(5))
        }
        check(controlled.ready?.key == latest.key, "obsolete requests never replace latest result")
        check(gate.maximumActive == 1, "at most one transform active")
        controlled.reset()
        check(controlled.ready == nil, "reset clears published result")

        let reuseGate = Gate()
        let starts = StartCount()
        let reuseRenderer = EditRenderer { request, _, _ in
            starts.increment()
            if request.key.quarterTurns == 2 { await reuseGate.pause() }
            return request.source
        }
        let a = req(1), b = req(2), c = req(3)
        reuseRenderer.submit(a)
        let aReady = ContinuousClock.now + .seconds(3)
        while reuseRenderer.ready?.key != a.key && ContinuousClock.now < aReady {
            try? await Task.sleep(for: .milliseconds(5))
        }
        check(reuseRenderer.ready?.key == a.key && starts.value == 1, "A is rendered once and ready")
        reuseRenderer.submit(b)
        let bStarted = ContinuousClock.now + .seconds(3)
        while reuseGate.starts == 0 && ContinuousClock.now < bStarted {
            try? await Task.sleep(for: .milliseconds(5))
        }
        check(reuseGate.starts == 1 && reuseRenderer.isRendering, "B runs while A remains ready")
        reuseRenderer.submit(c)
        reuseRenderer.submit(a)
        check(reuseRenderer.ready?.key == a.key && reuseRenderer.ready?.image === a.source,
              "return to A immediately reuses the retained ready result")
        check(starts.value == 2 && reuseRenderer.isRendering,
              "returning to ready A clears C without starting another worker")
        reuseGate.release()
        let bFinished = ContinuousClock.now + .seconds(3)
        while reuseRenderer.isRendering && ContinuousClock.now < bFinished {
            try? await Task.sleep(for: .milliseconds(5))
        }
        check(!reuseRenderer.isRendering && starts.value == 2, "stale B finishes without running C or A again")
        check(reuseRenderer.ready?.key == a.key && reuseRenderer.ready?.image === a.source,
              "stale B cannot replace ready A")

        let resetGate = Gate()
        let resetRenderer = EditRenderer { request, _, _ in
            await resetGate.pause()
            return request.source
        }
        resetRenderer.submit(first)
        let resetStarted = ContinuousClock.now + .seconds(3)
        while resetGate.starts == 0 && ContinuousClock.now < resetStarted {
            try? await Task.sleep(for: .milliseconds(5))
        }
        check(resetGate.starts == 1, "reset test render started")
        resetRenderer.reset()
        resetGate.release()
        let resetFinished = ContinuousClock.now + .seconds(3)
        while resetRenderer.isRendering && ContinuousClock.now < resetFinished {
            try? await Task.sleep(for: .milliseconds(5))
        }
        try? await Task.sleep(for: .milliseconds(10))
        check(resetRenderer.ready == nil, "reset during render suppresses publication")
        print("PASS: \(checks) edit-render checks")
    }
}
