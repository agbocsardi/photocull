import SwiftUI
import AppKit
import PhotoCullCore

/// Sidebar: the list of inbox sessions. Uses native sidebar row styling —
/// subtle hover, quiet selection, no heavy borders.
struct SessionsPane: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        VStack(spacing: 0) {
            SectionHeader(text: "Sessions", number: 1,
                          focused: app.focusedPane == .sessions,
                          trailing: { trailing })

            if !app.sessions.isEmpty {
                Picker("Sessions", selection: Binding(get: { app.filter }, set: app.selectFilter)) {
                    ForEach(SessionFilter.allCases, id: \.self) { filter in
                        Text(filter.label).tag(filter)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .padding(.horizontal, Metric.elementGap)
                .padding(.bottom, Metric.elementGap)
                .help("Filter sessions (Tab when Sessions has focus)")
            }

            if app.visibleSessions.isEmpty {
                if app.sessions.isEmpty {
                    NoSessionsState()
                } else {
                    FilteredSessionsState(filterLabel: app.filter.label)
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(app.visibleSessions) { row in
                                SessionRowView(row: row)
                            }
                        }
                        .padding(.horizontal, 4)
                        .padding(.bottom, Metric.elementGap)
                    }
                    .onChange(of: app.cursorDate) { _, new in
                        guard let new else { return }
                        withAnimation(Motion.fast) { proxy.scrollTo(new, anchor: .center) }
                    }
                }
            }
        }
        .background { if app.currentPair == nil { Palette.paper } else { Rectangle().fill(Surface.chrome) } }
    }

    private var trailing: some View {
        HStack(spacing: 6) {
            if !app.selectedDates.isEmpty {
                Button {
                    withAnimation(Motion.fast) { app.clearSelection() }
                } label: {
                    Text("\(app.selectedDates.count) ✕")
                        .font(Typo.caption.weight(.semibold))
                        .foregroundStyle(Palette.warning)
                }
                .buttonStyle(.plain)
                .help("Clear selection (Esc)")
            }
            Button { app.beginIngest() } label: {
                Image(systemName: "plus.circle.fill").font(Typo.iconMedium)
                    .foregroundStyle(Palette.accent)
            }
            .buttonStyle(.plain)
            .help("Ingest photos from a card or folder (⌘⇧I)")
            .accessibilityLabel("Ingest photos")
        }
    }
}

/// No sessions at all: the friendly first-run state — what to do first, and
/// where the inbox lives. Ingest and Settings are both one click away.
private struct NoSessionsState: View {
    @EnvironmentObject var app: AppState

    /// Where new sessions will appear: the Home Server, or this Mac's inbox.
    private var inboxPath: String {
        app.isHomeServer ? "Home Server: \(HomeServerSettings.shared.hostName)"
                         : PCConfig.abbreviateHome(app.cfg.paths.inbox)
    }

    var body: some View {
        VStack(spacing: Metric.elementGap + 2) {
            if app.sessionListState == .loading {
                ProgressView("Loading sessions…")
                    .controlSize(.small)
            } else {
                let failed = app.sessionListState == .failed
                Image(systemName: failed ? "exclamationmark.triangle" : "leaf.fill")
                    .font(Typo.iconLarge)
                    .foregroundStyle(failed ? Palette.warning : Palette.moss)
                    .accessibilityHidden(true)
                Text(failed ? "Sessions unavailable" : "Sessions appear here by capture date.")
                    .font(Typo.callout)
                    .foregroundStyle(Palette.secondary)
                    .multilineTextAlignment(.center)
                if failed && app.client != nil {
                    Button("Try again") { app.reloadLibrary() }
                        .tint(Palette.moss)
                }
            }
            SettingsLink { Label("Settings…", systemImage: "gearshape") }
            Text(inboxPath)
                .font(Typo.mono)
                .foregroundStyle(Palette.tertiary)
                .lineLimit(1)
                .truncationMode(.head)
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Metric.sectionGap)
    }


}

/// Sessions exist, but the filter hides them all: short message plus a
/// one-click way back to the full list.
private struct FilteredSessionsState: View {
    @EnvironmentObject var app: AppState
    let filterLabel: String

    var body: some View {
        VStack(spacing: Metric.elementGap + 2) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(Typo.iconLarge)
                .foregroundStyle(Palette.moss)
                .accessibilityHidden(true)
            Text("No sessions match “\(filterLabel)”.")
                .font(Typo.title3)
                .foregroundStyle(Palette.label)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            Button("Show all sessions") { app.selectFilter(.all) }
                .buttonStyle(ToolbarButtonStyle())
                .help("Clear the session filter (Tab cycles it when Sessions is focused)")
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Metric.sectionGap)
    }
}

/// One session row. Selection is quiet — a soft fill plus a bold date — as in
/// native sidebars, rather than a loud colour block.
private struct SessionRowView: View {
    @EnvironmentObject var app: AppState
    let row: SessionRow

    @StateObject private var hover = ViewState(false)

    private var isCursor: Bool { app.cursorDate == row.date }
    private var isActive: Bool { app.activeDate == row.date }
    private var isSelected: Bool { app.selectedDates.contains(row.date) }
    private var undecided: Int { row.total - row.keep - row.reject }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                app.toggleSelection(row.date)
            } label: {
                ZStack {
                    if showsSelectionControl {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(Typo.title2)
                            .foregroundStyle(isSelected ? Palette.accent : Palette.secondary)
                    } else if row.status == .complete {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.keep)
                    } else {
                        Circle().stroke(Palette.quaternary, lineWidth: 3)
                        Circle().trim(from: 0, to: row.progress)
                            .stroke(Palette.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                }
                .frame(width: 16, height: 16)
                .padding(3).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help(isSelected ? "Remove from multi-session selection" : "Select for multi-session finalize")
            .accessibilityLabel(isSelected ? "Deselect \(row.date)" : "Select \(row.date) for finalize")

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Text(displayDate).font(Typo.headline)
                    Spacer(minLength: 0)
                    if row.cropped > 0 {
                        Image(systemName: "crop").font(Typo.iconTiny)
                            .help("\(row.cropped) cropped")
                    }
                    Text("\(row.total)").font(Typo.number)
                        .foregroundStyle(Palette.secondary)
                        .help("Total photos")
                }
                HStack(spacing: 6) {
                    if row.total == 0 { Text("Empty") }
                    else if row.status == .complete { Text("Done") }
                    else { Text("\(undecided) left") }
                    Spacer(minLength: 0)
                    if row.keep > 0 { count(row.keep, symbol: "checkmark", tint: Palette.keep) }
                    if row.reject > 0 { count(row.reject, symbol: "xmark", tint: Palette.reject) }
                }
                .font(Typo.number).foregroundStyle(Palette.secondary)
            }
            .lineLimit(1)
        }
        .padding(.horizontal, Metric.elementGap)
        .padding(.vertical, 10)
        .frame(minHeight: Metric.sidebarRow)
        .background(
            RoundedRectangle(cornerRadius: Metric.radiusButton, style: .continuous)
                .fill(fill)
        )
        .contentShape(Rectangle())
        .onHover { hover.value = $0 }
        .onTapGesture { handleRowClick() }
        .help("\(row.date) — click to open, ⌘-click to select for multi-finalize")
        .contextMenu {
            Button("Open") { app.open(date: row.date) }
            Button("Finalize…") { app.beginFinalize(date: row.date) }
            Divider()
            Button(isSelected ? "Deselect" : "Select for Multi-Finalize") {
                app.toggleSelection(row.date)
            }
            if row.total == 0, !app.isHomeServer {
                Divider()
                Button("Remove Empty Sessions…") { app.beginRemoveEmptySessions(date: row.date) }
                    .disabled(!app.canRemoveEmptySessions)
                    .help("Remove finalized session folders that hold only their sidecar")
            }
        }
    }

    private static let dateParser: DateFormatter = {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        return parser
    }()
    private static var formattedDates: [String: String] = [:]

    private var displayDate: String {
        if let cached = Self.formattedDates[row.date] { return cached }
        let formatted: String
        if let date = Self.dateParser.date(from: row.date),
           Self.dateParser.string(from: date) == row.date {
            formatted = date.formatted(.dateTime.day().month(.abbreviated).year())
        } else {
            formatted = row.date
        }
        if Self.formattedDates.count > 512 { Self.formattedDates.removeAll(keepingCapacity: true) }
        Self.formattedDates[row.date] = formatted
        return formatted
    }

    private func count(_ value: Int, symbol: String, tint: Color) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol).font(Typo.iconTiny.bold()).foregroundStyle(tint)
            Text("\(value)")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(symbol == "checkmark" ? "\(value) kept" : "\(value) rejected")
    }

    /// Mouse parity with the keyboard: a plain click opens the session (Enter),
    /// ⌘-click toggles it in the multi-finalize selection (Space) — the native
    /// macOS multi-select idiom.
    private func handleRowClick() {
        let mods = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command) {
            withAnimation(Motion.fast) { app.toggleSelection(row.date) }
        } else if row.date == app.activeDate {
            app.cursorDate = row.date
        } else {
            app.open(date: row.date)
        }
    }

    private var showsSelectionControl: Bool {
        isSelected || hover.value || !app.selectedDates.isEmpty
    }

    private var fill: Color {
        if isActive { return Palette.accent.opacity(0.16) }
        if isCursor { return Palette.quaternary.opacity(0.28) }
        if hover.value { return Palette.quaternary.opacity(0.16) }
        return .clear
    }
}
