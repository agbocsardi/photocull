import SwiftUI

struct Review: View {
    @Environment(Studio.self) private var studio
    let mark: Mark
    @State private var selection: Set<String> = []
    @State private var confirm = false
    @State private var preview: Frame?
    @State private var working = false
    @State private var choosingAlbum = false
    @State private var newAlbum = false
    @State private var albumName = "PhotoCull Picks"

    var body: some View {
        let photos = mark == .keep ? studio.kept : studio.setAside
        ScrollView {
            if photos.isEmpty {
                ContentUnavailableView(mark == .keep ? "No keepers yet" : "Nothing set aside", systemImage: "tray",
                                       description: Text("Your choices will wait here for a second look."))
            } else {
                Text(mark == .keep ? "Select keepers to add to an album. Put back returns them to the unseen photos." :
                     "Tap to select. Press and hold for a closer look. Nothing leaves Apple Photos until you confirm.")
                    .foregroundStyle(.secondary).font(.subheadline).padding()
                LazyVGrid(columns: [.init(.adaptive(minimum: 102), spacing: 4)], spacing: 4) {
                    ForEach(photos) { photo in
                        let selected = selection.contains(photo.id)
                        Button { toggle(photo.id) } label: {
                            Thumbnail(frame: photo).aspectRatio(photo.displayRatio ?? 1, contentMode: .fit)
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected ? Color.onPine : .white, Color.pine).font(.title2)
                                        .background(.black.opacity(0.25), in: Circle()).padding(6)
                                }
                                .overlay { if selected { Rectangle().strokeBorder(Color.pine, lineWidth: 4) } }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(photo.caption)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .contextMenu { Button("View photo") { preview = photo } }
                            preview: { LargePhoto(frame: photo) }
                    }
                }
            }
        }
        .onChange(of: photos.map(\.id)) { _, ids in selection.formIntersection(ids) }
        .fullScreenCover(item: $preview) { photo in
            VStack {
                LargePhoto(frame: photo)
                Button("Done") { preview = nil }.padding()
            }
        }
        .navigationTitle(mark == .keep ? "Keepers" : "Set aside").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if mark == .keep && !photos.isEmpty {
                Button(selection.count == photos.count ? "Deselect all" : "Select all") {
                    selection = selection.count == photos.count ? [] : Set(photos.map(\.id))
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !selection.isEmpty {
                HStack {
                    Button("Put back") { studio.restore(selection); selection = [] }
                    Spacer()
                    if mark == .keep {
                        Button("Add \(selection.count) to album…") { choosingAlbum = true }
                    } else {
                        Button("Delete \(selection.count)…", role: .destructive) { confirm = true }
                    }
                }.font(.headline).padding().background(.bar)
            }
        }
        .disabled(working)
        .confirmationDialog("Delete \(selection.count) from Apple Photos?", isPresented: $confirm,
                            titleVisibility: .visible) {
            Button("Delete from Photos", role: .destructive) {
                working = true
                Task { await studio.delete(selection); selection = []; working = false }
            }
        } message: {
            Text("This also affects devices using iCloud Photos. You can recover deleted photos in Recently Deleted for up to 30 days.")
        }
        .confirmationDialog("Choose an album", isPresented: $choosingAlbum, titleVisibility: .visible) {
            Button("New album…") { newAlbum = true }
            ForEach(studio.albums.filter(\.editable)) { album in
                Button(album.name) { save(to: album) }
            }
        }
        .alert("New album", isPresented: $newAlbum) {
            TextField("Album name", text: $albumName)
            Button("Cancel", role: .cancel) {}
            Button("Create") { save(to: nil) }
                .disabled(albumName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func save(to album: Album?) {
        working = true
        let ids = selection
        Task {
            do {
                try await Photos.add(ids, to: album, newName: albumName)
                selection = []
                studio.notice = "Added to \(album?.name ?? albumName). Your originals stay in the library."
            } catch { studio.notice = error.localizedDescription }
            working = false
        }
    }

    private func toggle(_ id: String) {
        if !selection.insert(id).inserted { selection.remove(id) }
    }
}

struct LargePhoto: View {
    let frame: Frame
    @State private var image: UIImage?
    @State private var failed = false
    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFit() }
            else if failed { Text("Photo unavailable") }
            else { ProgressView() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: frame.id) {
            image = try? await Preview.load(frame, server: nil, small: false)
            failed = image == nil
        }
    }
}
