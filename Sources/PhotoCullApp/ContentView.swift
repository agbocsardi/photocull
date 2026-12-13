import SwiftUI
import AppKit
import PhotoCullCore

/// The app window: a native sidebar + content + inspector arrangement
/// (NavigationSplitView), a unified toolbar for global actions, and a status bar.
struct ContentView: View {
    @EnvironmentObject var app: AppState
    @State private var serverStatus: ServerStatus?
    @State private var openedCropPreview = false
    @State private var columns: NavigationSplitViewVisibility = .automatic
    @State private var savedLayout: Layout?

    private struct Layout {
        let columns: NavigationSplitViewVisibility
        let inspector: Bool
        let pane: Pane
    }

    private func toggleFocusMode() {
        if let savedLayout {
            columns = savedLayout.columns
            app.showInspector = savedLayout.inspector
            app.focusedPane = savedLayout.pane
            self.savedLayout = nil
        } else {
            savedLayout = Layout(columns: columns, inspector: app.showInspector, pane: app.focusedPane)
            app.focusedPane = .image
            columns = .detailOnly
            app.showInspector = false
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            SessionsPane()
                // Mouse parity with the 1–4 focus keys: clicking a pane focuses it.
                .simultaneousGesture(TapGesture().onEnded { app.focusedPane = .sessions })
                .navigationSplitViewColumnWidth(min: Metric.sidebarMin,
                                                ideal: Metric.sidebarIdeal,
                                                max: 340)
        } detail: {
            VStack(spacing: 0) {
                ImagePane(focusMode: savedLayout != nil)
                    .simultaneousGesture(TapGesture().onEnded { app.focusedPane = .image })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if !app.pairs.isEmpty, !app.cropMode, savedLayout == nil {
                    FilmstripPane()
                        .simultaneousGesture(TapGesture().onEnded { app.focusedPane = .filmstrip })
                        .frame(height: Metric.filmstripHeight)
                }
                if savedLayout == nil || app.cropMode {
                    Divider().overlay(Palette.separator)
                    StatusBar()
                }
            }
            .background(Palette.window)
            .inspector(isPresented: $app.showInspector) {
                InfoPane()
                    .simultaneousGesture(TapGesture().onEnded { app.focusedPane = .info })
                    .inspectorColumnWidth(min: 220, ideal: Metric.inspectorWidth, max: 380)
            }
        }
        .navigationTitle(app.activeDate ?? "Picnick")
        .background(Palette.window)
        .toolbar { toolbarContent }
        .onChange(of: app.focusedPane) { _, pane in
            guard savedLayout != nil, pane != .image else { return }
            toggleFocusMode()
            app.focusedPane = pane
            if pane == .sessions { columns = .all }
            if pane == .info { app.showInspector = true }
        }
        .onChange(of: app.currentPair == nil) { _, empty in
            if empty && savedLayout != nil { toggleFocusMode() }
        }
        // Opening the session is asynchronous. Wait for a photo before entering crop.
        .onChange(of: app.currentStem, initial: true) { _, stem in
            guard stem != nil, !openedCropPreview, CommandLine.arguments.contains("--crop") else { return }
            openedCropPreview = true
            app.enterCropMode()
            app.canvas.cropRect = CropRect(x: 0.14, y: 0.08, w: 0.62, h: 0.78)
        }
        .task(id: app.isHomeServer) { await pollServerStatus() }
        .overlay(alignment: .bottom) { ToastView() }
        .background(CullWindowTag())
        .sheet(item: $app.modal) { modal in
            switch modal {
            case .help:      ControlsSheet()
            case .guide:     GuideSheet()
            case .ingest:    IngestSheet()
            case .finalize, .globalFinalize: FinalizeSheet()
            case .removeEmptySessions: RemoveEmptySessionsSheet()
            }
        }
        .onAppear {
            let appRef = app
            KeyMonitor.shared.handler = { [weak appRef] key in
                guard let appRef else { return false }
                return appRef.handle(key)
            }
            KeyMonitor.shared.start()
            // First launch only: teach the workflow once. Deferred a tick so
            // the window is fully presented before the sheet attaches.
            DispatchQueue.main.async { app.presentFirstLaunchGuide() }
        }
    }

    /// Re-reads the Home Server status every 2 s while Home Server mode is on.
    private func pollServerStatus() async {
        serverStatus = nil
        guard app.isHomeServer else { return }
        while !Task.isCancelled {
            serverStatus = await app.serverStatusSource?()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // Counter + current file + state, centred in the unified toolbar.
        ToolbarItem(placement: .principal) {
            HStack(spacing: 8) {
                if app.isDevLibrary {
                    DecisionBadge(text: "DEV LIBRARY", color: Palette.warning, compact: true)
                        .help("DEV library: \(LibraryMode.devRoot)\n"
                              + "Dev builds never touch your real photo library or real config.\n"
                              + "Install Picnick in Applications to use your real library.")
                }
                if app.activeDate != nil {
                    Text("\(app.pairs.isEmpty ? 0 : app.index + 1) of \(app.pairs.count)")
                        .font(Typo.number)
                        .foregroundStyle(Palette.secondary)
                    if let stem = app.currentStem {
                        Text("\(stem).JPG")
                            .font(Typo.mono)
                            .foregroundStyle(Palette.label)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 220)
                    }
                    DecisionBadge(text: app.currentDecision.label,
                                  color: app.currentDecision.color,
                                  filled: app.currentDecision != .undecided)
                    if app.hasCrop { DecisionBadge(text: "CROP", color: Palette.crop) }
                    if app.currentPair?.hasRAW == true {
                        DecisionBadge(text: "+\(app.currentPair?.rawExt ?? "RAW")", color: Palette.raw)
                    }
                } else {
                    Text("No session selected")
                        .font(Typo.body)
                        .foregroundStyle(Palette.tertiary)
                }
            }
            // macOS 26 draws the principal item in a glass capsule; without inset
            // the trailing badge runs into its rounded end.
            .padding(.horizontal, 10)
        }

        if let serverStatus {
            ToolbarItem(placement: .primaryAction) {
                ServerStatusBadge(status: serverStatus)
            }
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                app.beginIngest()
            } label: {
                Label("Ingest", systemImage: "square.and.arrow.down")
            }
            .help("Ingest photos from an SD card (⌘⇧I)")

            Button {
                app.beginGlobalFinalize()
            } label: {
                Label("Finalize", systemImage: "checkmark.circle")
            }
            .disabled(app.visibleSessions.isEmpty)
            .help("Finalize selected sessions, or all visible sessions (⌘⇧F)")

            Button {
                toggleFocusMode()
            } label: {
                Label(savedLayout == nil ? "Focus Mode" : "Exit Focus Mode",
                      systemImage: savedLayout == nil ? "viewfinder" : "viewfinder.circle.fill")
            }
            .keyboardShortcut("l", modifiers: .command)
            .help(savedLayout == nil ? "Focus on the photo (⌘L)" : "Restore the workspace (⌘L)")
            .disabled(app.currentPair == nil)

            Button {
                if savedLayout != nil {
                    toggleFocusMode()
                    app.showInspector = true
                } else {
                    app.toggleInspector()
                }
            } label: {
                Label("Info", systemImage: "sidebar.right")
            }
            .help("Show or hide the info inspector (⌘I)")

            Menu {
                ForEach(AppAppearance.allCases) { choice in
                    Button {
                        app.appearance = choice
                    } label: {
                        if app.appearance == choice {
                            Label(choice.title, systemImage: "checkmark")
                        } else {
                            Text(choice.title)
                        }
                    }
                }
            } label: {
                Label("Appearance", systemImage: app.appearance.symbol)
            }
            .help("Appearance: \(app.appearance.title). Choose System, Light, or Dark")

            Menu {
                Button("Getting Started…") { app.modal = .guide }
                    .help("What Picnick is, the workflow, and where files live")
                Button("Controls") { app.modal = .help }
                    .help("Every action with its key and its mouse path (?)")
            } label: {
                Label("Help", systemImage: "questionmark.circle")
            }
            .help("Getting Started guide and the Controls reference")
        }
    }
}

// MARK: - Status bar

/// Thin bottom bar: key hints on the left, inbox location on the right.
/// Hints are plain buttons, with the same Keycap + label treatment.
struct StatusBar: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var loader: ImageLoader

    var body: some View {
        // One fixed-height row. Hints drop whole groups when the window is
        // narrow (every action stays in the photo bar / menus); the inbox
        // path yields first and truncates from the head.
        HStack(spacing: Metric.elementGap) {
            ViewThatFits(in: .horizontal) {
                if app.currentPair != nil {
                    HStack(spacing: Metric.elementGap) { photoHints; otherHints }
                    photoHints
                }
                essentialHints
            }
            Spacer(minLength: Metric.elementGap)
            inbox.layoutPriority(-1)
            if let date = app.activeDate,
               let row = app.sessions.first(where: { $0.date == date }),
               row.total > 0 {
                EdelweissBloom(progress: row.progress, size: 22)
                    .frame(width: 22, height: 22, alignment: .bottom)
            }
        }
        .padding(.horizontal, Metric.paneInset)
        .frame(height: Metric.statusHeight)
        .background(Surface.chrome)
    }

    private var photoHints: some View {
        HStack(spacing: Metric.radiusBadge) {
            if app.cropMode {
                hint("a", "aspect", "Cycle the crop aspect ratio (a)") { app.cycleAspect() }
                hint("r", "reset", "Reset the crop region to the full frame (r)") { app.resetCrop() }
                hint("p", "preview", "Toggle the cropped preview (p)") { app.showCroppedPreview.toggle() }
                hint("t", "reset tilt", "Reset the tilt to 0° (t)") { app.resetTilt() }
            } else {
                hint("U", "Next undecided", "Find the next undecided photo, wrapping around") { app.jumpToRemaining() }
                hint("C", "Crop", "Adjust crop and tilt") { app.enterCropMode() }
                hint("⌘Z", "Undo", "Undo the last edit") { app.undo() }
                    .disabled(!app.canUndoEdit)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .disabled(app.bulkOperation != nil)
    }

    private var otherHints: some View {
        HStack(spacing: Metric.radiusBadge) {
            if app.cropMode {
                hint("⏎", "apply", "Save the crop and leave crop mode (Enter)") { app.commitCrop() }
                hint("esc", "cancel", "Discard the crop changes (Esc)") { app.cancelCrop() }
            } else {
                hint("O", "Preview", "Open in Preview") { app.openInPreview() }
                hint("?", "Controls", "Show all shortcuts") { app.modal = .help }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .disabled(app.bulkOperation != nil)
    }

    /// The shortest set, for the narrowest windows.
    private var essentialHints: some View {
        HStack(spacing: Metric.radiusBadge) {
            if app.cropMode {
                hint("⏎", "apply", "Save the crop and leave crop mode (Enter)") { app.commitCrop() }
                hint("esc", "cancel", "Discard the crop changes (Esc)") { app.cancelCrop() }
            } else {
                hint("?", "Controls", "Show all shortcuts") { app.modal = .help }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .disabled(app.bulkOperation != nil)
    }

    /// Where the photos come from and how much is left to cull.
    private var inbox: some View {
        let undecided = app.sessions.reduce(0) { $0 + max(0, $1.total - $1.keep - $1.reject) }
        let sessions = app.sessions.count
        return HStack(spacing: 6) {
            if loader.isLoading {
                ProgressView().controlSize(.mini).scaleEffect(0.55)
            }
            Image(systemName: app.isHomeServer ? "server.rack" : "internaldrive")
                .font(Typo.iconTiny)
            Text(librarySource)
                .font(app.isHomeServer ? Typo.caption.weight(.medium) : Typo.mono)
                .lineLimit(1)
                .truncationMode(.head)
                .layoutPriority(-1)
            Text("·").foregroundStyle(Palette.tertiary)
            Text(app.sessionListState.notice ?? "\(sessions) \(sessions == 1 ? "session" : "sessions")")
                .font(Typo.number)
                .fixedSize()
            if undecided > 0 {
                Text("·").foregroundStyle(Palette.tertiary)
                Text("\(undecided.formatted()) to cull")
                    .font(Typo.number)
                    .foregroundStyle(Palette.label)
                    .fixedSize()
            }
        }
        .font(Typo.caption)
        .foregroundStyle(Palette.secondary)
        .help(libraryTip(sessions: sessions, undecided: undecided))
    }

    /// The Home Server's short host name, or this Mac's inbox folder.
    private var librarySource: String {
        app.isHomeServer ? HomeServerSettings.shared.hostName
                         : PCConfig.abbreviateHome(app.cfg.paths.inbox)
    }

    private func libraryTip(sessions: Int, undecided: Int) -> String {
        let source = app.isHomeServer
            ? "Culling the Home Server at \(HomeServerSettings.shared.server).\n"
                + "Photos stream from the server; previews are cached on this Mac."
            : "Culling this Mac's library: \(PCConfig.abbreviateHome(app.cfg.paths.inbox))"
        if let notice = app.sessionListState.notice { return source + "\n" + notice }
        return source + "\n\(sessions) sessions, \(undecided) photos still undecided."
    }

    private func hint(_ key: String, _ label: String, _ tip: String,
                      _ run: @escaping () -> Void) -> some View {
        StatusHintButton(key: key, label: label, tip: tip, run: run)
            .disabled(app.commandMode)
    }
}

/// One status-bar hint as a plain button: Keycap + label, hover background.
private struct StatusHintButton: View {
    let key: String
    let label: String
    let tip: String
    let run: () -> Void

    @StateObject private var hover = ViewState(false)

    var body: some View {
        Button(action: run) {
            HStack(spacing: Metric.radiusBadge) {
                Keycap(key: key)
                Text(label)
                    .font(Typo.caption)
                    .foregroundStyle(Palette.secondary)
            }
            .padding(.horizontal, Metric.radiusBadge / 2)
            .frame(height: Metric.statusHeight)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: Metric.radiusBadge, style: .continuous)
                    .fill(hover.value ? Palette.hover : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hover.value = $0 }
        .help(tip)
        .accessibilityLabel(Text(tip))
    }
}

// MARK: - Toast

/// Lightweight confirmation that slides in and fades away.
struct ToastView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        if let toast = app.toast {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.keep)
                Text(toast)
                    .font(Typo.callout)
                    .foregroundStyle(Palette.label)
            }
            .padding(.horizontal, Metric.paneInset)
            .padding(.vertical, 6)
            .background(
                Capsule(style: .continuous).fill(Surface.floating)
            )
            .overlay(Capsule(style: .continuous).strokeBorder(Palette.separator, lineWidth: 0.5))
            .shadowMedium()
            .padding(.bottom, Metric.floatingBottom)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .allowsHitTesting(false)
            .animation(Motion.normal, value: toast)
        }
    }
}

// MARK: - Command bar

/// Vim-style `:` command entry. Floats over the content, dismissed with Esc.
struct CommandBar: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        VStack {
            Spacer()
            HStack(spacing: 6) {
                Text(":").foregroundStyle(Palette.accent)
                Text(app.commandBuffer).foregroundStyle(Palette.label)
                Rectangle()
                    .fill(Palette.accent)
                    .frame(width: 1.5, height: 14)
                    .opacity(0.9)
                Spacer(minLength: 40)
                Text("⏎ run · esc cancel")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.tertiary)
            }
            .font(Typo.body)
            .padding(.horizontal, Metric.paneInset)
            .frame(height: 32)
            .frame(maxWidth: 460)
            .background(RoundedRectangle(cornerRadius: Metric.radiusCard, style: .continuous)
                .fill(Surface.floating))
            .overlay(RoundedRectangle(cornerRadius: Metric.radiusCard, style: .continuous)
                .strokeBorder(Palette.separator, lineWidth: 0.5))
            .shadowMedium()
            .padding(.bottom, Metric.floatingBottom)
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }
}
