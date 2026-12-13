import SwiftUI
import PhotoCullCore

/// Keep controls outside the image so every edge remains visible.
struct ImagePane: View {
    var focusMode = false
    @EnvironmentObject var app: AppState
    @EnvironmentObject var loader: ImageLoader
    @EnvironmentObject var canvas: CanvasState
    /// Keyboard focus on the tilt slider: arrows then nudge tilt.
    @FocusState private var tiltFocused: Bool
    @StateObject private var renderer = EditRenderer()

    private var renderRequest: EditRenderRequest? {
        guard let source = loader.current else { return nil }
        let cpuTilt = app.cropMode ? 0 : app.currentTilt
        let crop = !app.cropMode && app.showCroppedPreview ? app.currentCrop : nil
        let key = EditRenderKey(source: source, url: app.currentPair?.jpg,
                                quarterTurns: app.currentQuarterTurns, cpuTilt: cpuTilt, crop: crop)
        return EditRenderRequest(key: key, source: source)
    }

    private func displayImage(for request: EditRenderRequest?) -> CGImage? {
        guard let request else { return nil }
        if request.key.quarterTurns == 0, request.key.cpuTilt == 0, request.key.crop == nil {
            return request.source
        }
        guard renderer.ready?.key == request.key else { return nil }
        return renderer.ready?.image
    }

    var body: some View {
        VStack(spacing: 0) {
            // A mismatched old result is hidden synchronously, before the
            // keyed task submits the latest request.
            let request = renderRequest
            let cg = displayImage(for: request)

            if app.cropMode {
                SectionHeader(text: "Crop", number: 2, focused: true) { trailing }
            } else if app.currentPair != nil, !focusMode {
                PhotoTools()
            }

            ZStack {
                // Opaque canvas: content areas should not be translucent.
                if app.currentPair == nil && cg == nil {
                    PicnickPaper()
                } else {
                    Palette.canvas
                }

                if let cg {
                    GeometryReader { geo in
                        let container = geo.size
                        let base = fitSize(CGSize(width: cg.width, height: cg.height), into: container)
                        let shown = CGSize(width: base.width * canvas.zoom, height: base.height * canvas.zoom)
                        let origin = CGPoint(
                            x: (container.width - shown.width) / 2 + canvas.pan.width,
                            y: (container.height - shown.height) / 2 + canvas.pan.height)

                        ZStack(alignment: .topLeading) {
                            if app.cropMode {
                                liveTiltImage(cg: cg, shown: shown, origin: origin)
                            } else {
                                Image(decorative: cg, scale: 1)
                                    .resizable()
                                    .interpolation(canvas.zoom > 1.5 ? .none : .high)
                                    .frame(width: shown.width, height: shown.height)
                                    // Peak interaction cost: skip the
                                    // full-canvas Gaussian while cropping.
                                    .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                                    .offset(x: origin.x, y: origin.y)
                            }

                            if app.cropMode {
                                let cropAspectValue: Double? = app.cropAspect == .original
                                    ? (cg.height > 0 ? Double(cg.width) / Double(cg.height) : nil)
                                    : app.cropAspect.ratio
                                CropOverlay(
                                    rect: $canvas.cropRect,
                                    imageRect: CGRect(origin: origin, size: shown),
                                    aspect: cropAspectValue,
                                    onAspectRequest: { app.applyAspect() },
                                    onInteract: {
                                        if app.tiltFocused {
                                            tiltFocused = false
                                            app.tiltFocused = false
                                        }
                                    }
                                )
                            }
                        }
                        .frame(width: container.width, height: container.height, alignment: .topLeading)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { point in
                            guard !app.cropMode else { return }
                            canvas.toggleDetail(at: point, container: container, fitted: base)
                        }
                        .gesture(
                            DragGesture(minimumDistance: 2)
                                .onChanged { value in
                                    guard !app.cropMode, canvas.zoom > 1 else { return }
                                    let start = canvas.dragStartPan ?? canvas.pan
                                    if canvas.dragStartPan == nil { canvas.dragStartPan = start }
                                    canvas.move(to: CGSize(width: start.width + value.translation.width,
                                                           height: start.height + value.translation.height),
                                                container: container, fitted: base)
                                }
                                .onEnded { _ in
                                    canvas.dragStartPan = nil
                                }
                        )
                    }
                } else if request != nil {
                    ProgressView("Rendering edits…").controlSize(.small)
                } else if loader.isLoading {
                    // Instant placeholder: the filmstrip's 256 px thumb while
                    // the full decode runs — perceived miss latency ≈ 0.
                    // Falls back to the spinner when the LRU evicted it or
                    // the session's thumbs haven't decoded yet. Read the
                    // thumb ONLY here, never in the `cg != nil` path above:
                    // `cached(for:)` locks the 512-slot LRU on every body.
                    if let pair = app.currentPair, let ph = app.thumbs.cached(for: pair.jpg) {
                        Image(decorative: ph, scale: 1)
                            .resizable()
                            .scaledToFit()
                            .rotationEffect(.degrees(Double(app.currentQuarterTurns) * 90))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding(Metric.canvasPad)
                            .opacity(0.9)
                            .transition(.opacity)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                } else if app.activeDate == nil {
                    if app.sessionListState == .failed {
                        EmptyState(library: true, icon: "exclamationmark.triangle", title: "Couldn’t load sessions",
                                   message: app.client == nil ? "Check your library in Settings." :
                                     "The session list may be out of date. Try loading it again.",
                                   actionTitle: app.client == nil ? nil : "Reload Sessions",
                                   action: { app.reloadLibrary() })
                    } else if app.sessions.isEmpty && app.sessionListState == .loading {
                        ProgressView("Loading sessions…")
                    } else if app.sessions.isEmpty && app.isHomeServer {
                        EmptyState(library: true, icon: "server.rack", title: "No sessions yet",
                                   message: "Choose a card or folder to add photos to your Home Server.",
                                   actionTitle: "Ingest Photos…", action: { app.beginIngest() })
                    } else {
                        EmptyState(library: true, icon: "photo.on.rectangle.angled",
                                   title: app.sessions.isEmpty ? "No sessions yet" : "Pick a session",
                                   message: app.sessions.isEmpty
                                     ? "Copy photos from a card or folder. Originals aren’t modified."
                                     : "Select a date in the sidebar to start culling.",
                                   actionTitle: app.sessions.isEmpty ? "Ingest Photos…" : nil,
                                   action: app.sessions.isEmpty ? { app.beginIngest() } : nil)
                    }
                } else if app.isOpeningSession {
                    ProgressView("Loading session…").controlSize(.small)
                } else if app.currentPair != nil {
                    EmptyState(icon: "exclamationmark.triangle", title: "Preview unavailable",
                               message: "Try loading this photo again or move to the next one.",
                               actionTitle: "Retry", action: { app.loadCurrent() })
                } else if app.openSessionTotal > 0 {
                    EmptyState(icon: "exclamationmark.triangle", title: "Previews unavailable",
                               message: "Couldn’t load previews for this session from the server.",
                               actionTitle: "Retry", action: {
                                   if let date = app.activeDate { app.open(date: date) }
                               })
                } else {
                    EmptyState(library: true, icon: "photo",
                               title: "No photos",
                               message: "This session has no JPG files.")
                }

                if app.commandMode {
                    CommandBar()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            if app.cropMode {
                cropBar
            } else if app.currentPair != nil {
                ReviewBar()
            }
        }
        .background(Surface.chrome)
        .task(id: renderRequest?.key) {
            guard let request = renderRequest else {
                renderer.reset()
                return
            }
            guard request.key.quarterTurns != 0 || request.key.cpuTilt != 0 || request.key.crop != nil else {
                renderer.reset()
                return
            }
            renderer.submit(request)
        }
        .animation(Motion.normal, value: app.cropMode)
        .onDisappear { renderer.reset() }
        .onChange(of: tiltFocused) { _, focused in app.tiltFocused = focused }
        .onChange(of: canvas.zoom) { _, zoom in if zoom > 1 { app.showOriginalIfRemote() } }
        .onChange(of: app.cropMode) { _, on in
            if !on {
                tiltFocused = false
                app.tiltFocused = false
            }
        }
    }

    /// GPU live tilt for crop mode: draws the memoized (quarter-turned)
    /// base image, then scales by the shared cover factor and rotates —
    /// Core Animation work, no CPU resample per 0.25° tick. The uniform
    /// fit-scale into `shown` commutes with the rotate+cover transform, so
    /// this fills the same `shown` rect the CPU `rotateToFill` output
    /// would, and `CropOverlay`'s `imageRect` mapping stays correct.
    private func liveTiltImage(cg: CGImage, shown: CGSize, origin: CGPoint) -> some View {
        Image(decorative: cg, scale: 1)
            .resizable()
            .interpolation(.high)
            .frame(width: shown.width, height: shown.height)
            .scaleEffect(CGFloat(ImagePipeline.coverScale(
                width: Double(shown.width), height: Double(shown.height),
                degrees: canvas.cropTilt)))
            .rotationEffect(.degrees(canvas.cropTilt))
            .clipped()
            .offset(x: origin.x, y: origin.y)
    }

    /// Dedicated crop toolbar while crop mode is open: the mouse path for
    /// crop actions — aspect picker (a), reset (r), cropped preview (p),
    /// tilt slider and reset tilt (t), Cancel (Esc) and Apply (Enter).
    /// Two rows keep it inside the canvas at the app's minimum window width
    /// (940pt minus sidebar and inspector); the slider flexes to what's left.
    private var cropBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: Metric.elementGap) {
                aspectMenu
                PhotoToolButton(symbol: "arrow.uturn.backward", tint: Palette.secondary,
                               tip: "Reset the crop region to the full frame (r)", filled: false) {
                    app.resetCrop()
                }
                PhotoToolButton(symbol: app.showCroppedPreview ? "rectangle.inset.filled" : "rectangle",
                               tint: app.showCroppedPreview ? Palette.crop : Palette.secondary,
                               tip: "Show the saved crop instead of the full frame after applying (p)",
                               filled: false) {
                    app.showCroppedPreview.toggle()
                }
                Spacer(minLength: Metric.elementGap)
                PhotoToolButton(symbol: "xmark", tint: Palette.reject,
                               tip: "Discard the crop changes and leave crop mode (Esc)", filled: false) {
                    app.cancelCrop()
                }
                cropApplyButton
            }
            HStack(spacing: Metric.elementGap) {
                Text("TILT")
                    .font(Typo.sectionHeader)
                    .tracking(0.4)
                    .foregroundStyle(Palette.crop)
                    .onTapGesture { tiltFocused = true }
                Slider(value: Binding(
                    get: { canvas.cropTilt },
                    set: { canvas.cropTilt = ($0 * 4).rounded() / 4 }),
                    in: -45...45, step: 0.25)
                    .frame(maxWidth: .infinity)
                    .focused($tiltFocused)
                    .help("Drag to straighten; use arrow keys when focused (or , / .)")
                    .accessibilityLabel(Text("Tilt"))
                Text(String(format: "%+.2f°", canvas.cropTilt))
                    .font(Typo.number)
                    .monospacedDigit()
                    .frame(width: 60, alignment: .trailing)
                PhotoToolButton(symbol: "arrow.counterclockwise", tint: Palette.secondary,
                               tip: "Reset tilt (t)", filled: false) { app.resetTilt() }
            }
        }
        .padding(.horizontal, Metric.paneInset)
        .padding(.vertical, Metric.elementGap)
        .frame(maxWidth: Metric.inspectorWidth * 2)
        .disabled(app.bulkOperation != nil || app.commandMode)
    }

    /// Keep the full click target but inset the accent treatment.
    private var cropApplyButton: some View {
        Button {
            app.commitCrop()
        } label: {
            Text("Apply")
                .font(Typo.caption.weight(.semibold))
                .foregroundStyle(Palette.accent)
                .padding(.horizontal, Metric.elementGap)
                .frame(height: Metric.controlHeight - Metric.elementGap)
                .background(
                    RoundedRectangle(cornerRadius: Metric.radiusButton, style: .continuous)
                        .fill(Palette.accent.opacity(0.14))
                )
                .frame(height: Metric.controlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help("Save the crop and leave crop mode (Enter)")
        .accessibilityLabel(Text("Save the crop and leave crop mode"))
    }

    /// Aspect-ratio picker: the `a` key's cycle, as a menu that jumps straight
    /// to a preset. Picking one constrains the region exactly like `a` landings.
    private var aspectMenu: some View {
        Menu {
            ForEach(CropAspect.allCases, id: \.self) { choice in
                Button {
                    app.cropAspect = choice
                    app.applyAspect()
                } label: {
                    if choice == app.cropAspect {
                        Label(choice.rawValue, systemImage: "checkmark")
                    } else {
                        Text(choice.rawValue)
                    }
                }
            }
        } label: {
            Text("Ratio: \(app.cropAspect.rawValue)")
                .font(Typo.callout)
                .foregroundStyle(Palette.label)
        }
        .menuStyle(.borderlessButton)
        .focusable(false)
        .fixedSize()
        .help("Aspect ratio for the crop region — the a key cycles these presets")
    }

    /// Right-hand header content: crop and zoom state, mirroring the other panes.
    private var trailing: some View {
        HStack(spacing: Metric.elementGap) {
            if app.cropMode {
                Text(app.cropAspect.rawValue)
                    .font(Typo.number)
                    .foregroundStyle(Palette.secondary)
                Text(String(format: "%.0f%% × %.0f%%", canvas.cropRect.w * 100, canvas.cropRect.h * 100))
                    .font(Typo.number)
                    .foregroundStyle(Palette.secondary)
                Text(String(format: "%+.1f°", canvas.cropTilt))
                    .font(Typo.number)
                    .foregroundStyle(canvas.cropTilt != 0 ? Palette.crop : Palette.secondary)
            }
        }
    }

    private func fitSize(_ size: CGSize, into container: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0, container.width > 0, container.height > 0 else {
            return CGSize(width: 1, height: 1)
        }
        let pad: CGFloat = Metric.canvasPad
        let avail = CGSize(width: max(1, container.width - pad), height: max(1, container.height - pad))
        let scale = min(avail.width / size.width, avail.height / size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }
}

private struct PhotoTools: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var canvas: CanvasState

    var body: some View {
        HStack(spacing: Metric.elementGap) {
            PaneBadge(number: 2, focused: app.focusedPane == .image)
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(app.activeDate ?? "").font(Typo.headline)
                    if app.hasTilt { DecisionBadge(text: "Tilted", color: Palette.secondary) }
                    if app.isQuarterRotated { DecisionBadge(text: "Rotated", color: Palette.secondary) }
                    Spacer()
                    editRow
                    barDivider
                    zoomRow
                    barDivider
                    externalRow
                }
                HStack {
                    editRow
                    Spacer()
                    zoomRow
                    externalRow
                }
                HStack {
                    editRow
                    Spacer()
                    Menu {
                        Button("Zoom In") { canvas.zoomIn() }
                        Button("Zoom Out") { canvas.zoomOut() }
                        Button("Fit to Window") { canvas.resetZoom() }
                        Divider()
                        Button("Open in Preview") { app.openInPreview() }
                        if !app.isHomeServer { Button("Reveal in Finder") { app.revealInFinder() } }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize()
                }
            }
        }
        .padding(.horizontal, Metric.paneInset)
        .padding(.vertical, 5)
        .disabled(app.commandMode || app.bulkOperation != nil)
    }

    private var barDivider: some View {
        Divider().frame(height: 16).overlay(Palette.separator)
    }

    /// Crop, cropped preview and quarter-turn rotation.
    private var editRow: some View {
        HStack(spacing: 2) {
            action("crop", tint: app.hasCrop ? Palette.crop : Palette.secondary,
                   tip: app.hasCrop ? "Adjust the saved crop (c)" : "Crop without changing the original (c)",
                   filled: false) {
                app.enterCropMode()
            }
            action(app.showCroppedPreview ? "rectangle.inset.filled" : "rectangle",
                   tint: Palette.secondary,
                   tip: app.hasCrop
                     ? (app.showCroppedPreview ? "Show the full frame" : "Show the saved crop")
                     : "Save a crop first to compare it with the full frame",
                   filled: false, enabled: app.hasCrop) {
                app.showCroppedPreview.toggle()
            }

            action("rotate.left", tint: Palette.secondary,
                   tip: "Rotate a quarter turn left", filled: false) {
                app.rotateQuarter(-1)
            }
            action("rotate.right", tint: Palette.secondary,
                   tip: "Rotate a quarter turn right", filled: false) {
                app.rotateQuarter(1)
            }
        }
    }

    /// Zoom out / percentage / zoom in / fit.
    private var zoomRow: some View {
        HStack(spacing: 2) {
            action("minus.magnifyingglass", tint: Palette.secondary, tip: "Zoom out (-)", filled: false) {
                canvas.zoomOut()
            }
            Text(String(format: "%.0f%%", canvas.zoom * 100))
                .font(Typo.number)
                .foregroundStyle(Palette.secondary)
                .frame(width: 40)
            action("plus.magnifyingglass", tint: Palette.secondary, tip: "Zoom in (+)", filled: false) {
                canvas.zoomIn()
            }
            action("arrow.up.left.and.arrow.down.right", tint: Palette.secondary,
                   tip: "Fit to window (0)", filled: false) { canvas.resetZoom() }
        }
    }

    /// External apps: Preview and Finder.
    private var externalRow: some View {
        HStack(spacing: 2) {
            action("arrow.up.forward.app", tint: Palette.secondary,
                   tip: "Open in Preview (o)", filled: false) { app.openInPreview() }
            // A Home Server photo has no Finder location on this Mac.
            if !app.isHomeServer {
                action("folder", tint: Palette.secondary,
                       tip: "Reveal in Finder (f)", filled: false) { app.revealInFinder() }
            }
        }
    }

    private func action(_ symbol: String, tint: Color, tip: String, filled: Bool,
                        enabled: Bool = true, _ run: @escaping () -> Void) -> some View {
        PhotoToolButton(symbol: symbol, tint: tint, tip: tip, filled: filled,
                       enabled: enabled && app.bulkOperation == nil && !app.commandMode, run: run)
    }
}

/// Icon-only control for the photo toolbar: hover tint, tooltip, press feedback.
private struct PhotoToolButton: View {
    let symbol: String
    let tint: Color
    let tip: String
    let filled: Bool
    var enabled: Bool = true
    let run: () -> Void

    @StateObject private var hover = ViewState(false)

    var body: some View {
        Button(action: run) {
            Image(systemName: symbol)
                .font(Typo.iconMedium)
                .foregroundStyle(filled ? Color.white : tint)
                .frame(width: Metric.controlHeight, height: Metric.controlHeight)
                .background(
                    RoundedRectangle(cornerRadius: Metric.radiusButton, style: .continuous)
                        .fill(filled ? tint : (hover.value && enabled ? Palette.hover : Color.clear))
                )
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hover.value = $0 }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .help(tip)
        .accessibilityLabel(Text(tip))
    }
}
