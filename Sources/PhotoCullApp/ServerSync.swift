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
                               @escaping @Sendable (String) async -> Void) async throws -> String

    @Published private(set) var server = ""
    @Published private(set) var status = "Not configured"
    @Published private(set) var configured = false
    private var token = ""
    private var cfg: PCConfig?
    private var run: Pass?
    private var timer: Task<Void, Never>?
    private var task: Task<Void, Never>?
    private var queued = false
    private var ingesting = false
    private var generation: UInt64 = 0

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
        AppDefaults.store.removeObject(forKey: Self.urlKey)
        server = ""
        token = ""
        configured = false
        status = RemoteTokenStore.deleteKeychain(service: service)
            ? "Not configured" : "Disconnected; could not remove the token from your Keychain."
    }

    func setIngesting(_ active: Bool) {
        ingesting = active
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
        let report: @Sendable (String) async -> Void = { [weak self] text in
            guard !Task.isCancelled else { return }
            await self?.show(text, generation: gen)
        }
        task = Task.detached(priority: .utility) { [weak self] in
            let result: String
            do { result = try await run(cfg, server, token, mode, report) }
            catch { result = "Sync paused: \(error.localizedDescription)" }
            await self?.finished(Task.isCancelled ? nil : result, generation: gen)
        }
    }

    private func show(_ text: String, generation gen: UInt64) {
        if configured, gen == generation, task?.isCancelled == false, text != status { status = text }
    }

    private func finished(_ result: String?, generation gen: UInt64) {
        task = nil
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
            }
            Spacer()
        }
        .padding(Metric.sheetPadding)
        .textFieldStyle(.roundedBorder)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { draft.value.server = sync.server }
    }
}
