import SwiftUI

@main
struct PhotoCullApp: App {
    @State private var studio = Studio()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Root().environment(studio)
                .tint(.pine)
                .preferredColorScheme(studio.round?.current == nil ? nil : .dark)
                .task(id: phase) {
                    guard phase == .active else {
                        await studio.flushPersistence()
                        return
                    }
                    await studio.reloadLibrary()
                    while !Task.isCancelled {
                        await studio.tick()
                        do { try await Task.sleep(for: .seconds(5)) } catch { break }
                    }
                }
        }
    }
}

struct Root: View {
    @Environment(Studio.self) private var studio
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var studio = studio
        ZStack {
            if studio.round?.current == nil {
                PicnickPaper().ignoresSafeArea()
            } else {
                Color.mediaCanvas.ignoresSafeArea()
            }
            if let round = studio.round {
                Stage(round: round).id(round.id)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        switch studio.screen {
                        case .welcome: Welcome()
                        case .library, .shoot: Launchpad()
                        case .sessions: SessionList()
                        }
                    }
                    .frame(maxWidth: 550)
                    .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 32)
                    .frame(maxWidth: .infinity)
                }
                .id(studio.screen)
            }
        }
        .disabled(studio.finalizing)
        .overlay {
            if studio.finalizing {
                ProgressView("Finalizing on server…").padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
            }
        }
        .foregroundStyle(Color.ink)
        .buttonStyle(.plain)
        // Never blend the warm welcome illustration over the first review frame.
        .animation(reduceMotion || studio.round != nil ? nil : .easeInOut(duration: 0.2), value: studio.screen)
        .sheet(item: $studio.panel) { panel in
            NavigationStack {
                Group {
                    switch panel {
                    case .pairing: PairView()
                    case .filters: Filters()
                    case .review: Review(mark: .reject)
                    case .keepers: Review(mark: .keep)
                    case .libraryAccess: Access()
                    case .serverSettings: ServerSettings()
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { studio.panel = nil }
                    }
                }
            }
            .tint(.pine)
            .modifier(Notice())
        }
        .modifier(Notice(root: true))
    }
}

struct Notice: ViewModifier {
    @Environment(Studio.self) private var studio
    var root = false
    func body(content: Content) -> some View {
        content.alert("Picnick", isPresented: Binding(
            get: { studio.notice != nil && (!root || studio.panel == nil) },
            set: { if !$0 { studio.notice = nil } }
        )) { Button("OK") { studio.notice = nil } } message: { Text(studio.notice ?? "") }
    }
}

extension Color {
    // Studio roles from kit/colors.json. Keep media and artwork contrast fixed in either appearance.
    private static func tone(_ day: UInt32, _ dusk: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dusk : day
            return UIColor(red: CGFloat(rgb >> 16) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let paper = tone(0xFAF6E9, 0x1D2924)
    static let raisedPaper = tone(0xFFFAEB, 0x293831)
    static let ink = tone(0x34473B, 0xE7EBDC)
    static let pine = tone(0x48683D, 0xB3CD98)
    static let onPine = tone(0xFFFAEB, 0x1D2924)
    static let ember = tone(0x904729, 0xF0AC84)
    static let dim = tone(0x646A58, 0xBDC7B5)
    static let printInk = tone(0x243529, 0x243529)
    static let mediaCanvas = Color(white: 32 / 255)
    static let keepMark = tone(0x9BC489, 0x9BC489)
    static let rejectMark = tone(0xE38B6F, 0xE38B6F)
    static let sunMark = tone(0xEDB956, 0xEDB956)
    static let warmStep = tone(0xFAF6E9, 0xFAF6E9)
}

extension Font {
    static func book(_ size: CGFloat) -> Font {
        .system(size: size, weight: .semibold, design: .serif)
    }
}

struct CircleButton: View {
    let title: String
    let icon: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.body.weight(.medium))
                .frame(width: 44, height: 44).background(.primary.opacity(0.065), in: Circle())
        }.accessibilityLabel(title)
    }
}

struct Primary: View {
    let label: String
    var icon = "arrow.right"
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(label)
                Image(systemName: icon)
            }
            .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 17)
            .foregroundStyle(Color.onPine).background(Color.pine, in: Capsule())
        }.buttonStyle(.plain)
    }
}

struct Clearing: View {
    let title: String
    var dusk = false
    var action: (() -> Void)?

    var body: some View {
        Image(uiImage: UIImage(named: dusk ? "LastLight" : "Clearing") ?? UIImage()).resizable().aspectRatio(1.5, contentMode: .fit)
            .accessibilityHidden(true)
            .overlay(alignment: .topLeading) {
                GeometryReader { geo in
                    Text(title).font(.book(geo.size.width * 0.084)).tracking(-0.9)
                        .lineSpacing(-3).foregroundStyle(Color.printInk)
                        .padding(geo.size.width * 0.055)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let action {
                    Button(action: action) {
                        HStack(spacing: 10) {
                            Text("Start round")
                            Image(systemName: "arrow.right")
                        }
                        .font(.headline).padding(.horizontal, 20).padding(.vertical, 14)
                        .foregroundStyle(Color.ink).background(Color.paper, in: Capsule())
                        .shadow(color: .black.opacity(0.1), radius: 5, y: 3)
                    }.buttonStyle(SprigStyle()).padding(18)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 28))
    }
}

struct Row: View {
    let title: String
    let tip: String
    let icon: String
    var tint: Color = .pine
    var strong = false
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.title2.weight(.medium))
                    .frame(width: 48, height: 48).foregroundStyle(strong ? Color.onPine : tint)
                    .background(strong ? Color.onPine.opacity(0.15) : tint.opacity(0.11), in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(tip).font(.subheadline).foregroundStyle(strong ? Color.onPine.opacity(0.9) : Color.dim)
                }.multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.bold()).opacity(0.7)
            }
            .padding(16).foregroundStyle(strong ? Color.onPine : Color.ink)
            .background(strong ? Color.pine : .raisedPaper, in: RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(Color.ink.opacity(0.07)))
        }
    }
}

struct Welcome: View {
    @AppStorage("showHomeServer") private var showHomeServer = false
    @AppStorage("practiceRoundTried") private var practiceRoundTried = false
    @Environment(Studio.self) private var studio

    var body: some View {
        HStack(spacing: 9) {
            PicnickAperture()
            Text("Picnick").font(.system(.title, design: .serif, weight: .semibold)).tracking(-0.9)
            Spacer()
            CircleButton(title: "Settings", icon: "gearshape") { studio.panel = .serverSettings }
        }.padding(.vertical, 4)
        Clearing(title: "Sort your\nphotos.")
        VStack(alignment: .leading, spacing: 12) {
            if showHomeServer {
                Text("Choose a library").font(.title2.weight(.semibold))
            }
            Row(title: "Apple Photos", tip: "Review photos on this device", icon: "photo.on.rectangle.angled",
                strong: true) { Task { await studio.openLibrary() } }
            if showHomeServer {
                Row(title: studio.server == nil ? "Connect to server" : studio.serverName,
                    tip: studio.pending > 0 ? "\(studio.pending) changes pending" : "Mac or home server",
                    icon: "externaldrive.connected.to.line.below") { Task { await studio.list() } }
            }
        }
        if !practiceRoundTried {
            Button {
                practiceRoundTried = true
                studio.sample()
            } label: {
                HStack(spacing: 19) {
                    ZStack {
                        ForEach([2, 3, 5], id: \.self) { i in
                            Thumbnail(frame: Frame(id: "sample-\(i)", sample: i))
                                .frame(width: 42, height: 42).clipShape(RoundedRectangle(cornerRadius: 5))
                                .padding(3).background(.white, in: RoundedRectangle(cornerRadius: 7))
                                .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
                                .rotationEffect(.degrees(i == 2 ? -14 : i == 3 ? 5 : 12))
                                .offset(x: i == 2 ? -13 : i == 3 ? 0 : 13)
                        }
                    }.frame(width: 68)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Try a practice round").font(.subheadline.bold()).foregroundStyle(Color.pine)
                        Text("\(Frame.samples.count) samples · No library access needed").font(.caption).foregroundStyle(Color.dim)
                    }
                }.multilineTextAlignment(.leading).frame(maxWidth: .infinity).padding(.vertical, 10)
            }
        }
    }
}

struct Thumbnail: View {
    let frame: Frame
    @State private var image: UIImage?
    var body: some View {
        let shown = image ?? PreviewCache.shared.cachedDisplay(for: frame, small: true)
        Color.ink.opacity(0.07).overlay {
            if let shown { Image(uiImage: shown).resizable().scaledToFit() }
            else { Image(systemName: "photo").foregroundStyle(.secondary) }
        }.task(id: frame) {
            if let cached = PreviewCache.shared.cachedDisplay(for: frame, small: true) {
                image = cached
                return
            }
            image = try? await Preview.load(frame, server: nil, small: true)
        }
    }
}

// The opaque row hides the stem. Keep the hit target and accessibility frame still.
struct SprigStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduced

    func makeBody(configuration: Configuration) -> some View {
        let down = configuration.isPressed
        configuration.label
            .brightness(down ? -0.07 : 0)
            .offset(y: down && !reduced ? 2 : 0)
            .animation(reduced ? nil : .easeOut(duration: 0.12), value: down)
            .background(alignment: .topTrailing) {
                Sprig(open: down)
            }
    }
}

struct Sprig: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    let open: Bool

    var body: some View {
        Image("Bilberry").resizable().frame(width: 48, height: 48)
            .rotationEffect(.degrees(open ? 8 : -8), anchor: .bottom)
            .offset(x: -32, y: open ? -38 : -12)
            .animation(reduced ? nil : .easeInOut(duration: 0.18).delay(open ? 0.125 : 0), value: open)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}
