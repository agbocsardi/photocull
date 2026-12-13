import SwiftUI

struct Stage: View {
    @Environment(Studio.self) private var studio
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let round: Round
    @State private var current: UIImage?
    @State private var loaded: Frame?
    @State private var source: UIImage?
    @State private var next: (Frame, UIImage, UIImage)?
    @State private var showOriginal = false
    @State private var saving = false
    @State private var confirmCopy = false
    @State private var failed = false
    @State private var retry = 0
    @State private var offset: CGFloat = 0
    @State private var zoom: CGFloat = 1
    @State private var baseZoom: CGFloat = 1
    @State private var pan = CGSize.zero
    @State private var basePan = CGSize.zero
    @State private var exiting = false
    @State private var comparing = false
    @State private var editing: Frame?

    private var frame: Frame? { round.current.map(studio.live) }
    private var resolvedCurrent: (source: UIImage, display: UIImage)? {
        guard let frame else { return nil }
        if let current, loaded == frame { return (source ?? current, current) }
        return PreviewCache.shared.cachedPair(for: frame)
    }
    private var ready: Bool { resolvedCurrent != nil && !exiting }
    private var compact: Bool { height == .compact }
    private var progress: Double { round.frames.isEmpty ? 0 : Double(round.cursor) / Double(round.frames.count) }
    private var nextDisplay: UIImage? {
        guard round.frames.indices.contains(round.cursor + 1) else { return nil }
        let following = studio.live(round.frames[round.cursor + 1])
        if let next, next.0 == following { return next.1 }
        return PreviewCache.shared.cachedPair(for: following)?.display
    }

    var body: some View {
        if let frame {
            let shown = resolvedCurrent
            let compareNext = nextDisplay
            VStack(spacing: compact ? 6 : 16) {
                StageHeader(
                    cursor: round.cursor,
                    total: round.frames.count,
                    canCompare: compareNext != nil && ready,
                    canUndo: round.cursor > 0 && !exiting,
                    onStop: { studio.round = nil },
                    onCompare: { comparing = true },
                    onUndo: { studio.undo() }
                )
                if compact {
                    HStack { viewport(frame, shown: shown); controls(for: frame).frame(width: 230) }
                } else {
                    viewport(frame, shown: shown)
                    controls(for: frame)
                }
            }
            .padding(.horizontal, 14).padding(.bottom, compact ? 0 : 14)
            .overlay(alignment: .bottomTrailing) {
                EdelweissBloom(progress: progress, size: compact ? 30 : 40)
                    .padding(.trailing, compact ? 10 : 16)
                    .padding(.bottom, compact ? 4 : 6)
            }
            .foregroundStyle(.white)
            .background(Color.mediaCanvas.ignoresSafeArea())
            .environment(\.colorScheme, .dark)
            .task(id: Load(frame: frame, retry: retry)) { await load(frame) }
            .fullScreenCover(isPresented: $comparing) {
                if let currentImage = shown?.display, let nextImage = compareNext {
                    Compare(current: currentImage, next: nextImage)
                } else {
                    Button("Back to round") { comparing = false }
                }
            }
            .fullScreenCover(item: $editing) { photo in
                if let editSource = shown?.source { Adjust(frame: photo, image: editSource).environment(studio) }
            }
            .disabled(saving)
            .overlay { if saving { ProgressView("Saving copy…").padding().background(.regularMaterial, in: Capsule()) } }
            .confirmationDialog("Save an edited JPEG to Apple Photos?", isPresented: $confirmCopy,
                                titleVisibility: .visible) {
                Button("Save edited copy") {
                    saving = true
                    Task {
                        do {
                            try await Photos.saveCopy(of: frame)
                            studio.notice = "Saved a new photo. The original is unchanged."
                        } catch { studio.notice = error.localizedDescription }
                        saving = false
                    }
                }
            } message: { Text("This creates a separate still image. Your original stays unchanged.") }
            .sensoryFeedback(.selection, trigger: round.cursor)
        } else {
            Finish(round: round)
        }
    }

    private struct Load: Equatable { let frame: Frame; let retry: Int }

    private func load(_ frame: Frame) async {
        resetZoom()
        failed = false
        showOriginal = false
        do {
            let pair: (source: UIImage, display: UIImage)
            if let next, next.0 == frame {
                pair = (next.2, next.1)
            } else if let cached = PreviewCache.shared.cachedPair(for: frame) {
                pair = cached
            } else if let source, loaded?.id == frame.id, loaded?.remote?.preview == frame.remote?.preview {
                let rendered = await PreviewCache.shared.display(for: frame, source: source, small: false)
                pair = (source, rendered)
            } else {
                pair = try await Preview.loadPair(frame, server: studio.server)
            }
            try Task.checkCancellation()
            loaded = frame
            source = pair.source
            current = pair.display
            await prefetchAhead()
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }

    private func prefetchAhead() async {
        let upcoming: [Frame] = (1...3).compactMap { offset in
            let idx = round.cursor + offset
            guard round.frames.indices.contains(idx) else { return nil }
            return studio.live(round.frames[idx])
        }
        guard let first = upcoming.first else {
            next = nil
            return
        }
        let server = studio.server
        if let cached = PreviewCache.shared.cachedPair(for: first) {
            next = (first, cached.display, cached.source)
        } else if let pair = try? await Preview.loadPair(first, server: server, priority: .utility),
                  !Task.isCancelled {
            next = (first, pair.display, pair.source)
        }
        guard !Task.isCancelled, upcoming.count > 1 else { return }
        await withTaskGroup(of: Void.self) { group in
            for frame in upcoming.dropFirst() {
                if PreviewCache.shared.cachedPair(for: frame) != nil { continue }
                group.addTask(priority: .utility) {
                    _ = try? await Preview.loadPair(frame, server: server, priority: .utility)
                }
            }
        }
    }

    private func viewport(_ frame: Frame, shown: (source: UIImage, display: UIImage)?) -> some View {
        GeometryReader { geo in
            ZStack {
                if let shown {
                    Image(uiImage: showOriginal ? shown.source : shown.display).resizable().scaledToFit()
                        .scaleEffect(zoom).offset(pan)
                        .accessibilityLabel(frame.caption)
                        .rotationEffect(.degrees(reduceMotion ? 0 : offset / 30)).offset(x: offset)
                    if abs(offset) > 20 {
                        Label(offset > 0 ? "Keep" : round.isRemote ? "Reject" : "Set aside", systemImage: offset > 0 ? "checkmark" : "xmark")
                            .font(.title2.bold()).padding().foregroundStyle(Color.printInk).background(offset > 0 ? Color.keepMark : .rejectMark, in: Capsule())
                            .opacity(min(1, abs(offset) / 75))
                    }
                } else if failed {
                    VStack(spacing: 16) {
                        Image(systemName: "photo.badge.exclamationmark").font(.largeTitle)
                        Text("Preview unavailable")
                        Button("Try again") { retry += 1 }.font(.headline).foregroundStyle(Color.keepMark)
                    }
                } else { ProgressView().tint(.white) }
            }
            .frame(width: geo.size.width, height: geo.size.height).clipped().contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 12).onChanged { value in
                guard ready else { return }
                if zoom > 1 {
                    let x = geo.size.width * (zoom - 1) / 2
                    let y = geo.size.height * (zoom - 1) / 2
                    pan = CGSize(width: min(x, max(-x, basePan.width + value.translation.width)),
                                 height: min(y, max(-y, basePan.height + value.translation.height)))
                } else if studio.canEdit { offset = value.translation.width }
            }.onEnded { value in
                if zoom > 1 { basePan = pan; return }
                if abs(offset) > min(100, geo.size.width * 0.25), abs(offset) > abs(value.translation.height) {
                    commit(offset > 0 ? .keep : .reject)
                } else { withAnimation(.snappy) { offset = 0 } }
            })
            .simultaneousGesture(MagnifyGesture().onChanged { gesture in
                zoom = min(5, max(1, baseZoom * gesture.magnification))
                offset = 0
            }.onEnded { _ in
                baseZoom = zoom
                if zoom <= 1 { resetZoom() }
            })
            .onTapGesture(count: 2) {
                withAnimation(.snappy) {
                    if zoom == 1 { zoom = 2.5; baseZoom = zoom } else { resetZoom() }
                }
            }
        }
    }

    private func resetZoom() {
        zoom = 1; baseZoom = 1; pan = .zero; basePan = .zero
    }

    private func controls(for frame: Frame) -> some View {
        VStack(spacing: compact ? 6 : 12) {
            VStack(spacing: 5) {
                Text(frame.caption).font(.subheadline.weight(.medium)).lineLimit(2).multilineTextAlignment(.center)
                if frame.remote != nil {
                    Text(studio.syncMessage ?? (studio.pending > 0 ? "\(studio.pending) pending" : "Synced"))
                        .font(.caption).foregroundStyle(.white.opacity(0.7)).lineLimit(2)
                }
                let mark = studio.mark(of: frame)
                if mark != .fresh {
                    Text(round.isRemote ? mark.serverName : mark.rawValue).font(.caption.bold()).foregroundStyle(Color.keepMark)
                }
            }
            HStack(spacing: compact ? 8 : 24) {
                choice(.reject, round.isRemote ? "Reject" : "Set aside", "xmark", .rejectMark)
                choice(.later, round.isRemote ? "Skip" : "Later", "arrow.right", .white.opacity(0.85))
                choice(.keep, "Keep", "checkmark", .keepMark)
            }
            if studio.canEdit {
                HStack(spacing: 2) {
                    Button { editing = frame } label: {
                        Label("Crop & tilt", systemImage: "crop")
                            .padding(.horizontal, 12).frame(minHeight: 38)
                    }
                    Divider().frame(height: 16).overlay(.white.opacity(0.14))
                    Button {
                        var edits = frame.edits
                        edits.rotation = (edits.rotation + 1) % 4
                        studio.adjust(edits, for: frame)
                    } label: {
                        Label("Rotate", systemImage: "rotate.right")
                            .padding(.horizontal, 12).frame(minHeight: 38)
                    }
                    if !frame.edits.isEmpty || (round.isRemote && studio.mark(of: frame) != .fresh) {
                        Divider().frame(height: 16).overlay(.white.opacity(0.14))
                        Menu {
                            if !frame.edits.isEmpty {
                                Button(showOriginal ? "Show edits" : "Show original") {
                                    resetZoom()
                                    showOriginal.toggle()
                                }
                                if !round.isSample && !round.isRemote {
                                    Button("Save edited copy…") { confirmCopy = true }
                                }
                                Button("Reset edits") { studio.adjust(PhotoEdits(), for: frame) }
                            }
                            if let photo = frame.remote, photo.decision != .undecided {
                                Button("Clear mark") { studio.edit([.decision(.undecided)], stem: photo.stem) }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle").font(.body).frame(width: 38, height: 38)
                        }.accessibilityLabel("Photo options")
                    }
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(frame.edits.isEmpty ? Color.warmStep.opacity(0.92) : Color.sunMark)
                .padding(.horizontal, 4)
                .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.10), lineWidth: 1))
                .disabled(!ready)
                if !compact && !round.isRemote {
                    Text(showOriginal ? "Showing original" : zoom > 1 ? "Double tap to fit" :
                            "Swipe left to set aside, right to keep")
                        .foregroundStyle(.white.opacity(0.7)).font(.footnote)
                }
            } else { Text("Read only").font(.footnote) }
        }
    }

    private func choice(_ mark: Mark, _ title: String, _ symbol: String, _ color: Color) -> some View {
        let enabled = mark == .later ? !exiting : studio.canEdit && ready
        let size: CGFloat = compact || mark == .later ? 52 : 68
        let isLater = mark == .later
        return Button { commit(mark) } label: {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: isLater ? 19 : 25, weight: .semibold))
                    .foregroundStyle(isLater ? Color.warmStep.opacity(0.9) : Color.printInk)
                    .frame(width: size, height: size)
                    .background(isLater ? Color.white.opacity(0.10) : color, in: Circle())
                    .overlay(Circle().strokeBorder(isLater ? Color.white.opacity(0.16) : Color.white.opacity(0.22), lineWidth: 1))
                    .shadow(color: isLater ? .clear : color.opacity(0.22), radius: 6, y: 2)
                    .frame(height: compact ? 52 : 68)
                Text(title).font(.footnote.weight(.semibold))
                    .foregroundStyle(isLater ? .white.opacity(0.75) : Color.warmStep.opacity(0.92))
            }.frame(minWidth: 64).opacity(enabled ? 1 : 0.4)
        }
        .buttonStyle(TactileCircleStyle())
        .disabled(!enabled).accessibilityLabel(title).accessibilityRemoveTraits(.isSelected)
    }

    private func commit(_ mark: Mark) {
        guard !exiting, mark == .later || ready && studio.canEdit else { offset = 0; return }
        if reduceMotion || mark == .later {
            offset = 0
            studio.choose(mark)
            return
        }
        exiting = true
        let cursor = round.cursor
        withAnimation(.easeOut(duration: 0.12), completionCriteria: .logicallyComplete) {
            offset = mark == .keep ? 1300 : -1300
        } completion: {
            if studio.round?.id == round.id, studio.round?.cursor == cursor { studio.choose(mark) }
            offset = 0
            exiting = false
        }
    }
}

private struct StageHeader: View, Equatable {
    let cursor: Int
    let total: Int
    let canCompare: Bool
    let canUndo: Bool
    let onStop: () -> Void
    let onCompare: () -> Void
    let onUndo: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.cursor == rhs.cursor && lhs.total == rhs.total &&
        lhs.canCompare == rhs.canCompare && lhs.canUndo == rhs.canUndo
    }

    var body: some View {
        HStack(spacing: 16) {
            CircleButton(title: "Stop round", icon: "xmark", action: onStop)
            VStack(spacing: 8) {
                Text("\(cursor + 1) of \(total)").font(.subheadline.bold()).monospacedDigit()
                HStack(spacing: 3) {
                    ForEach(0..<total, id: \.self) { i in
                        Capsule().fill(i < cursor ? Color.keepMark : i == cursor ? Color.warmStep : .white.opacity(0.18))
                            .frame(height: 4)
                    }
                }
            }
            if cursor + 1 < total {
                CircleButton(title: "Compare with next photo", icon: "rectangle.split.2x1", action: onCompare)
                    .disabled(!canCompare).opacity(canCompare ? 1 : 0.35)
            }
            CircleButton(title: "Undo last choice", icon: "arrow.uturn.backward", action: onUndo)
                .disabled(!canUndo).opacity(cursor == 0 ? 0.35 : 1)
        }
    }
}

struct Finish: View {
    @State private var settled = false
    @Environment(Studio.self) private var studio
    let round: Round
    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                Clearing(title: "Round\ndone.", dusk: true).multilineTextAlignment(.leading)
                Text(round.title).font(.system(.title2, design: .serif, weight: .semibold))
                    .padding(.bottom, 28)
                HStack {
                    tally(.keep, "Kept")
                    tally(.later, round.isRemote ? "Skipped" : "Later")
                    tally(.reject, round.isRemote ? "Rejected" : "Set aside")
                }
                .padding(.vertical, 16)
                .background(Color.raisedPaper, in: RoundedRectangle(cornerRadius: 18))
                .shadow(color: .black.opacity(0.08), radius: 5, y: 3)
                .background(alignment: .topTrailing) {
                    EdelweissBloom(progress: settled ? 1 : 0.75, size: 44)
                        .offset(x: -18, y: -46)
                }
                .onAppear { settled = true }
                if round.isRemote {
                    SyncLine()
                    Text(studio.supportsFinalize ? "Go back to the session to finalize." : "Finish the session on your Mac.")
                } else {
                    Text(round.isSample ? "Practice round done. Your library wasn’t touched." :
                         "Nothing was deleted. You can change these anytime.")
                }
                Primary(label: round.isSample ? "Back to Picnick" : "Done", icon: "checkmark") { studio.round = nil }
                if !round.isSample && !round.isRemote && studio.hasSetAside {
                    Button { studio.round = nil; studio.panel = .review } label: {
                        Text("Review set aside").font(.headline).frame(minHeight: 44)
                    }
                }
                Button { studio.undo() } label: { Label("Undo last choice", systemImage: "arrow.uturn.backward").frame(minHeight: 44) }.foregroundStyle(Color.pine)
            }
            .multilineTextAlignment(.center).foregroundStyle(Color.ink)
            .frame(maxWidth: 520).padding(24).frame(maxWidth: .infinity)
        }
    }

    private func tally(_ mark: Mark, _ title: String) -> some View {
        VStack {
            Text("\(round.history.filter { $0.choice == mark }.count)")
                .font(.title.bold().monospacedDigit()).foregroundStyle(Color.pine)
            Text(title).font(.subheadline).foregroundStyle(Color.dim)
        }.frame(maxWidth: .infinity).accessibilityElement(children: .combine)
    }
}

private struct TactileCircleStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduced

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduced ? 0.94 : 1)
            .offset(y: configuration.isPressed && !reduced ? 1.5 : 0)
            .animation(reduced ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
