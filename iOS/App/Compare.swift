import SwiftUI

/// Compare only. The underlying round stays on the first frame and a drag
/// here moves both images together, even when they have different dimensions.
struct Compare: View {
    @Environment(\.dismiss) private var dismiss
    let current: UIImage
    let next: UIImage
    @State private var scale: CGFloat = 1
    @State private var baseline: CGFloat = 1
    @State private var offset = CGSize.zero
    @State private var start = CGSize.zero

    var body: some View {
        VStack {
            HStack {
                Text("Compare").font(.headline)
                Spacer()
                Button("Fit") { reset() }.padding(.horizontal)
                CircleButton(title: "Return to this photo", icon: "xmark") { dismiss() }
            }
            GeometryReader { geo in
                let horizontal = geo.size.width > geo.size.height
                let stack = horizontal ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 8))
                stack {
                    pane(current, label: "This photo")
                    pane(next, label: "Next photo")
                }
                .contentShape(Rectangle())
                .gesture(MagnifyGesture().onChanged { value in
                    scale = min(5, max(1, baseline * value.magnification))
                }.onEnded { _ in
                    baseline = scale
                    if scale == 1 { reset() }
                })
                .simultaneousGesture(DragGesture().onChanged { value in
                    let x = geo.size.width * (scale - 1) / (horizontal ? 4 : 2)
                    let y = geo.size.height * (scale - 1) / (horizontal ? 2 : 4)
                    offset = CGSize(width: min(x, max(-x, start.width + value.translation.width)),
                                    height: min(y, max(-y, start.height + value.translation.height)))
                }.onEnded { _ in start = offset })
                .onTapGesture(count: 2) {
                    if scale == 1 { scale = 2.5; baseline = scale } else { reset() }
                }
            }
            Text("Pinch to zoom both photos together.").font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).foregroundStyle(.white).background(.black)
        .preferredColorScheme(.dark)
    }

    private func pane(_ photo: UIImage, label: String) -> some View {
        Color.black.overlay {
            Image(uiImage: photo).resizable().scaledToFit().scaleEffect(scale).offset(offset)
        }.clipped().overlay(alignment: .topLeading) {
            Text(label).font(.caption.bold()).padding(8).background(.black.opacity(0.65), in: Capsule()).padding(6)
        }.accessibilityElement(children: .combine)
    }

    private func reset() {
        scale = 1; baseline = 1; offset = .zero; start = .zero
    }
}
