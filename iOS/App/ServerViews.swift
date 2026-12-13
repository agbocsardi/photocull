import SwiftUI

struct PairView: View {
    @Environment(Studio.self) private var studio
    @State private var link = ""
    @State private var pairing = false
    @State private var failure: String?
    var body: some View {
        Form {
            Section {
                SecureField("https://…/#token=…", text: $link)
                    .textContentType(.none).autocorrectionDisabled().textInputAutocapitalization(.never)
            } header: {
                Text("Pairing link")
            } footer: {
                Text("On your Mac, turn on Cull from phone and copy the full link, or use your home server’s HTTPS pairing link. Picnick stores the pairing in Keychain.")
            }
            if let failure { Text(failure).foregroundStyle(Color.ember) }
            Button(pairing ? "Connecting…" : "Connect") {
                pairing = true
                failure = nil
                Task {
                    do { try await studio.pair(link) }
                    catch { failure = error.localizedDescription }
                    pairing = false
                }
            }.disabled(link.isEmpty || pairing)
        }
        .scrollContentBackground(.hidden)
        .background(Color.paper)
        .navigationTitle("Connect to server")
        .interactiveDismissDisabled(pairing)
    }
}

struct ServerSettings: View {
    @AppStorage("showHomeServer") private var showHomeServer = false
    @Environment(Studio.self) private var studio
    @State private var confirm = false
    var body: some View {
        Form {
            Section {
                Toggle("Show server on home screen", isOn: $showHomeServer)
            } header: {
                Label("Mac or home server", systemImage: "externaldrive.connected.to.line.below")
            } footer: {
                Text("Review sessions from your Mac or home server. Hiding the shortcut keeps your pairing and syncs pending edits.")
            }
            if let server = studio.server {
                Section("Connection") {
                    Text(server.pairing.origin.absoluteString)
                    if studio.screen == .welcome {
                        Button("Open sessions") {
                            studio.panel = nil
                            Task { await studio.list() }
                        }
                    }
                    Button("Update pairing link") { studio.panel = .pairing }
                    if studio.pending > 0 {
                        Button("Retry sync (\(studio.pending) pending)") { Task { await studio.flush() } }
                    }
                }
                Section {
                    Button("Unpair", role: .destructive) { confirm = true }
                } footer: {
                    Text("Unpairing forgets the link on this device. Decisions already synced stay on your server.")
                }
            } else {
                Button("Connect to server…") { studio.panel = .pairing }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.paper)
        .navigationTitle("Settings")
        .confirmationDialog("Unpair this server?", isPresented: $confirm, titleVisibility: .visible) {
            Button(studio.pending == 0 ? "Unpair" : "Discard \(studio.pending) unsent changes and unpair",
                   role: .destructive) { studio.unpair() }
        }
    }
}

struct SyncLine: View {
    @Environment(Studio.self) private var studio
    var body: some View {
        HStack {
            Label(studio.pending > 0 ? "\(studio.pending) pending" : studio.syncMessage == nil ? "Synced" : "Offline",
                  systemImage: studio.pending > 0 ? "arrow.triangle.2.circlepath" : studio.syncMessage == nil ? "checkmark.icloud" : "icloud.slash")
            if let error = studio.syncMessage { Text(error) }
        }.font(.footnote.weight(.medium)).foregroundStyle(studio.syncMessage == nil ? Color.pine : .ember)
    }
}

struct SessionList: View {
    @Environment(Studio.self) private var studio
    @State private var search = ""
    @State private var onlyOpen = false
    @State private var reverse = false

    var body: some View {
        HStack {
            CircleButton(title: "Libraries", icon: "chevron.left") { studio.goHome() }
            Spacer()
            Text(studio.serverName).font(.headline).lineLimit(1)
            Spacer()
            CircleButton(title: "Connection", icon: "gearshape") { studio.panel = .serverSettings }
        }
        HStack {
            Text("Sessions").font(.system(.largeTitle, design: .serif, weight: .semibold))
            Spacer()
            if studio.busy { ProgressView() }
            CircleButton(title: "Refresh", icon: "arrow.clockwise") { Task { await studio.list() } }
        }
        SyncLine()
        HStack {
            Image(systemName: "magnifyingglass")
            TextField("Date or folder", text: $search)
            Menu {
                Toggle("Unfinished only", isOn: $onlyOpen)
                Toggle("Oldest first", isOn: $reverse)
            } label: {
                Image(systemName: onlyOpen ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .font(.title2).foregroundStyle(Color.pine)
            }.accessibilityLabel("Filter sessions")
        }.padding(14).background(Color.raisedPaper, in: RoundedRectangle(cornerRadius: 16))
        .background(alignment: .topTrailing) { Sprig(open: false) }
        let items = studio.sessions.filter {
            (!onlyOpen || $0.undecided > 0 || $0.status != "open") &&
            (search.isEmpty || $0.date.contains(search) || $0.folder?.localizedCaseInsensitiveContains(search) == true)
        }
        if items.isEmpty && !studio.busy {
            if studio.listFailed {
                ContentUnavailableView {
                    Label("Couldn’t load sessions", systemImage: "icloud.slash")
                } actions: {
                    Button("Try again") { Task { await studio.list() } }
                }
            } else if studio.sessions.isEmpty {
                ContentUnavailableView("No sessions yet", systemImage: "rectangle.stack",
                                       description: Text("Add a shoot on your server, then refresh."))
            } else {
                ContentUnavailableView {
                    Label("No matching sessions", systemImage: "magnifyingglass")
                } actions: {
                    Button("Show all sessions") { search = ""; onlyOpen = false }
                }
            }
        }
        LazyVStack(spacing: 12) {
            ForEach(reverse ? Array(items.reversed()) : items, id: \.id) { session in
                Row(title: session.folder ?? session.date, tip: subtitle(session),
                    icon: session.status != "open" ? "lock" : "rectangle.stack") {
                    Task { await studio.open(session) }
                }.disabled(studio.busy)
            }
        }
    }

    private func subtitle(_ session: SessionSummary) -> String {
        if session.status != "open" { return "Read only · \(session.status)" }
        if let n = session.verified, let total = session.required, n < total { return "Arriving · \(n) of \(total) files" }
        if session.total == 0 { return "Empty" }
        if session.undecided == 0 { return "Reviewed" }
        return session.total == session.undecided ? "Ready to start" : "In progress"
    }
}
