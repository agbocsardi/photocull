import Foundation
import PhotoCullCore
import SwiftUI

/// Settings and scheduling for the uploader. The application entry point
/// supplies the off-main implementation, like the embedded phone server.
@MainActor
final class ServerSync: ObservableObject {
    static let shared = ServerSync()
    private static let urlKey = "PhotoCull.sync.serverURL"

    typealias Pass = @Sendable (PCConfig, String, String, LibraryMode,
                               @escaping @Sendable (String) async -> Void) async throws -> SyncRunResult

    @Published private(set) var server = ""
    @Published private(set) var status = "Not configured"
    @Published private(set) var configured = false
    /// Per-session progress from the last successful pass in this run. The
    /// server is the only source of truth, so a failed or cancelled pass
    /// clears it instead of leaving a stale "safe to wipe" behind.
    @Published private(set) var statuses: [SyncSessionStatus] = []
    private var token = ""
    private var cfg: PCConfig?
    private var run: Pass?
    private var timer: Task<Void, Never>?
    private var task: Task<Void, Never>?
    private var invalidateTask: Task<Void, Never>?
    private var queued = false
    private var ingesting = false
    private var generation: UInt64 = 0
    /// Incremented whenever local edits, sidecar merges, or ingest invalidate
    /// the current wipe badges so an in-flight pass cannot publish stale ones.
    private var statusRevision: UInt64 = 0

    private var service: String? {
        switch LibraryMode.current {
        case .dev: return "local.photocull.sync.dev"
        case .real: return "local.photocull.sync.real"
        case .fixture: return nil
        }
    }

    func install(cfg: PCConfig, run: @escaping Pass) {
        guard let service, self.run == nil else { return }
        self.cfg = cfg
        self.run = run
        server = AppDefaults.store.string(forKey: Self.urlKey) ?? ""
        if !server.isEmpty { token = RemoteTokenStore.readKeychain(service: service) ?? "" }
        configured = !server.isEmpty && !token.isEmpty
        if !configured, !server.isEmpty { status = "Enter the server token again." }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { break }
                if self?.task == nil { self?.request() }
            }
        }
        request()
    }

    func updateConfig(_ cfg: PCConfig) {
        self.cfg = cfg
        generation &+= 1
        task?.cancel()
        statuses = []
        request()
    }

    func save(server: String, token: String) -> Bool {
        guard let service, run != nil else { return false }
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let origin = SyncStore.serverOrigin(server, mode: LibraryMode.current) else {
            status = "Enter an HTTPS origin without a path or pairing token."
            return false
        }
        guard token.utf8.count >= 32, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            status = "Enter the server’s bearer token."
            return false
        }
        guard RemoteTokenStore.writeKeychain(token, service: service) else {
            status = "Could not save the server token to your Keychain."
            return false
        }
        AppDefaults.store.set(origin.absoluteString, forKey: Self.urlKey)
        self.server = origin.absoluteString
        self.token = token
        configured = true
        status = "Checking server…"
        statuses = []
        generation &+= 1
        task?.cancel()
        request()
        return true
    }

    func disconnect() {
        guard let service else { return }
        generation &+= 1
        task?.cancel()
        queued = false
        statuses = []
        AppDefaults.store.removeObject(forKey: Self.urlKey)
        server = ""
        token = ""
        configured = false
        status = RemoteTokenStore.deleteKeychain(service: service)
            ? "Not configured" : "Disconnected; could not remove the token from your Keychain."
    }

    /// The last pass described the decisions and the folder as they were then.
    /// A local decision or edit, a phone write this app merged, or a
    /// folder-level operation (ingest, pair repair, finalize) can change what a
    /// wipe would lose, so the badge is withheld until a fresh pass reports
    /// again. Bursts — a run of keystrokes, undo — debounce into one pass.
    /// The server is the only source of truth, and only for the moment it
    /// answered, which is why nothing here keeps the old answer "just in case".
    func invalidateStatuses() {
        statusRevision &+= 1
        statuses = []
        guard configured else { return }
        invalidateTask?.cancel()
        invalidateTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.request()
        }
    }

    func setIngesting(_ active: Bool) {
        ingesting = active
        // Ingest is adding photos to session folders, so the last server
        // report no longer describes them: withhold "safe to wipe" until the
        // pass that runs afterwards reports again.
        if active {
            statusRevision &+= 1
            statuses = []
        }
        if !active, queued {
            queued = false
            request()
        }
    }

    func request() {
        let mode = LibraryMode.current
        guard configured, mode != .fixture, let cfg, let run else { return }
        if ingesting || task != nil { queued = true; return }
        let server = self.server
        let token = self.token
        let gen = self.generation
        let rev = self.statusRevision
        let report: @Sendable (String) async -> Void = { [weak self] text in
            guard !Task.isCancelled else { return }
            await self?.show(text, generation: gen)
        }
        task = Task.detached(priority: .utility) { [weak self] in
            let summary: String
            var sessions: [SyncSessionStatus] = []
            do {
                let result = try await run(cfg, server, token, mode, report)
                summary = result.summary
                sessions = result.sessions
            } catch {
                summary = "Sync paused: \(error.localizedDescription)"
            }
            let cancelled = Task.isCancelled
            await self?.finished(cancelled ? nil : summary,
                                 sessions: cancelled ? [] : sessions,
                                 generation: gen, statusRevision: rev)
        }
    }

    private func show(_ text: String, generation gen: UInt64) {
        if configured, gen == generation, task?.isCancelled == false, text != status { status = text }
    }

    private func finished(_ result: String?, sessions: [SyncSessionStatus],
                          generation gen: UInt64, statusRevision rev: UInt64) {
        task = nil
        if gen == generation {
            if rev == statusRevision {
                statuses = sessions.sorted { $0.date > $1.date }
            } else {
                statuses = []
                queued = true
            }
        }
        if configured, gen == generation, let result, result != status { status = result }
        if queued {
            queued = false
            request()
        }
    }

    func stop() {
        generation &+= 1
        queued = false
        timer?.cancel()
        invalidateTask?.cancel()
        task?.cancel()
    }
}

struct ServerSyncPanel: View {
    @ObservedObject var sync: ServerSync
    let fixture: Bool
    private struct Draft {
        var server = ""
        var token = ""
    }
    @StateObject private var draft = ViewState(Draft())

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Metric.elementGap) {
                Text("Sync to your home server").font(Typo.title3)
                Text("Upload previews first, then originals. The Mac keeps its copies.")
                    .font(Typo.callout).foregroundStyle(Palette.secondary)
                if fixture {
                    Text("Unavailable in disposable fixture mode.")
                } else {
                    TextField("Server URL", text: $draft.value.server, prompt: Text("https://<server>:8443"))
                    SecureField("Server token", text: $draft.value.token)
                    HStack {
                        Button("Save Connection") {
                            if sync.save(server: draft.value.server, token: draft.value.token) { draft.value.token = "" }
                        }
                        .disabled(draft.value.server.isEmpty || draft.value.token.isEmpty)
                        Button("Sync Now") { sync.request() }.disabled(!sync.configured)
                        if sync.configured || !sync.server.isEmpty {
                            Button("Disconnect") { sync.disconnect(); draft.value = Draft() }
                        }
                    }
                    if !sync.server.isEmpty { Text("Saved server: \(sync.server)").font(Typo.caption) }
                    Text(sync.status).font(Typo.callout).foregroundStyle(Palette.secondary)
                        .lineLimit(3)
                    if LibraryMode.current == .dev {
                        Text("DEV library only. The server must also be in DEV mode.")
                            .font(Typo.caption).foregroundStyle(Palette.secondary)
                    }
                    sessions
                }
            }
            .padding(Metric.sheetPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .textFieldStyle(.roundedBorder)
        .onAppear { draft.value.server = sync.server }
    }

    /// Per-session progress from the server's own status report. Nothing is
    /// listed until a pass succeeds, and the SAFE badge applies the freshness
    /// bound, so a stale "safe to wipe" can never show.
    @ViewBuilder private var sessions: some View {
        if !sync.statuses.isEmpty {
            Divider()
            HStack(spacing: Metric.elementGap) {
                Text("Sessions").font(Typo.headline)
                Spacer(minLength: 0)
                Text("\(sync.statuses.filter { $0.safeToWipe }.count) of \(sync.statuses.count) safe to wipe")
                    .font(Typo.caption).foregroundStyle(Palette.secondary)
            }
            VStack(alignment: .leading, spacing: 5) {
                ForEach(sync.statuses, id: \.date) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Image(systemName: item.safeToWipe ? "checkmark.shield.fill" : "shield")
                                .font(.system(size: 10))
                                .foregroundStyle(item.safeToWipe ? Palette.keep : Palette.quaternary)
                            Text(item.date).font(Typo.mono).foregroundStyle(Palette.label)
                            Spacer(minLength: 8)
                            Text("\(item.verified)/\(item.required) verified")
                                .font(Typo.caption)
                                .foregroundStyle(item.safeToWipe ? Palette.keep : Palette.secondary)
                                .help("Server-verified files / files to upload")
                            if item.safeToWipe {
                                DecisionBadge(text: "SAFE", color: Palette.keep, compact: true)
                                    .help("Verified on the server; the Mac original is the second copy")
                            }
                        }
                        HStack(spacing: 5) {
                            Text(checkedText(item.checked))
                                .font(Typo.caption).foregroundStyle(Palette.tertiary)
                            if let blocked = item.blocked {
                                Text("· \(blocked)").font(Typo.caption)
                                    .foregroundStyle(Palette.warning)
                                    .help("A wipe would lose these; the sync cannot upload them")
                            }
                        }
                    }
                }
            }
            Text("A session is safe to wipe when every JPG and every non-rejected RAW is verified on the server and the folder holds nothing the sync can't upload. Rejected RAWs stay on the Mac, the Mac keeps every original, and an answer older than \(Int(SyncSessionStatus.freshness / 60)) min counts as unknown.")
                .font(Typo.caption).foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// "checked 12 s ago" — the freshness bound made visible, so an answer
    /// that expired instead of showing SAFE says why.
    private func checkedText(_ date: Date) -> String {
        let seconds = max(0, Int(Date().timeIntervalSince(date)))
        if seconds < 60 { return "checked \(seconds) s ago" }
        let minutes = seconds / 60
        return minutes < 60 ? "checked \(minutes) min ago" : "checked \(minutes / 60) h ago"
    }
}
