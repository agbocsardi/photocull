import SwiftUI
import PhotoCullCore

/// Equal side columns keep the decision targets stationary as counts and labels change.
struct ReviewBar: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                progress.frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)
                decisions(compact: false)
                options(compact: false).frame(minWidth: 180, maxWidth: .infinity, alignment: .trailing)
            }
            HStack {
                options(compact: true)
                Spacer(minLength: 0)
                decisions(compact: false)
                Spacer(minLength: 0)
                remaining
            }
            HStack(spacing: 4) {
                options(compact: true)
                Spacer(minLength: 0)
                decisions(compact: true)
                Spacer(minLength: 0)
                remaining
            }
        }
        .padding(.horizontal, Metric.elementGap)
        .frame(height: 52)
        .disabled(app.commandMode || app.bulkOperation != nil)
    }

    private var row: SessionRow? { app.sessions.first { $0.date == app.activeDate } }

    private var progress: some View {
        HStack(spacing: Metric.elementGap) {
            PaneBadge(number: 4, focused: app.focusedPane == .filmstrip)
            if let row {
                VStack(alignment: .leading, spacing: 5) {
                    Text(row.undecided == 0 ? "Reviewed" : "\(row.undecided) left")
                        .font(Typo.callout.weight(.semibold)).monospacedDigit()
                    ProgressLine(value: row.progress, tint: row.undecided == 0 ? Palette.keep : Palette.accent)
                }
                .frame(width: 86)
                .help("\(row.keep) kept, \(row.reject) rejected, \(row.undecided) undecided")
                if row.total > 0 {
                    EdelweissBloom(progress: row.progress, size: 34)
                }
            }
            remaining
        }
        .padding(.leading, Metric.elementGap)
    }

    @ViewBuilder private var remaining: some View {
        if row?.undecided == 0 {
            tool("checkmark.circle.fill", "Review counts before finalizing this session (⌘F)") {
                app.beginFinalizeCurrent()
            }.foregroundStyle(Palette.keep)
        } else {
            tool("arrow.right.to.line", "Jump to the next undecided photo, wrapping around (U)") {
                app.jumpToRemaining()
            }
        }
    }

    private func options(compact: Bool) -> some View {
        HStack(spacing: 4) {
            tool("arrow.uturn.backward", "Undo last edit (⌘Z)") { app.undo() }
                .disabled(!app.canUndoEdit)
            Menu {
                Picker("After marking", selection: $app.advanceMode) {
                    ForEach(AdvanceMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Button("Jump to Next Undecided") { app.jumpToRemaining() }
                Button("Finalize Session…") { app.beginFinalizeCurrent() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: app.advanceMode == .stay ? "pause.fill" : "forward.end")
                    if !compact { Text(app.advanceMode.rawValue).font(Typo.callout) }
                }
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("After marking a photo: \(app.advanceMode.rawValue)")
            .accessibilityLabel("After marking: \(app.advanceMode.rawValue)")
        }
        .padding(.trailing, compact ? 0 : Metric.elementGap)
    }

    private func decisions(compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : Metric.elementGap) {
            tool("chevron.left", "Previous photo (←)") { app.nav(.prev) }
                .disabled(app.index == 0)
            mark(.keep, compact: compact)
            mark(.reject, compact: compact)
            tool("chevron.right", "Next photo (→)") { app.nav(.next) }
                .disabled(app.index + 1 == app.pairs.count)
        }
        .fixedSize()
    }

    private func mark(_ decision: Decision, compact: Bool) -> some View {
        let active = app.currentDecision == decision
        let title = decision == .keep ? "Keep" : "Reject"
        let key = decision == .keep ? "Z" : "X"
        let tip = active ? "Clear \(title.lowercased()) (\(key))" : "\(title) (\(key))"
        return Button { app.mark(decision) } label: {
            HStack(spacing: 7) {
                Image(systemName: decision == .keep ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(Typo.iconMedium)
                    .foregroundStyle(active ? Palette.onDecision : decision.color)
                if !compact {
                    Text(title)
                        .font(Typo.headline)
                        .foregroundStyle(active ? Palette.onDecision : Palette.label)
                        .fixedSize()
                    Spacer(minLength: 0)
                    Keycap(key: key, inverted: active)
                }
            }
            .padding(.horizontal, compact ? 0 : 12)
            .frame(width: compact ? 38 : 132, height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(ReviewButtonStyle(tint: decision.color, selected: active))
        .help(tip).accessibilityLabel(tip)
        .accessibilityAddTraits(active ? .isSelected : [])
        .focusable(false)
    }

    private func tool(_ symbol: String, _ tip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(Typo.iconMedium)
                .frame(width: 28, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).focusable(false)
        .help(tip).accessibilityLabel(tip)
    }
}

private struct ReviewButtonStyle: ButtonStyle {
    let tint: Color
    let selected: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        configuration.label
            .background(
                shape.fill(selected ? tint : tint.opacity(hovering ? 0.20 : 0.12))
            )
            .overlay(
                shape.strokeBorder(
                    selected ? Color.white.opacity(0.18) : tint.opacity(hovering ? 0.55 : 0.34),
                    lineWidth: 1
                )
            )
            .shadow(color: selected ? tint.opacity(0.22) : .black.opacity(0.12), radius: selected ? 4 : 1, y: 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .offset(y: configuration.isPressed && !reduceMotion ? 1 : 0)
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : Motion.fast, value: hovering)
            .animation(reduceMotion ? nil : Motion.fast, value: configuration.isPressed)
            .animation(reduceMotion ? nil : Motion.fast, value: selected)
    }
}
