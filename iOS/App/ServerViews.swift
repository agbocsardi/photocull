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
    @AppStorage("practiceRoundTried") private var practiceRoundTried = false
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
            Section {
                Button("Try a practice round") {
                    practiceRoundTried = true
                    studio.panel = nil
                    studio.sample()
                }
            } header: {
                Text("Practice")
            } footer: {
                Text("\(Frame.samples.count) sample photos · No library access needed.")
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

enum SessionListFilter: String, CaseIterable, Identifiable {
    case all, active, unstarted, inProgress, done

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: "All"
        case .active: "Active"
        case .unstarted: "Unstarted"
        case .inProgress: "In progress"
        case .done: "Done"
        }
    }

    /// Top-level macOS segmented picker choices.
    static let primaryCases: [Self] = [.all, .active, .done]

    /// Maps refined active sub-filters back to `.active` for the segmented bar.
    var primaryBucket: Self {
        switch self {
        case .all: .all
        case .done: .done
        case .active, .unstarted, .inProgress: .active
        }
    }

    var isRefinedActive: Bool { self == .unstarted || self == .inProgress }

    func matches(_ session: SessionSummary) -> Bool {
        switch self {
        case .all: true
        case .active: session.isActive
        case .unstarted: session.isUnstarted
        case .inProgress: session.isInProgress
        case .done: session.isDone
        }
    }
}

enum SessionListSort: String, CaseIterable, Identifiable {
    case newest, oldest, mostUndecided, largest

    var id: String { rawValue }

    var label: String {
        switch self {
        case .newest: "Newest first"
        case .oldest: "Oldest first"
        case .mostUndecided: "Most undecided"
        case .largest: "Largest"
        }
    }

    var shortLabel: String {
        switch self {
        case .newest: "Newest"
        case .oldest: "Oldest"
        case .mostUndecided: "Most left"
        case .largest: "Largest"
        }
    }

    private static func compareDate(_ a: SessionSummary, _ b: SessionSummary, ascending: Bool) -> Bool {
        let ua = a.date == "undated"
        let ub = b.date == "undated"
        if ua != ub { return !ua }
        if a.date != b.date { return ascending ? a.date < b.date : a.date > b.date }
        let fa = a.folder ?? a.id
        let fb = b.folder ?? b.id
        return ascending ? fa < fb : fa > fb
    }

    func ordered(_ a: SessionSummary, _ b: SessionSummary) -> Bool {
        switch self {
        case .newest:
            return Self.compareDate(a, b, ascending: false)
        case .oldest:
            return Self.compareDate(a, b, ascending: true)
        case .mostUndecided:
            if a.undecided != b.undecided { return a.undecided > b.undecided }
            return Self.compareDate(a, b, ascending: false)
        case .largest:
            if a.total != b.total { return a.total > b.total }
            return Self.compareDate(a, b, ascending: false)
        }
    }
}

enum SessionStatusGroup: String, CaseIterable, Identifiable {
    case readOnly = "Read only"
    case arriving = "Arriving"
    case inProgress = "In progress"
    case unstarted = "Ready to start"
    case done = "Done"

    var id: String { rawValue }
}

struct SessionSection: Identifiable {
    let group: SessionStatusGroup
    let items: [SessionSummary]
    var id: SessionStatusGroup { group }
}

private enum SessionDateFormat {
    private static let lock = NSLock()
    private static var cache: [String: String] = [:]
    private static let parser: DateFormatter = {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        return parser
    }()

    static func formatted(_ raw: String) -> String {
        lock.lock()
        if let hit = cache[raw] {
            lock.unlock()
            return hit
        }
        let result: String
        if let date = parser.date(from: raw), parser.string(from: date) == raw {
            result = date.formatted(.dateTime.day().month(.abbreviated).year())
        } else {
            result = raw
        }
        if cache.count > 512 { cache.removeAll(keepingCapacity: true) }
        cache[raw] = result
        lock.unlock()
        return result
    }
}

extension SessionSummary {
    var isReadOnly: Bool { status != "open" }

    var isUploading: Bool {
        guard let verified, let required, required > 0 else { return false }
        return verified < required
    }

    /// Mirrors macOS `FolderStatus.complete`: open, non-empty, zero undecided.
    var isDone: Bool { !isReadOnly && total > 0 && undecided == 0 }

    /// Mirrors macOS `SessionFilter.active`: everything not yet done (including empty & read-only).
    var isActive: Bool { !isDone }

    var isUnstarted: Bool { !isReadOnly && !isDone && undecided >= total }

    var isInProgress: Bool { !isReadOnly && undecided > 0 && undecided < total }

    var progress: Double { total == 0 ? 0 : Double(keep + reject) / Double(total) }

    var displayTitle: String {
        if let folder, !folder.isEmpty, folder != date { return folder }
        return SessionDateFormat.formatted(date)
    }

    var statusGroup: SessionStatusGroup {
        if isReadOnly { return .readOnly }
        if isUploading { return .arriving }
        if isInProgress { return .inProgress }
        if isDone { return .done }
        return .unstarted
    }
}

struct SessionQuery: Equatable {
    var filter: SessionListFilter = .all
    var sort: SessionListSort = .newest
    var search: String = ""
    var groupByStatus: Bool = false

    var trimmedSearch: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    var isFiltered: Bool { filter != .all || !trimmedSearch.isEmpty }

    var hasActiveOptions: Bool { isFiltered || sort != .newest || groupByStatus }

    var emptyFilterMessage: String {
        let query = trimmedSearch
        if filter != .all && !query.isEmpty {
            return "No \(filter.label.lowercased()) sessions match “\(query)”."
        }
        if !query.isEmpty {
            return "No sessions match “\(query)”."
        }
        return "No sessions match “\(filter.label)”."
    }

    func apply(to sessions: [SessionSummary]) -> [SessionSummary] {
        let needle = trimmedSearch
        return sessions.filter { session in
            guard filter.matches(session) else { return false }
            guard !needle.isEmpty else { return true }
            return session.date.localizedCaseInsensitiveContains(needle)
                || session.folder?.localizedCaseInsensitiveContains(needle) == true
                || session.displayTitle.localizedCaseInsensitiveContains(needle)
        }
        .sorted(by: sort.ordered)
    }

    func sections(from sessions: [SessionSummary]) -> [SessionSection] {
        sections(fromOrdered: apply(to: sessions))
    }

    func sections(fromOrdered ordered: [SessionSummary]) -> [SessionSection] {
        var buckets: [SessionStatusGroup: [SessionSummary]] = [:]
        for session in ordered {
            buckets[session.statusGroup, default: []].append(session)
        }
        return SessionStatusGroup.allCases.compactMap { group in
            guard let items = buckets[group], !items.isEmpty else { return nil }
            return SessionSection(group: group, items: items)
        }
    }
}

struct SessionList: View {
    @Environment(Studio.self) private var studio
    @AppStorage("sessionListFilter") private var filterRaw = SessionListFilter.all.rawValue
    @AppStorage("sessionListSort") private var sortRaw = SessionListSort.newest.rawValue
    @AppStorage("sessionListGrouped") private var groupByStatus = false
    @State private var search = ""

    private var filter: SessionListFilter {
        get { SessionListFilter(rawValue: filterRaw) ?? .all }
        nonmutating set { filterRaw = newValue.rawValue }
    }

    private var sort: SessionListSort {
        get { SessionListSort(rawValue: sortRaw) ?? .newest }
        nonmutating set { sortRaw = newValue.rawValue }
    }

    private var query: SessionQuery {
        SessionQuery(filter: filter, sort: sort, search: search, groupByStatus: groupByStatus)
    }

    var body: some View {
        let activeQuery = query
        let items = activeQuery.apply(to: studio.sessions)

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

        if !studio.sessions.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Color.dim)
                    TextField("Search date or folder", text: $search)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.search)
                    if !search.isEmpty {
                        Button { search = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Color.dim)
                                .frame(minWidth: 28, minHeight: 28)
                        }
                        .accessibilityLabel("Clear search")
                    }
                    Menu {
                        Section("Status") {
                            Picker("Status", selection: Binding(get: { filter }, set: { filter = $0 })) {
                                ForEach(SessionListFilter.allCases) { option in
                                    Text(option.label).tag(option)
                                }
                            }
                        }
                        Section("Sort by") {
                            Picker("Sort by", selection: Binding(get: { sort }, set: { sort = $0 })) {
                                ForEach(SessionListSort.allCases) { option in
                                    Text(option.label).tag(option)
                                }
                            }
                        }
                        Section("Layout") {
                            Toggle("Group by status", isOn: $groupByStatus)
                        }
                        if activeQuery.hasActiveOptions {
                            Divider()
                            Button("Reset view") {
                                filter = .all
                                sort = .newest
                                groupByStatus = false
                                search = ""
                            }
                        }
                    } label: {
                        Image(systemName: activeQuery.hasActiveOptions
                              ? "line.3.horizontal.decrease.circle.fill"
                              : "line.3.horizontal.decrease.circle")
                            .font(.title2).foregroundStyle(Color.pine)
                            .frame(minWidth: 32, minHeight: 32)
                    }
                    .accessibilityLabel("Filter and sort sessions")
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Color.raisedPaper, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.ink.opacity(0.07)))
                .background(alignment: .topTrailing) { Sprig(open: false) }

                Picker("Sessions", selection: Binding(
                    get: { filter.primaryBucket },
                    set: { filter = $0 }
                )) {
                    ForEach(SessionListFilter.primaryCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Session status filter")

                if activeQuery.hasActiveOptions {
                    HStack(spacing: 8) {
                        Text("\(items.count) of \(studio.sessions.count)")
                            .font(.footnote.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(Color.dim)
                        if filter.isRefinedActive {
                            FilterPill(label: filter.label) { filter = .active }
                        }
                        if sort != .newest {
                            FilterPill(label: sort.shortLabel) { sort = .newest }
                        }
                        if groupByStatus {
                            FilterPill(label: "Grouped") { groupByStatus = false }
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }

        if items.isEmpty {
            if studio.busy && studio.sessions.isEmpty {
                ProgressView("Loading sessions…")
                    .frame(maxWidth: .infinity)
                    .padding(.top, 48)
            } else if studio.listFailed {
                ContentUnavailableView {
                    Label("Couldn’t load sessions", systemImage: "icloud.slash")
                } description: {
                    if let message = studio.syncMessage { Text(message) }
                } actions: {
                    Button("Try again") { Task { await studio.list() } }
                        .buttonStyle(.borderedProminent)
                }
            } else if studio.sessions.isEmpty {
                ContentUnavailableView("No sessions yet", systemImage: "rectangle.stack",
                                       description: Text("Add a shoot on your server, then refresh."))
            } else {
                ContentUnavailableView {
                    Label("No matching sessions",
                          systemImage: activeQuery.trimmedSearch.isEmpty
                              ? "line.3.horizontal.decrease.circle"
                              : "magnifyingglass")
                } description: {
                    Text(activeQuery.emptyFilterMessage)
                } actions: {
                    Button("Show all sessions") {
                        filter = .all
                        search = ""
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        } else if groupByStatus {
            let sections = activeQuery.sections(fromOrdered: items)
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(sections) { section in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Text(section.group.rawValue)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Color.dim)
                                .textCase(.uppercase)
                                .tracking(0.5)
                            Text("\(section.items.count)")
                                .font(.footnote.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(Color.dim)
                        }
                        .padding(.horizontal, 4)
                        ForEach(section.items, id: \.id) { session in
                            SessionSummaryRow(session: session, disabled: studio.busy) {
                                Task { await studio.open(session) }
                            }
                        }
                    }
                }
            }
        } else {
            LazyVStack(spacing: 12) {
                ForEach(items, id: \.id) { session in
                    SessionSummaryRow(session: session, disabled: studio.busy) {
                        Task { await studio.open(session) }
                    }
                }
            }
        }
    }
}

private struct FilterPill: View {
    let label: String
    let clear: () -> Void

    var body: some View {
        Button(action: clear) {
            HStack(spacing: 4) {
                Text(label)
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.pine)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Color.pine.opacity(0.12), in: Capsule())
        }
        .accessibilityLabel("Clear \(label)")
    }
}

private struct SessionSummaryRow: View, Equatable {
    let session: SessionSummary
    let disabled: Bool
    let action: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.session == rhs.session && lhs.disabled == rhs.disabled
    }

    private var statusLine: String {
        if session.isReadOnly { return "Read only · \(session.status)" }
        if let v = session.verified, let r = session.required, r > 0, v < r {
            return "Arriving · \(v) of \(r) files"
        }
        if session.total == 0 { return "Empty" }
        if session.isDone { return "Done" }
        if session.undecided == session.total { return "Ready to start · \(session.undecided) left" }
        return "\(session.undecided) left"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                statusGlyph
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(session.displayTitle)
                            .font(.headline)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Text("\(session.total)")
                            .font(.subheadline.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(Color.dim)
                    }
                    HStack(spacing: 10) {
                        Text(statusLine)
                            .font(.subheadline)
                            .foregroundStyle(session.isReadOnly ? Color.ember : Color.dim)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if session.keep > 0 {
                            countBadge(session.keep, symbol: "checkmark", tint: .pine)
                        }
                        if session.reject > 0 {
                            countBadge(session.reject, symbol: "xmark", tint: .ember)
                        }
                    }
                    .monospacedDigit()
                }
                Image(systemName: "chevron.right")
                    .font(.footnote.bold())
                    .opacity(0.6)
            }
            .padding(14)
            .foregroundStyle(Color.ink)
            .background(Color.raisedPaper, in: RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.ink.opacity(0.07)))
        }
        .disabled(disabled)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(session.displayTitle), \(statusLine), \(session.total) photos, \(session.keep) kept, \(session.reject) rejected")
    }

    @ViewBuilder
    private var statusGlyph: some View {
        if session.isReadOnly {
            Image(systemName: "lock")
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.ember)
                .frame(width: 40, height: 40)
                .background(Color.ember.opacity(0.11), in: Circle())
        } else if session.isDone {
            Image(systemName: "checkmark.circle.fill")
                .font(.title2)
                .foregroundStyle(Color.pine)
        } else {
            ZStack {
                Circle().stroke(Color.ink.opacity(0.12), lineWidth: 3.5)
                Circle().trim(from: 0, to: session.progress)
                    .stroke(Color.pine, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 24, height: 24)
        }
    }

    private func countBadge(_ value: Int, symbol: String, tint: Color) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol).font(.caption2.bold()).foregroundStyle(tint)
            Text("\(value)").font(.footnote.weight(.medium)).foregroundStyle(Color.dim)
        }
    }
}
