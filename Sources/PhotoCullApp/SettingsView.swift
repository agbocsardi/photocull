import SwiftUI
import AppKit
import PhotoCullCore

// SettingsView.swift — the real macOS settings window (Settings scene, ⌘,).
//
// Edits land in a draft; the window shows validate() problems inline, and
// Apply saves through AppState.updateConfig, which creates missing folders,
// writes the config file and reloads the library. In fixture mode the draft is
// read-only; updateConfig also refuses fixture mode and running bulk work.

/// Draft state for the settings window: the three paths, the two editable
/// extension lists (kept as text until parsed) and the finalize options.
@MainActor
private final class SettingsDraft: ObservableObject {
    @Published var inbox: String
    @Published var archive: String
    @Published var exports: String
    @Published var rawText: String
    @Published var jpgText: String
    @Published var exportJPGs: Bool
    @Published var cropExport: String

    init(cfg: PCConfig) {
        inbox = cfg.paths.inbox
        archive = cfg.paths.archive
        exports = cfg.paths.dump
        rawText = cfg.files.rawExtensions.joined(separator: ", ")
        jpgText = cfg.files.jpgExtensions.joined(separator: ", ")
        exportJPGs = cfg.finalize.exportJPGs
        cropExport = cfg.finalize.cropExport
    }

    /// Reset every field from a configuration (Revert / first show).
    func adopt(_ cfg: PCConfig) {
        inbox = cfg.paths.inbox
        archive = cfg.paths.archive
        exports = cfg.paths.dump
        rawText = cfg.files.rawExtensions.joined(separator: ", ")
        jpgText = cfg.files.jpgExtensions.joined(separator: ", ")
        exportJPGs = cfg.finalize.exportJPGs
        cropExport = cfg.finalize.cropExport
    }

    /// The configuration the draft currently describes.
    var config: PCConfig {
        PCConfig(paths: PathsConfig(inbox: inbox.trimmingCharacters(in: .whitespacesAndNewlines),
                                    archive: archive.trimmingCharacters(in: .whitespacesAndNewlines),
                                    dump: exports.trimmingCharacters(in: .whitespacesAndNewlines)),
                 files: FilesConfig(rawExtensions: Self.parseExtensions(rawText),
                                    jpgExtensions: Self.parseExtensions(jpgText)),
                 finalize: FinalizeConfig(exportJPGs: exportJPGs, cropExport: cropExport))
    }

    /// Comma-separated text to an uppercase, dot-free, de-duplicated list.
    static func parseExtensions(_ text: String) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for piece in text.split(whereSeparator: { $0 == "," || $0.isWhitespace }) {
            let ext = piece.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                .trimmingCharacters(in: .whitespaces).uppercased()
            if !ext.isEmpty, !seen.contains(ext) { seen.insert(ext); out.append(ext) }
        }
        return out
    }
}

/// Thin root: feeds the app's current config into the settings tabs.
struct SettingsRoot: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        SettingsView(cfg: app.cfg)
    }
}

struct SettingsView: View {
    @EnvironmentObject var app: AppState
    @StateObject private var draft: SettingsDraft

    init(cfg: PCConfig) {
        _draft = StateObject(wrappedValue: SettingsDraft(cfg: cfg))
    }

    private var changed: Bool { draft.config != app.cfg }
    private var readOnly: Bool { app.fixtureMode }

    private var applyDisabled: Bool {
        readOnly || app.bulkOperation != nil || !changed || !draft.config.validate().isEmpty
    }

    /// The page picked while this Mac's own library is open: the Home Server
    /// page is also where a server is set up, before any switch.
    @State private var localPage: LibraryPage = .local
    @ObservedObject private var homeServer = HomeServerSettings.shared

    enum LibraryPage: Hashable { case local, homeServer }

    /// The page follows the *adopted* mode (`app.isHomeServer`, set only when a
    /// client swap completed), never the requested one: a refused or pending
    /// switch cannot show one library's controls while the other is open.
    private var page: Binding<LibraryPage> {
        Binding(
            get: { app.isHomeServer ? .homeServer : localPage },
            set: { wanted in
                if app.isHomeServer {
                    // Leaving the Home Server is a switch request; the page
                    // moves when the swap completes.
                    if wanted == .local { homeServer.setEnabled(false) }
                } else {
                    localPage = wanted
                }
            })
    }

    /// This Mac's library settings may be edited: it is the adopted library and
    /// no switch to the Home Server is requested.
    private var localEditable: Bool { !app.isHomeServer && !homeServer.enabled }

    var body: some View {
        VStack(spacing: 0) {
            // docs/ARCHITECTURE.md §4.3: one mutually exclusive Library choice.
            // Each mode shows only its own settings, so a Home Server window
            // cannot edit this Mac's folders, exports, Immich or phone server.
            Picker("Library", selection: page) {
                Text("Local Library").tag(LibraryPage.local)
                Text("Home Server").tag(LibraryPage.homeServer)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 280)
            .padding(.top, Metric.elementGap)
            .disabled(readOnly)
            .help("Cull this Mac’s own library, or a library on your Home Server.")
            TabView {
                if page.wrappedValue == .local, localEditable {
                    FoldersTab(draft: draft, readOnly: readOnly)
                        .tabItem { Label("Folders", systemImage: "folder") }
                    FilesTab(draft: draft, readOnly: readOnly)
                        .tabItem { Label("Files", systemImage: "photo") }
                    FinalizeTab(draft: draft, readOnly: readOnly)
                        .tabItem { Label("Finalize", systemImage: "checkmark.circle") }
                    RemoteCullPanel(remote: .shared)
                        .tabItem { Label("Share with phone", systemImage: "iphone") }
                } else if page.wrappedValue == .local {
                    // A switch away from this Mac's library is still pending.
                    Text("Switching libraries…")
                        .font(Typo.body)
                        .foregroundStyle(Palette.secondary)
                        .tabItem { Label("Library", systemImage: "arrow.triangle.2.circlepath") }
                } else {
                    HomeServerPanel()
                        .tabItem { Label("Home Server", systemImage: "server.rack") }
                }
                GeneralTab(draft: draft, readOnly: readOnly, localEditable: localEditable)
                    .tabItem { Label("General", systemImage: "gearshape") }
            }
            Divider().overlay(Palette.separator)
            footer
        }
        .frame(width: 560, height: 500)
        .background(Palette.window)
        // Back on this Mac's library after a completed swap: show its settings.
        .onChange(of: app.isHomeServer) { _, on in if !on { localPage = .local } }
    }

    /// Problems from the draft, then the shared action row.
    private var footer: some View {
        VStack(alignment: .leading, spacing: Metric.elementGap / 2) {
            ForEach(draft.config.validate(), id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Metric.elementGap) {
                if readOnly {
                    Text("The configuration is read-only in fixture mode.")
                        .font(Typo.caption)
                        .foregroundStyle(Palette.tertiary)
                }
                Spacer(minLength: 0)
                // config.toml describes this Mac's library only: nothing to
                // apply while a Home Server is (or is becoming) the library.
                if localEditable {
                    Button("Revert") { draft.adopt(app.cfg) }
                        .disabled(!changed)
                        .help("Discard unapplied changes.")
                    Button("Apply") {
                        if app.updateConfig(draft.config) { draft.adopt(app.cfg) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(applyDisabled)
                    .help("Save settings and reload the library. Missing folders are created.")
                }
            }
        }
        .padding(Metric.sheetPadding)
    }
}

// MARK: - Home Server

/// Local Library vs. Home Server (docs/ARCHITECTURE.md §4.2, §4.3): the server
/// address and token, the full-res JPG cache cap, the spool and the switch that
/// decides which library this window culls. The server itself (health probe,
/// spool reads) reaches this panel through closures `HomeServerSettings` holds
/// and the entry point installs, because the panel cannot link PhotoCullHost.
private struct HomeServerPanel: View {
    @ObservedObject private var settings = HomeServerSettings.shared

    private struct Draft {
        var server = ""
        var token = ""
    }
    @State private var draft = Draft()
    @State private var busy = false
    @State private var spoolNote: String?

    private var readOnly: Bool { LibraryMode.current == .fixture }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Metric.sectionGap) {
                header
                if readOnly {
                    Label(HomeServerSettings.fixtureNote, systemImage: "exclamationmark.triangle")
                        .font(Typo.callout)
                        .foregroundStyle(Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    addressFields
                    modeSwitch
                    cacheCap
                    spoolSection
                    // The server's own Immich queue (`/api/immich/*`).
                    if settings.enabled { ImmichQueueSection() }
                    if settings.configured {
                        Button("Disconnect") {
                            settings.disconnect()
                            draft = Draft()
                            spoolNote = nil
                        }
                        .help("Forget the server address and token. This Mac goes back to its own library.")
                    }
                    if LibraryMode.current != .real {
                        Text("DEV library only. A development build accepts an https address, "
                             + "or http://127.0.0.1:<port> for a server on this Mac; other "
                             + "addresses are refused.")
                            .font(Typo.caption)
                            .foregroundStyle(Palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(Metric.sheetPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .textFieldStyle(.roundedBorder)
        .onAppear {
            draft.server = settings.server
            Task { await settings.refreshSpool() }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Metric.elementGap / 2) {
            Text("Home Server").font(Typo.headline).foregroundStyle(Palette.label)
            Text("Cull a library that lives on your Linux Home Server instead of this Mac. "
                 + "The server owns the photos; this Mac copies SD cards into a local spool, "
                 + "culls them while they upload, and keeps a bounded cache of full-res JPGs "
                 + "for instant 1:1 zoom.")
                .font(Typo.caption)
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var addressFields: some View {
        VStack(alignment: .leading, spacing: Metric.elementGap / 2) {
            Text("Server and Token").font(Typo.headline).foregroundStyle(Palette.label)
            TextField("Home Server URL", text: $draft.server,
                      prompt: Text("https://home.example.ts.net"))
                .font(Typo.mono)
            SecureField("Home Server token", text: $draft.token)
                .font(Typo.body)
                .help("The bearer token photocull-serve was started with.")
            HStack(spacing: Metric.elementGap) {
                Button(busy ? "Testing…" : "Save & Test") {
                    busy = true
                    Task {
                        if settings.save(server: draft.server, token: draft.token) {
                            draft.token = ""
                            draft.server = settings.server
                            await settings.test()
                        }
                        busy = false
                    }
                }
                .disabled(busy || draft.server.isEmpty || draft.token.isEmpty)
                .help("Save the address and token to the Keychain, then ask the server for /api/health.")
                if settings.configured {
                    Text("Saved server: \(settings.server)")
                        .font(Typo.caption)
                        .foregroundStyle(Palette.secondary)
                        .textSelection(.enabled)
                }
            }
            if let note = settings.note {
                Text(note)
                    .font(Typo.caption)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(settings.verified ? "Verified in this run." : settings.status)
                .font(Typo.callout)
                .foregroundStyle(Palette.secondary)
            Text("The token is stored in your Keychain, not in config.toml. "
                 + "Save & Test proves the server answers and speaks API 2.")
                .font(Typo.caption)
                .foregroundStyle(Palette.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var modeSwitch: some View {
        VStack(alignment: .leading, spacing: Metric.elementGap / 2) {
            Toggle("Use the Home Server", isOn: Binding(get: { settings.enabled },
                                                       set: { settings.setEnabled($0) }))
                .font(Typo.body)
                .disabled(!settings.canSwitch && !settings.enabled)
                .help("With this on, PhotoCull culls the Home Server’s library and hides this Mac’s folders, "
                      + "Immich uploader and phone server.")
            Text(settings.enabled
                 ? "This window culls the Home Server’s library."
                 : "This window culls this Mac’s own library.\n"
                   + "Folders, the Mac’s Immich uploader and Cull from phone come back when you turn this off.")
                .font(Typo.caption)
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var cacheCap: some View {
        VStack(alignment: .leading, spacing: Metric.elementGap / 2) {
            Text("Full-Res JPG Cache").font(Typo.headline).foregroundStyle(Palette.label)
            Stepper(value: Binding(get: { settings.cacheGB }, set: { settings.setCacheGB($0) }),
                    in: HomeServerSettings.cacheRange) {
                Text("\(settings.cacheGB) GB").font(Typo.body)
            }
            .frame(width: 170, alignment: .leading)
            Text("Verified full-res JPGs stay here for instant 1:1 zoom. Newer shoots are kept and "
                 + "older ones age out; a JPG that is gone is fetched from the server on demand. "
                 + "RAWs are deleted from the spool as soon as the server verifies them.")
                .font(Typo.caption)
                .foregroundStyle(Palette.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var spoolSection: some View {
        VStack(alignment: .leading, spacing: Metric.elementGap / 2) {
            HStack(spacing: Metric.elementGap) {
                Text("Spool").font(Typo.headline).foregroundStyle(Palette.label)
                Spacer(minLength: 0)
                Button("Refresh") { Task { await settings.refreshSpool() } }
                    .disabled(!settings.enabled)
                    .help("Read the spool again from the Home Server client.")
            }
            if settings.spool.isEmpty {
                Text(settings.enabled ? "Nothing is waiting to upload."
                                      : "No spool: this Mac is not culling a Home Server.")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.tertiary)
            } else {
                ForEach(settings.spool) { row in
                    spoolRow(row)
                }
            }
            if let spoolNote {
                Text(spoolNote)
                    .font(Typo.caption)
                    .foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func spoolRow(_ row: HomeServerSpoolRow) -> some View {
        VStack(alignment: .leading, spacing: Metric.elementGap / 4) {
            HStack(spacing: Metric.elementGap) {
                Text(row.date)
                    .font(Typo.mono)
                    .foregroundStyle(Palette.label)
                Text("\(row.uploaded)/\(row.files) files uploaded")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.secondary)
                Spacer(minLength: 0)
                if row.pausedReason != nil {
                    Button("Resume") {
                        Task { spoolNote = await settings.resumeSpoolSession(id: row.id) }
                    }
                    .help("Re-check the spool files and carry on uploading this session.")
                }
            }
            if let reason = row.pausedReason {
                Text("Paused: \(reason)")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Folders

private struct FoldersTab: View {
    @ObservedObject var draft: SettingsDraft
    var readOnly: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Metric.sectionGap) {
                Label("PhotoCull uses the new folder without moving or renaming existing files.",
                      systemImage: "info.circle")
                    .font(Typo.callout)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                FolderRow(title: "Inbox",
                          explanation: "Sessions are stored here in folders by date.",
                          path: $draft.inbox, readOnly: readOnly)
                FolderRow(title: "Archive",
                          explanation: "Keepers move here when you finalize.",
                          path: $draft.archive, readOnly: readOnly)
                FolderRow(title: "Exports",
                          explanation: "When export is on, JPG copies of keepers go into dated folders here.",
                          path: $draft.exports, readOnly: readOnly)
            }
            .padding(Metric.sheetPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct FolderRow: View {
    let title: String
    let explanation: String
    @Binding var path: String
    var readOnly: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Metric.elementGap / 2) {
            HStack(spacing: Metric.elementGap) {
                Text(title).font(Typo.headline).foregroundStyle(Palette.label)
                Spacer(minLength: 0)
                Button("Choose…") { choose() }
                    .disabled(readOnly)
                    .help("Choose a different folder.")
                Button("Reveal") { reveal() }
                    .disabled(readOnly)
                    .help("Show the \(title.lowercased()) folder in Finder.")
            }
            Text(explanation)
                .font(Typo.caption)
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(PCConfig.abbreviateHome(path))
                .font(Typo.mono)
                .foregroundStyle(Palette.label)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url { path = url.path }
    }

    private func reveal() {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: PCConfig.expandHome(path))])
    }
}

// MARK: - Files

private struct FilesTab: View {
    @ObservedObject var draft: SettingsDraft
    var readOnly: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Metric.sectionGap) {
                Label("JPG and RAW files pair by filename, excluding the extension. Finalize moves both files to the archive or the Trash.",
                      systemImage: "link")
                    .font(Typo.callout)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ExtensionField(title: "RAW Extensions",
                               help: "RAW files to pair with JPGs.",
                               placeholder: "RAF, RW2, …", text: $draft.rawText, readOnly: readOnly)
                ExtensionField(title: "JPG Extensions",
                               help: "Files PhotoCull shows for review.",
                               placeholder: "JPG, JPEG", text: $draft.jpgText, readOnly: readOnly)
            }
            .padding(Metric.sheetPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ExtensionField: View {
    let title: String
    let help: String
    let placeholder: String
    @Binding var text: String
    var readOnly: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Metric.elementGap / 2) {
            Text(title).font(Typo.headline).foregroundStyle(Palette.label)
            TextField(placeholder, text: $text)
                .textFieldStyle(.roundedBorder)
                .font(Typo.mono)
                .disabled(readOnly)
                .help(help)
            Text("Separate extensions with commas. Case doesn’t matter: PhotoCull saves extensions in uppercase without dots.")
                .font(Typo.caption)
                .foregroundStyle(Palette.tertiary)
        }
    }
}

// MARK: - Finalize

private struct FinalizeTab: View {
    @ObservedObject var draft: SettingsDraft
    var readOnly: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Metric.sectionGap) {
                Toggle("Export Keeper JPG Copies", isOn: $draft.exportJPGs)
                    .font(Typo.body)
                    .disabled(readOnly)
                    .help("When off, Finalize archives keepers and moves rejects to the Trash without exporting copies.")
                VStack(alignment: .leading, spacing: Metric.elementGap / 2) {
                    Text("Default JPG Export").font(Typo.headline).foregroundStyle(Palette.label)
                    Picker("", selection: $draft.cropExport) {
                        Text("Apply Saved Crops")
                            .tag(FinalizeConfig.cropExportCrop)
                        Text("Full-Frame Copies")
                            .tag(FinalizeConfig.cropExportOriginal)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    .font(Typo.callout)
                    .disabled(readOnly)
                    Text("You can change this in the Finalize sheet. Crops apply only to copies.")
                        .font(Typo.caption)
                        .foregroundStyle(Palette.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ImmichSettingsSection(readOnly: readOnly)
                ImmichQueueSection()
            }
            .padding(Metric.sheetPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - General

private struct GeneralTab: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var draft: SettingsDraft
    var readOnly: Bool
    var localEditable: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Metric.sectionGap) {
                VStack(alignment: .leading, spacing: Metric.elementGap / 2) {
                    Text("Appearance").font(Typo.headline).foregroundStyle(Palette.label)
                    Picker("", selection: $app.appearance) {
                        ForEach(AppAppearance.allCases) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 220)
                    .help("Applies only to PhotoCull.")
                }
                VStack(alignment: .leading, spacing: Metric.elementGap / 2) {
                    Text("Configuration File").font(Typo.headline).foregroundStyle(Palette.label)
                    Text(PCConfig.configPath)
                        .font(Typo.mono)
                        .foregroundStyle(Palette.label)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: PCConfig.configPath)])
                    }
                    .disabled(readOnly)
                    .help("Select config.toml in Finder.")
                }
                Button("Restore Defaults") { draft.adopt(LibraryMode.current == .dev ? PCConfig.devDefaultConfig() : PCConfig.defaultConfig()) }
                    .disabled(readOnly || !localEditable)
                    .help("Restore the default configuration. Click Apply to save.")
            }
            .padding(Metric.sheetPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
