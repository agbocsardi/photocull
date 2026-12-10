import SwiftUI
import PhotoCullCore

// ImmichQueueStatus.swift — the Immich queue's depth, its failed rows and a
// Retry button (docs/ARCHITECTURE.md §3.1, §5).
//
// The queue belongs to whichever library this window culls: the Mac's own
// `ImmichUploader` in Local mode, the Home Server's `/api/immich/*` in Home
// Server mode. Both are Host types, and the headless checks compile app sources
// against PhotoCullCore only, so the entry point installs the reads as closures.

/// One failed upload, as the status row lists it. A photo's JPG and RAW are
/// separate queue rows with the same date and stem, so this is no identity:
/// the list keys rows by position.
struct ImmichQueueFailure: Equatable {
    var stem: String
    var date: String
    var lastError: String?
}

/// The queue as the last read saw it.
struct ImmichQueueSummary: Equatable {
    var pending: Int
    var failed: Int
    var failures: [ImmichQueueFailure]
}

/// Where AppState reads and retries the queue. `status` answers nil when the
/// library has no Immich uploader.
struct ImmichQueueSource {
    var status: () async throws -> ImmichQueueSummary?
    var retry: () async throws -> Int
}

/// Queue depth, the reasons the failed rows give and Retry. Hidden while the
/// library has no Immich uploader.
struct ImmichQueueSection: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let queue = app.immichQueue { content(queue) }
        }
        .onAppear { app.refreshImmichQueue() }
    }

    private func content(_ queue: ImmichQueueSummary) -> some View {
        VStack(alignment: .leading, spacing: Metric.elementGap / 2) {
            HStack(spacing: Metric.elementGap) {
                Text("Immich Queue").font(Typo.headline).foregroundStyle(Palette.label)
                Spacer(minLength: 0)
                Button("Refresh") { app.refreshImmichQueue() }
                    .help("Read the Immich queue again.")
                Button("Retry Failed") { app.retryImmich() }
                    .disabled(queue.failed == 0 || app.fixtureMode)
                    .help("Queue every failed upload again.")
            }
            Text("\(queue.pending) pending · \(queue.failed) failed")
                .font(Typo.callout)
                .foregroundStyle(queue.failed > 0 ? Palette.warning : Palette.secondary)
            ForEach(Array(queue.failures.prefix(5).enumerated()), id: \.offset) { _, item in
                Text("\(item.date)/\(item.stem): \(item.lastError ?? "failed")")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            if queue.failures.count > 5 {
                Text("+ \(queue.failures.count - 5) more")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.tertiary)
            }
        }
    }
}
