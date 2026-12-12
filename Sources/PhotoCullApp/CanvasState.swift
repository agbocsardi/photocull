import SwiftUI
import PhotoCullCore

/// Canvas transform state, split out of AppState. These four fields change at
/// event frequency — every drag tick, crop-arrow key repeat, slider tick —
/// while AppState is observed by ~160 view bodies. Keeping them here means a
/// drag tick re-evaluates only the views that observe CanvasState (the image
/// pane and the action bar) instead of the whole window. Plain `let` on
/// AppState (nested objects do not propagate); views get it injected as
/// environmentObject.
@MainActor
final class CanvasState: ObservableObject {
    @Published var zoom: CGFloat = 1
    @Published var pan: CGSize = .zero
    /// Pan offset captured at the start of a canvas drag gesture so consecutive
    /// pans accumulate smoothly instead of jumping back to zero.
    var dragStartPan: CGSize?
    @Published var cropRect: CropRect = .full
    /// Working tilt angle while crop mode is open (degrees, clockwise on screen).
    @Published var cropTilt: Double = 0

    func resetZoom() {
        zoom = 1
        pan = .zero
        dragStartPan = nil
    }

    func toggleDetail(at point: CGPoint, container: CGSize, fitted: CGSize) {
        guard zoom == 1 else { resetZoom(); return }
        zoom = 2
        move(to: CGSize(width: container.width / 2 - point.x,
                        height: container.height / 2 - point.y),
             container: container, fitted: fitted)
    }

    /// Keep the point under the pointer where possible, stopping at the photo edges.
    func move(to offset: CGSize, container: CGSize, fitted: CGSize) {
        let x = max(0, (fitted.width * zoom - container.width) / 2)
        let y = max(0, (fitted.height * zoom - container.height) / 2)
        pan = CGSize(width: min(x, max(-x, offset.width)),
                     height: min(y, max(-y, offset.height)))
    }

    func zoomIn() { zoom = min(zoom * 1.25, 8) }
    func zoomOut() {
        let previous = zoom
        zoom = max(zoom / 1.25, 0.1)
        if zoom <= 1 { pan = .zero }
        else {
            let ratio = (zoom - 1) / (previous - 1)
            pan = CGSize(width: pan.width * ratio, height: pan.height * ratio)
        }
    }
}
