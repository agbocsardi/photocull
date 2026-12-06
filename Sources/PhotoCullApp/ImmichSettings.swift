import SwiftUI
import PhotoCullCore

// ImmichSettings.swift — the "Immich" section at the bottom of Settings ▸
// Finalize (docs/REMOTE-CULL.md §10).
//
// Everything here edits `ImmichUploads` directly: the address and key are not
// part of config.toml, so the settings draft/Apply flow does not apply. The
// section is read-only in fixture mode and unavailable once Server sync is
// configured, because then the home server's Finalize owns the hand-off.

struct ImmichSettingsSection: View {
    @ObservedObject private var immich = ImmichUploads.shared
    @ObservedObject private var sync = ServerSync.shared
    let readOnly: Bool

    private struct Draft {
        var server = ""
        var apiKey = ""
    }
    @StateObject private var draft = ViewState(Draft())

    var body: some View {
        VStack(alignment: .leading, spacing: Metric.elementGap) {
            Divider()
            config
            if readOnly {
                Text("Unavailable in disposable fixture mode.")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.tertiary)
            } else if sync.configured {
                Label("Your home server sends keepers to Immich after its own Finalize "
                      + "(photocull-serve --immich-url). Mac uploads are off while Server sync is configured.",
                      systemImage: "server.rack")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                addressFields
            }
        }
        .textFieldStyle(.roundedBorder)
        .onAppear { draft.value.server = immich.server }
    }

    private var config: some View {
        VStack(alignment: .leading, spacing: Metric.elementGap / 2) {
            Text("Immich").font(Typo.headline).foregroundStyle(Palette.label)
            Text("After Finalize, send this session’s keepers (JPG and RAW originals) to "
                 + "your own Immich. A keeper you cropped, tilted or rotated goes as its edited "
                 + "JPG instead of the original JPG. Nothing is deleted or moved.")
                .font(Typo.caption)
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The queued dates that are not the one the pass is uploading right now.
    private var waiting: [String] {
        immich.pending.filter { $0 != immich.uploading }
    }

    private var addressFields: some View {
        VStack(alignment: .leading, spacing: Metric.elementGap) {
            TextField("Immich server URL", text: $draft.value.server,
                      prompt: Text("http://127.0.0.1:2283"))
                .font(Typo.body)
                .disabled(immich.busy)
            SecureField("Immich API key", text: $draft.value.apiKey)
                .font(Typo.body)
                .disabled(immich.busy)
                .help("Create a key in Immich under Account Settings → API Keys with asset.upload.")
            HStack(spacing: Metric.elementGap) {
                Button("Save") {
                    if immich.save(server: draft.value.server, apiKey: draft.value.apiKey) {
                        draft.value.apiKey = ""
                    }
                }
                .disabled(immich.busy
                    || draft.value.server.isEmpty || draft.value.apiKey.isEmpty)
                Button("Test Connection") {
                    Task { await immich.testConnection(draft.value.server) }
                }
                .disabled(immich.busy || (draft.value.server.isEmpty && immich.server.isEmpty))
                if immich.configured || !immich.server.isEmpty {
                    Button("Disconnect") { immich.disconnect(); draft.value = Draft() }
                        .disabled(immich.busy)
                }
                if !immich.pending.isEmpty {
                    Button("Retry") { immich.retryPending() }
                        .disabled(immich.busy)
                }
            }
            if !immich.server.isEmpty {
                Text("Saved server: \(immich.server)")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.secondary)
                    .textSelection(.enabled)
            }
            if let note = immich.testNote {
                Text(note)
                    .font(Typo.caption)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(immich.status)
                .font(Typo.callout)
                .foregroundStyle(Palette.secondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            if let uploading = immich.uploading {
                Text("Uploading: \(uploading)")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.secondary)
            }
            if !waiting.isEmpty {
                Text("Waiting to retry: \(waiting.joined(separator: ", "))")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !immich.dropped.isEmpty {
                Text("Skipped: " + immich.dropped.joined(separator: "; "))
                    .font(Typo.caption)
                    .foregroundStyle(Palette.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if LibraryMode.current != .real {
                Text("DEV library only. In a development build Immich must run on this Mac "
                     + "(127.0.0.1, ::1 or localhost); other addresses are refused.")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("The API key is stored in your Keychain, not in config.toml. "
                 + "Ping proves the server answers; uploading also needs asset.upload.")
                .font(Typo.caption)
                .foregroundStyle(Palette.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
