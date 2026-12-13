import SwiftUI
import PhotoCullCore

/// What the toolbar shows about the Home Server connection: whether the event
/// stream is live, how far the spool upload is, and what is still queued.
struct ServerStatus: Equatable {
    /// An event stream is connected, so the host is reachable right now.
    var live: Bool
    /// Files verified on the server / declared, over spool sessions still uploading.
    var uploaded: Int
    var files: Int
    /// Spool sessions whose upload stopped (a missing or tampered spool file).
    var paused: Int
    /// Decisions and edits the server has not acknowledged yet.
    var unsynced: Int

    var uploading: Bool { uploaded < files }
}

/// The Home Server status capsule in the toolbar. Hidden in Local mode.
struct ServerStatusBadge: View {
    @EnvironmentObject var app: AppState
    let status: ServerStatus

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(status.live ? Palette.keep : Palette.warning)
                .frame(width: 7, height: 7)
            if status.paused > 0 {
                Label("Upload paused", systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(Palette.reject)
            } else if status.uploading {
                ProgressView(value: Double(status.uploaded), total: Double(status.files))
                    .progressViewStyle(.circular)
                    .controlSize(.mini)
                Text("\(status.uploaded)/\(status.files)")
                    .font(Typo.number)
            } else if !status.live {
                Text("Offline")
            } else if status.unsynced > 0 {
                Text("\(status.unsynced) unsynced")
            } else {
                Text(app.sessionListState.notice ?? "Synced")
            }
            if let queue = app.immichQueue, queue.pending + queue.failed > 0 {
                Text("Immich \(queue.pending)")
                    .font(Typo.number)
                    .foregroundStyle(queue.failed > 0 ? Palette.reject : Palette.secondary)
            }
        }
        .font(Typo.callout)
        .foregroundStyle(Palette.secondary)
        .padding(.horizontal, 8)
        .help(tooltip)
    }

    private var tooltip: String {
        var lines = [status.live ? "Home Server: connected"
                                 : "Home Server: offline, reconnecting. Your edits are kept and sent once it answers."]
        if status.uploading { lines.append("Uploading photos: \(status.uploaded) of \(status.files)") }
        if status.paused > 0 {
            lines.append("\(status.paused) session upload(s) paused. See Settings ▸ Home Server.")
        }
        if status.unsynced > 0 { lines.append("\(status.unsynced) change(s) not yet on the server") }
        if let queue = app.immichQueue {
            lines.append("Immich: \(queue.pending) waiting, \(queue.failed) failed")
        }
        return lines.joined(separator: "\n")
    }
}
