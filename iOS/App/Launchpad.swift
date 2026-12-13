import SwiftUI
import Photos

struct Launchpad: View {
    @Environment(Studio.self) private var studio
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var review: SessionDetail?
    @AppStorage("roundSize") private var size = 10

    private struct Summary {
        var availableCount = 0
        var kinds: Set<Kind> = []
        var hasDates = false
        var hasMemories = false
    }

    private func summarize(remote: Bool) -> Summary {
        var summary = Summary()
        if let detail = studio.detail, remote {
            for photo in detail.photos where photo.decision == .undecided {
                summary.availableCount += 1
                if photo.hasRaw || photo.rawName != nil { summary.kinds.insert(.raw) }
                if photo.rotation != 0 || photo.tilt != 0 || photo.crop != nil { summary.kinds.insert(.edited) }
            }
            return summary
        }
        let marks = studio.notes.marks
        let calendar = Calendar.current
        let now = Date()
        let thisMonth = calendar.component(.month, from: now)
        let thisYear = calendar.component(.year, from: now)
        for frame in studio.frames {
            guard marks[frame.id] == nil && !frame.favorite else { continue }
            summary.availableCount += 1
            if !frame.kinds.isEmpty { summary.kinds.formUnion(frame.kinds) }
            if let date = frame.date {
                summary.hasDates = true
                if !summary.hasMemories,
                   calendar.component(.month, from: date) == thisMonth,
                   calendar.component(.year, from: date) < thisYear {
                    summary.hasMemories = true
                }
            }
        }
        return summary
    }

    var body: some View {
        let remote = studio.isRemote
        let summary = summarize(remote: remote)
        HStack {
            CircleButton(title: "Back", icon: "chevron.left") {
                if remote { Task { await studio.list() } } else { studio.goHome() }
            }
            Spacer()
            Text(studio.detail?.folder ?? studio.detail?.date ?? "Apple Photos").font(.headline).lineLimit(1)
            Spacer()
            CircleButton(title: "Filters", icon: "slider.horizontal.3") { studio.filters() }
        }
        if remote { SyncLine() }
        if studio.busy {
            ProgressView("Gathering photos…").frame(maxWidth: .infinity).padding(.top, 60)
        } else {
            if !studio.canEdit {
                Label("The host is repairing or finalizing this session. Browse only.", systemImage: "lock")
                    .font(.subheadline)
            }
            if summary.availableCount == 0 {
                Clearing(title: "All caught\nup.", dusk: true)
                Text(remote ? "No undecided photos left." :
                     "No new photos match these filters.")
                    .foregroundStyle(Color.dim)
            } else {
                let count = min(size, summary.availableCount)
                VStack(spacing: 14) {
                    Clearing(title: count == 1 ? "1 photo\nto sort." : "\(count) photos\nto sort.") {
                        studio.quick("Quick round", count: size)
                    }
                    HStack {
                        Text("Round size").font(.subheadline.weight(.medium))
                        Spacer()
                        Picker("Round size", selection: $size) {
                            ForEach([5, 10, 20], id: \.self) { Text("\($0)").tag($0) }
                        }.pickerStyle(.segmented).frame(maxWidth: 196)
                    }
                }
            }
            if !remote && studio.limited {
                Button("Choose more photos…") { Photos.chooseMore() }
                    .font(.subheadline.bold()).foregroundStyle(Color.pine)
            }
            VStack(alignment: .leading, spacing: 12) {
                Text("Pick a theme").font(.system(.title2, design: .serif, weight: .semibold)).tracking(-0.5)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: typeSize >= .xxLarge ? 1 : 2), spacing: 10) {
                    Tile(title: "Custom round", icon: "slider.horizontal.3", color: .pine) { studio.filters() }
                    if summary.availableCount > 0 {
                        Tile(title: "Surprise me", icon: "shuffle", color: .pine) {
                            studio.quick("Surprise me", count: size, order: .mix)
                        }
                    }
                    if !remote && summary.hasDates {
                        Tile(title: "One random day", icon: "calendar", color: .ember) {
                            studio.quick("One random day", count: size, period: .oneDay)
                        }
                    }
                    if !remote && studio.hasLater {
                        Tile(title: "Saved for later", icon: "bookmark", color: .pine) {
                            studio.quick("Saved for later", count: size, mark: .later, order: .mix)
                        }
                    }
                    if !remote && summary.hasMemories {
                        Tile(title: "Time capsule", icon: "clock.arrow.circlepath", color: .ember) {
                            studio.quick("Time capsule", count: size, order: .mix, period: .memories)
                        }
                    }
                    ForEach(remote ? Kind.server : [.screenshot, .fast, .live, .depth, .panorama], id: \.self) { kind in
                        if summary.kinds.contains(kind) {
                            Tile(title: kind == .fast ? "Close together" : kind.rawValue, icon: kind.icon, color: .pine) {
                                studio.quick(kind.rawValue, count: size, kind: kind)
                            }
                        }
                    }
                }
            }
            if !remote {
                if studio.hasKept {
                    Row(title: "Keepers", tip: "View picks or add to an album", icon: "checkmark.circle") { studio.panel = .keepers }
                }
                Row(title: "Set aside", tip: "Review before deleting", icon: "tray", tint: .ember) { studio.panel = .review }
                Label("Photos stay in your library until you confirm deletion. Favorites are skipped by default.",
                      systemImage: "lock").font(.footnote).foregroundStyle(Color.dim)
            } else {
                if studio.canFinalize, let session = studio.detail {
                    Row(title: "Finalize on server…", tip: "Review this session before archiving", icon: "archivebox") {
                        review = session
                    }
                    .confirmationDialog("Finalize \(session.folder ?? session.date)?",
                                        isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } }),
                                        titleVisibility: .visible, presenting: review) { snapshot in
                        Button("Finalize on server", role: .destructive) { Task { await studio.finalize(snapshot) } }
                    } message: { snapshot in
                        let keep = snapshot.photos.filter { $0.decision == .keep }.count
                        Text("The server will archive \(keep) photos and move \(snapshot.photos.count - keep) to server trash. This removes the session from the inbox and can’t be undone here.")
                    }
                }
                Row(title: "All photos", tip: "Browse already-decided photos", icon: "rectangle.stack") {
                    studio.filters()
                    studio.recipe.mark = nil
                }
            }
        }
    }
}

extension Kind {
    var icon: String {
        switch self {
        case .screenshot: "viewfinder"
        case .live: "livephoto"
        case .panorama: "pano"
        case .depth: "person.crop.rectangle"
        case .fast: "square.stack.3d.up"
        case .raw: "camera"
        case .edited: "crop"
        case .hdr: "sun.max"
        }
    }
}

struct Tile: View {
    let title: String
    let icon: String
    let color: Color
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: icon).foregroundStyle(color).font(.title3.weight(.semibold))
                Text(title).font(.subheadline.weight(.semibold)).multilineTextAlignment(.leading)
            }
            .padding(16).frame(maxWidth: .infinity, minHeight: 94, alignment: .leading)
            .background(color.opacity(0.085), in: RoundedRectangle(cornerRadius: 19))
        }
    }
}

struct Filters: View {
    @Environment(Studio.self) private var studio
    @State private var loading = false
    var body: some View {
        @Bindable var studio = studio
        let remote = studio.isRemote
        Form {
            Section("Pace") {
                Picker("Photos per round", selection: $studio.recipe.count) {
                    ForEach([5, 10, 20, 40], id: \.self) { Text("Up to \($0)").tag($0) }
                }
                Picker("Order", selection: $studio.recipe.order) {
                    ForEach(Order.allCases, id: \.self) { value in
                        Text(remote ? (value == .newest ? "Server order" : value == .oldest ? "Reverse" : "Shuffle") : value.rawValue)
                            .tag(value)
                    }
                }
                Picker("Decision", selection: $studio.recipe.mark) {
                    Text("Any").tag(Mark?.none)
                    ForEach(Mark.allCases.filter { !remote || $0 != .later }, id: \.self) { value in
                        Text(remote ? value.serverName : value.rawValue).tag(Optional(value))
                    }
                }
            }
            Section("Photos") {
                Picker("Type", selection: $studio.recipe.kind) {
                    Text("Any type").tag(Kind?.none)
                    ForEach(remote ? Kind.server : Kind.local, id: \.self) { type in
                        Text(type.rawValue).tag(Optional(type))
                    }
                }
                Picker("Orientation", selection: $studio.recipe.shape) {
                    ForEach(ShapeFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if remote {
                    let cameras = Set(studio.detail?.photos.compactMap { $0.exif?.model } ?? [])
                    if !cameras.isEmpty {
                        Picker("Camera", selection: $studio.recipe.camera) {
                            Text("Any").tag(String?.none)
                            ForEach(cameras.sorted(), id: \.self) { Text($0).tag(Optional($0)) }
                        }
                    }
                    TextField("Filename contains", text: $studio.recipe.search).autocorrectionDisabled()
                } else {
                    Picker("Favorites", selection: $studio.recipe.favorites) {
                        ForEach(FavoriteFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Location", selection: $studio.recipe.place) {
                        ForEach(Place.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    if !studio.albums.isEmpty {
                        Picker("Album", selection: $studio.recipe.album) {
                            Text("All").tag(String?.none)
                            ForEach(studio.albums) { Text($0.name).tag(Optional($0.id)) }
                        }
                    }
                }
            }
            if !remote {
                Section("When") {
                    Picker("Taken", selection: $studio.recipe.period) {
                        ForEach(Period.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    if studio.recipe.period == .custom {
                        DatePicker("From", selection: $studio.recipe.start, in: ...studio.recipe.end, displayedComponents: .date)
                        DatePicker("Through", selection: $studio.recipe.end, in: studio.recipe.start..., displayedComponents: .date)
                    }
                }
            }
            Button("Reset filters") { studio.recipe = Recipe() }
        }
        .navigationTitle("Custom round").navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            Primary(label: loading ? "Finding photos…" : "Start round") {
                loading = true
                Task {
                    await studio.start(studio.recipe, title: "Custom round")
                    loading = false
                }
            }.disabled(loading).padding().background(.bar)
        }
    }
}

struct Access: View {
    var body: some View {
        ContentUnavailableView {
            Label("Photos access", systemImage: "photo.on.rectangle.angled")
        } description: {
            Text("Allow selected photos or full access in Settings. You can also practice or use a server without sharing your library.")
        } actions: {
            Button("Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
        }
    }
}
