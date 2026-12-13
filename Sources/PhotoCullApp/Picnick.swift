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
    static let edelweiss: [Image?] = (1...5).map { load("edelweiss-\($0).png") }
    #else
    static let aperture: Image? = Image(decorative: "Aperture")
    static let edelweiss: [Image?] = (1...5).map { Image(decorative: "Edelweiss\($0)") }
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

/// Carpathian edelweiss that grows smoothly through five pre-rendered PNG stages (sprout → full bloom).
struct EdelweissBloom: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    let progress: Double
    var size: CGFloat = 38

    static func opacity(for index: Int, progress: Double) -> Double {
        let t = max(0, min(1, progress)) * 4.0
        let dist = abs(t - Double(index))
        return max(0, 1 - dist)
    }

    var body: some View {
        let p = max(0, min(1, progress))
        ZStack {
            ForEach(0..<StudioArt.edelweiss.count, id: \.self) { index in
                if let sprite = StudioArt.edelweiss[index] {
                    sprite.resizable().scaledToFit()
                        .opacity(Self.opacity(for: index, progress: p))
                }
            }
        }
        .frame(width: size, height: size * 1.125)
        .animation(reduced ? nil : .easeInOut(duration: 0.42), value: p)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
