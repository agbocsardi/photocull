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
    static let clearing = load("clearing.png")
    static let lastLight = load("last-light.png")
    static let aperture = load("icon-192.png")
    static let edelweissStem = load("edelweiss-stem.png")
    static let edelweissBuds = load("edelweiss-buds.png")
    static let edelweissCrown = load("edelweiss-crown.png")
    #else
    static let aperture: Image? = Image(decorative: "Aperture")
    static let edelweissStem: Image? = Image(decorative: "EdelweissStem")
    static let edelweissBuds: Image? = Image(decorative: "EdelweissBuds")
    static let edelweissCrown: Image? = Image(decorative: "EdelweissCrown")
    #endif
}

#if os(macOS)
struct ClearingHeader: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let scene = scheme == .dark ? StudioArt.lastLight : StudioArt.clearing {
            scene.resizable()
                .frame(width: 336, height: 224)
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 20, topTrailingRadius: 20))
                .accessibilityHidden(true)
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 8) {
                        PicnickAperture()
                        Text("Picnick")
                            .font(.system(size: 24, weight: .semibold, design: .serif))
                            .foregroundStyle(Color(red: 0.14, green: 0.21, blue: 0.16))
                    }
                    .padding(16)
                }
        } else {
            PicnickAperture().padding(.top, 16)
        }
    }
}
#endif

struct PicnickAperture: View {
    var size: CGFloat = 40

    var body: some View {
        if let aperture = StudioArt.aperture {
            aperture.resizable()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.28))
                .accessibilityHidden(true)
        } else {
            Image(systemName: "camera.aperture").font(.title).accessibilityHidden(true)
        }
    }
}

/// Small Carpathian edelweiss that grows and blooms gradually with session progress (0...1).
struct EdelweissBloom: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    let progress: Double
    var size: CGFloat = 38

    var body: some View {
        let p = max(0, min(1, progress))
        let stemScale = 0.28 + 0.72 * sqrt(p)
        let buds = max(0, min(1, (p - 0.25) / 0.45))
        let crown = max(0, min(1, (p - 0.55) / 0.45))
        let tilt = p * 7 - 5

        ZStack {
            StudioArt.edelweissStem?.resizable().scaledToFit()
                .opacity(p == 0 ? 0.55 : 0.72 + 0.28 * p)
            StudioArt.edelweissBuds?.resizable().scaledToFit()
                .scaleEffect(0.45 + 0.55 * buds, anchor: UnitPoint(x: 0.5, y: 0.55))
                .opacity(buds)
            StudioArt.edelweissCrown?.resizable().scaledToFit()
                .scaleEffect(0.35 + 0.65 * crown, anchor: UnitPoint(x: 0.46, y: 0.32))
                .opacity(crown)
        }
        .frame(width: size, height: size * 1.125)
        .scaleEffect(stemScale, anchor: .bottom)
        .rotationEffect(.degrees(reduced ? 0 : tilt), anchor: .bottom)
        .animation(reduced ? nil : .timingCurve(0.24, 0.58, 0.32, 1, duration: 0.45), value: p)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
