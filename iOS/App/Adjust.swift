import SwiftUI

struct Adjust: View {
    let frame: Frame
    let image: UIImage
    @Environment(Studio.self) private var studio
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var height
    @State private var draft: CropDraft
    @State private var initial: CGRect?
    @State private var failure: String?

    init(frame: Frame, image: UIImage) {
        self.frame = frame
        self.image = image
        _draft = State(initialValue: CropDraft(frame.edits))
    }

    private var turned: CGSize { draft.edits.turnedSize(image.size) }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Button("Cancel") { dismiss() }.frame(minHeight: 44)
                Spacer()
                Text("Crop & tilt").font(.headline)
                Spacer()
                Button("Apply") {
                    if studio.adjust(draft.edits, for: frame) { dismiss() }
                    else { failure = studio.notice ?? "This photo can’t be edited right now."; studio.notice = nil }
                }
                .font(.headline).foregroundStyle(Color.ink).padding(.horizontal, 18)
                .frame(minHeight: 42).background(Color.mintPaper, in: Capsule())
                .disabled(!studio.canEdit)
            }
            if height == .compact {
                HStack { canvas; controls.frame(width: 290) }
            } else {
                canvas
                controls.frame(maxWidth: 540)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .foregroundStyle(.white).background(Color(red: 0.06, green: 0.095, blue: 0.09).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .alert("Couldn’t apply edits", isPresented: Binding(get: { failure != nil }, set: { _ in failure = nil })) {
            Button("OK") {}
        } message: { Text(failure ?? "") }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            HStack {
                CircleButton(title: "Rotate left", icon: "rotate.left") { draft.turn(-1, source: image.size) }
                CircleButton(title: "Rotate right", icon: "rotate.right") { draft.turn(1, source: image.size) }
                Spacer()
                Menu {
                    ForEach(CropAspect.allCases, id: \.self) { preset in
                        Button {
                            draft.constrain(preset, size: turned)
                        } label: {
                            if draft.aspect == preset { Label(preset.rawValue, systemImage: "checkmark") }
                            else { Text(preset.rawValue) }
                        }
                    }
                } label: {
                    Label(draft.aspect.rawValue, systemImage: "aspectratio").font(.subheadline.bold())
                        .padding(.horizontal, 14).frame(minHeight: 44).background(.white.opacity(0.1), in: Capsule())
                }.accessibilityLabel("Crop ratio, \(draft.aspect.rawValue)")
                Spacer()
                Button("Reset") { draft = CropDraft(PhotoEdits()) }.frame(minHeight: 44)
            }
            HStack {
                Button("Tilt −0.25°", systemImage: "minus") { draft.tilt = max(-45, draft.tilt - 0.25) }
                    .labelStyle(.iconOnly).frame(minWidth: 34, minHeight: 44)
                Slider(value: $draft.tilt, in: -45...45, step: 0.25)
                    .tint(.mint).accessibilityLabel("Tilt")
                    .accessibilityValue(String(format: "%.2f degrees", draft.tilt))
                Button("Tilt +0.25°", systemImage: "plus") { draft.tilt = min(45, draft.tilt + 0.25) }
                    .labelStyle(.iconOnly).frame(minWidth: 34, minHeight: 44)
                Button { draft.tilt = 0 } label: {
                    Text(String(format: "%+.2f°", draft.tilt)).font(.subheadline.monospacedDigit())
                        .frame(minWidth: 68, minHeight: 44)
                }.accessibilityLabel("Reset tilt")
            }
            if height != .compact {
                Text("Drag the frame to crop. Tap the angle to level.")
                    .font(.footnote).foregroundStyle(.white.opacity(0.75))
            }
        }
    }

    private var canvas: some View {
        GeometryReader { geo in
            let scale = min(geo.size.width / turned.width, geo.size.height / turned.height)
            let size = CGSize(width: turned.width * scale, height: turned.height * scale)
            let box = draft.region.applying(.init(scaleX: size.width, y: size.height))
            ZStack {
                Image(uiImage: image).resizable()
                    .frame(width: image.size.width * scale, height: image.size.height * scale)
                    .rotationEffect(.degrees(Double(draft.rotation) * 90 + draft.tilt))
                    .scaleEffect(draft.edits.coverScale(image.size))
                    .frame(width: size.width, height: size.height).clipped()
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: size))
                    path.addRect(box)
                }.fill(.black.opacity(0.58), style: FillStyle(eoFill: true))
                guides(box)
            }
            .frame(width: size.width, height: size.height)
            .padding(18).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                let start = initial ?? draft.region
                initial = start
                let point = CGPoint(x: value.startLocation.x - 18, y: value.startLocation.y - 18)
                draft.drag(from: start, point: point, delta: value.translation, size: size)
            }.onEnded { _ in initial = nil })
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }.padding(8)
    }

    private func guides(_ box: CGRect) -> some View {
        ZStack {
            Path { p in
                p.addRect(box)
                for i in [1.0 / 3, 2.0 / 3] {
                    let x = box.minX + i * box.width
                    let y = box.minY + i * box.height
                    p.move(to: CGPoint(x: x, y: box.minY)); p.addLine(to: CGPoint(x: x, y: box.maxY))
                    p.move(to: CGPoint(x: box.minX, y: y)); p.addLine(to: CGPoint(x: box.maxX, y: y))
                }
            }.stroke(.white.opacity(0.8), lineWidth: 0.8)
            Path { p in
                let length = min(19, box.width / 5, box.height / 5)
                for x in [box.minX, box.maxX] {
                    for y in [box.minY, box.maxY] {
                        p.move(to: CGPoint(x: x, y: y + (y == box.minY ? length : -length)))
                        p.addLine(to: CGPoint(x: x, y: y))
                        p.addLine(to: CGPoint(x: x + (x == box.minX ? length : -length), y: y))
                    }
                    p.move(to: CGPoint(x: x, y: box.midY - length / 2))
                    p.addLine(to: CGPoint(x: x, y: box.midY + length / 2))
                }
                for y in [box.minY, box.maxY] {
                    p.move(to: CGPoint(x: box.midX - length / 2, y: y))
                    p.addLine(to: CGPoint(x: box.midX + length / 2, y: y))
                }
            }.stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
        }.shadow(color: .black.opacity(0.55), radius: 2)
    }
}
