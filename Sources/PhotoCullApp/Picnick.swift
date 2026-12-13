import SwiftUI

// Shared with iOS. Only the welcome and library surfaces use this light.
struct PicnickPaper: View {
    var body: some View {
        #if os(macOS)
        let paper = Palette.paper
        #else
        let paper = Color.paper
        #endif
        LinearGradient(colors: [Color(red: 0.93, green: 0.73, blue: 0.34).opacity(0.10),
                                .clear, Color(red: 0.29, green: 0.41, blue: 0.24).opacity(0.09)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .background(paper)
            .allowsHitTesting(false)
    }
}

private enum StudioArt {
    #if os(macOS)
    // The Mac bundle includes the PWA. swift run uses the checkout's copy.
    private static func load(_ file: String) -> Image? {
        let path = "pwa/icons/" + file
        let url = Bundle.main.resourceURL?.appendingPathComponent(path)
        guard let image = url.flatMap({ NSImage(contentsOf: $0) }) ?? NSImage(contentsOfFile: path)
        else { return nil }
        return Image(nsImage: image)
    }
    static let aperture = load("icon-192.png")
    static let sprig = load("bilberry.png")
    static let bird = load("bullfinch.png")
    #else
    static let aperture: Image? = Image("Aperture")
    static let sprig: Image? = Image("Bilberry")
    static let bird: Image? = Image("Bullfinch")
    #endif
}

struct PicnickAperture: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Binding var revealed: Bool
    var size: CGFloat = 40

    var body: some View {
        if let aperture = StudioArt.aperture, StudioArt.bird != nil {
            Button { revealed.toggle() } label: {
                aperture.resizable()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.28))
                    .rotationEffect(.degrees(revealed && !reduced ? -9 : 0))
                    .animation(reduced ? nil : .easeOut(duration: 0.15), value: revealed)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Tab belongs to pane navigation in the Mac review window.
            .keyboardShortcut("b", modifiers: [.command, .option])
            .accessibilityLabel("Picnick aperture")
            .accessibilityValue(revealed ? "Bullfinch visible" : "Bullfinch hidden")
            .help(revealed ? "Hide the bullfinch" : "Look behind the edge")
        } else {
            Image(systemName: "camera.aperture").font(.title).accessibilityHidden(true)
        }
    }
}

// Attach behind an opaque top edge. The fixed window clips the hidden part of
// the drawings even at rounded corners and never enlarges the row's hit area.
struct PicnickPerch: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    let revealed: Bool
    var rustle = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let bird = StudioArt.bird {
                bird.resizable().frame(width: 78, height: 52)
                    .rotationEffect(.degrees(revealed ? -6 : 12), anchor: .bottom)
                    .offset(x: revealed ? 51 : 64, y: revealed ? 10 : 74)
                    .animation(reduced ? nil : .easeInOut(duration: 0.26).delay(revealed ? 0.17 : 0),
                               value: revealed)
            }
            if let sprig = StudioArt.sprig {
                sprig.resizable().frame(width: 58, height: 58)
                    .rotationEffect(.degrees(revealed || rustle ? 6 : -8), anchor: .bottom)
                    .offset(x: 6, y: revealed ? 11 : rustle ? 26 : 44)
                    .animation(reduced ? nil : .easeInOut(duration: 0.18).delay(revealed || rustle ? 0.125 : 0),
                               value: revealed || rustle)
            }
        }
        .frame(width: 136, height: 60, alignment: .topLeading)
        .clipped()
        .offset(x: -16, y: -60)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
