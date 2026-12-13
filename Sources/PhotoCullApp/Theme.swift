import SwiftUI
import AppKit
import PhotoCullCore

// Theme.swift — the native macOS design system for PhotoCull.
//
// Follows Apple's HIG via the macos-design-skill references:
//  - semantic, appearance-aware colors (no hard-coded dark palette, no forced scheme)
//  - SF Pro for UI, SF Mono only for technical values
//  - materials/vibrancy for sidebar, toolbar, filmstrip and floating chrome
//  - layered shadows (the `0 0 0 0.5px` edge definition is the signature macOS look)
//  - an 8pt spacing grid, native control heights and corner radii
//
// Rule: panes must not carry raw numbers. Every inset, size and font comes from
// Metric / Typo / Palette so the four panes stay consistent.

// MARK: - Color

/// Semantic colors. These follow the system appearance (light/dark) and the
/// user's accent color, so the app looks at home in either mode.
enum Palette {
    private static func paperTone(_ day: UInt32, _ night: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? night : day
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let paper = paperTone(0xFAF6E9, 0x1D2924)
    static let raised = paperTone(0xFFFAEB, 0x293831)
    static let ink = paperTone(0x243529, 0xFAF6E9)
    static let quiet = paperTone(0x646A58, 0xBDC7B5)
    static let moss = paperTone(0x48683D, 0xB3CD98)
    static let onDecision = paperTone(0xFFFAEB, 0x18241E)
    static let canvas = Color(nsColor: NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(white: dark ? 0.065 : 0.88, alpha: 1)
    })
    static let window        = Color(nsColor: .windowBackgroundColor)
    static let content       = Color(nsColor: .controlBackgroundColor)
    /// One step above `content` — used for raised surfaces.
    static let elevated      = Color(nsColor: .textBackgroundColor)

    static let label         = Color(nsColor: .labelColor)
    static let secondary     = Color(nsColor: .secondaryLabelColor)
    static let tertiary      = Color(nsColor: .tertiaryLabelColor)
    static let quaternary    = Color(nsColor: .quaternaryLabelColor)

    static let separator     = Color(nsColor: .separatorColor)
    static let border        = Color(nsColor: .separatorColor).opacity(0.6)

    static let accent        = moss
    static let hover         = moss.opacity(0.12)

    // Semantic cull states in the studio Carpathian palette (moss, terracotta ember, ochre, bilberry).
    static let keep          = paperTone(0x48683D, 0x9BC489)
    static let reject        = paperTone(0xA64430, 0xE38B6F)
    static let undecided     = Color(nsColor: .tertiaryLabelColor)
    static let crop          = paperTone(0xC68F2D, 0xEDB956)
    static let raw           = paperTone(0x4B6B8C, 0x86A8C2)
    static let warning       = paperTone(0xB86A2B, 0xEDB956)
}

// MARK: - Typography

/// Apple's type scale. macOS apps use smaller type than the web: 13pt body.
/// Only technical values (file names, numbers, keycaps) use the monospaced face.
/// Nothing in the app may render below 9pt.
enum Typo {
    static let largeTitle = Font.system(size: 26, weight: .bold)
    static let title1     = Font.system(size: 22, weight: .regular)
    static let title2     = Font.system(size: 17, weight: .regular)
    static let invitation = Font.system(.title2, design: .serif).weight(.medium)
    static let title3     = Font.system(size: 15, weight: .semibold)
    static let headline   = Font.system(size: 13, weight: .semibold)
    static let body       = Font.system(size: 13, weight: .regular)
    static let callout    = Font.system(size: 12, weight: .regular)
    static let caption    = Font.system(size: 11, weight: .regular)
    static let mini       = Font.system(size: 9,  weight: .medium)

    /// Tabular figures for counters so digits do not jitter while navigating.
    static let number     = Font.system(size: 11, weight: .medium).monospacedDigit()
    static let numberBold = Font.system(size: 13, weight: .semibold).monospacedDigit()

    /// Filenames, paths and keycaps only.
    static let mono       = Font.system(size: 11, weight: .regular, design: .monospaced)

    /// Small-caps pane and group headers. Pair with `.tracking(0.4)`.
    static let sectionHeader = Font.system(size: 10, weight: .semibold)

    // SF Symbol sizes.
    static let iconLarge  = Font.system(size: 30, weight: .light)
    static let iconMedium = Font.system(size: 14, weight: .regular)
    static let iconSmall  = Font.system(size: 12, weight: .regular)
    static let iconTiny   = Font.system(size: 9,  weight: .medium)
}

// MARK: - Metrics

enum Metric {
    /// The single inset used by every pane header, row and strip. Keeping one
    /// value is what makes the four panes line up. 16pt matches the content
    /// inset native sidebars and inspectors use; 12pt measured too tight
    /// against the window edge for a filled badge.
    static let paneInset: CGFloat = 16

    static let sectionGap: CGFloat     = 24
    static let elementGap: CGFloat     = 8

    static let controlHeight: CGFloat   = 28
    static let statusHeight: CGFloat    = 26
    static let sidebarRow: CGFloat      = 34
    static let filmstripHeight: CGFloat = 116
    static let inspectorWidth: CGFloat  = 260
    static let sidebarMin: CGFloat      = 200
    static let sidebarIdeal: CGFloat    = 232

    /// Fit the whole image in this slot. Portraits display upright; landscape
    /// images keep their own ratio. The selection ring uses the fitted size.
    static let thumbWidth: CGFloat  = 100
    static let thumbHeight: CGFloat = 80

    static let inspectorLabelWidth: CGFloat = 64

    static let radiusCard: CGFloat   = 8
    static let radiusButton: CGFloat = 6
    static let radiusBadge: CGFloat  = 4
    static let radiusThumb: CGFloat  = 6

    /// Padding between the photo and the edges of the canvas.
    static let canvasPad: CGFloat = 24
    /// Distance from the window bottom for floating chrome (toast, command bar).
    static let floatingBottom: CGFloat = 40

    static let sheetPadding: CGFloat      = 20
    static let sheetGroupPadding: CGFloat = 14
}

// MARK: - Motion

enum Motion {
    static let fast   = Animation.easeOut(duration: 0.15)
    static let normal = Animation.timingCurve(0.25, 0.46, 0.45, 0.94, duration: 0.25)
    static let spring = Animation.spring(response: 0.32, dampingFraction: 0.82)
}

// MARK: - Layered shadows

extension View {
    /// Cards and buttons. `visible: false` drops the modifier entirely so
    /// cheap frames (e.g. non-highlighted filmstrip cells) pay nothing.
    func shadowSubtle(_ visible: Bool = true) -> some View {
        Group {
            if visible {
                shadow(color: .black.opacity(0.16), radius: 1, x: 0, y: 1)
            } else {
                self
            }
        }
    }

    /// Popovers, dropdowns, the floating action bar.
    func shadowMedium() -> some View {
        shadow(color: .black.opacity(0.22), radius: 8, x: 0, y: 4)
    }

    /// A hairline edge, used where a real border would be too heavy.
    func hairlineBorder(_ radius: CGFloat = Metric.radiusCard,
                        color: Color = Palette.border) -> some View {
        overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(color, lineWidth: 0.5)
        )
    }
}

// MARK: - Materials

enum Surface {
    /// Sidebar, toolbar, filmstrip, status bar — anything that lets the desktop through.
    static let chrome: Material = .bar
    static let panel: Material  = .regularMaterial
    static let floating: Material = .thickMaterial
}

// MARK: - Model presentation

extension Decision {
    var color: Color {
        switch self {
        case .keep: return Palette.keep
        case .reject: return Palette.reject
        case .undecided: return Palette.undecided
        }
    }
    var label: String { rawValue.uppercased() }
}

extension FolderStatus {
    var color: Color {
        switch self {
        case .empty, .unstarted: return Palette.secondary
        case .inProgress: return Palette.warning
        case .complete: return Palette.keep
        }
    }
}

// MARK: - Components

/// Studio-tinted status badge. Uses deep spruce / warm paper ink when filled.
struct DecisionBadge: View {
    let text: String
    var color: Color = Palette.secondary
    var filled: Bool = false
    var compact: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metric.radiusBadge + 1, style: .continuous)
        Text(text)
            .font(compact ? Typo.mini : Typo.caption.weight(.semibold))
            .tracking(0.3)
            .foregroundStyle(filled ? Palette.onDecision : color)
            .padding(.horizontal, compact ? 5 : 7)
            .padding(.vertical, compact ? 2 : 3)
            .background(shape.fill(filled ? color : color.opacity(0.14)))
            .overlay(shape.strokeBorder(color.opacity(filled ? 0 : 0.32), lineWidth: 0.5))
    }
}

/// Keycap in the macOS cheat-sheet style: quiet, monospaced, low contrast.
struct Keycap: View {
    let key: String
    var inverted: Bool = false
    var body: some View {
        Text(key)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(inverted ? Palette.onDecision.opacity(0.85) : Palette.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(inverted ? Palette.onDecision.opacity(0.14) : Palette.quaternary.opacity(0.45))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(inverted ? Palette.onDecision.opacity(0.24) : Palette.separator, lineWidth: 0.5)
            )
    }
}

/// The numeral that identifies a pane. Panes are addressable with the 1-4 keys,
/// so each one is labelled and lights up while it has keyboard focus.
struct PaneBadge: View {
    let number: Int
    var focused: Bool = false

    var body: some View {
        Text("\(number)")
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(focused ? Palette.onDecision : Palette.secondary)
            .frame(width: 16, height: 16)
            .background(
                Circle().fill(focused ? Palette.accent : Palette.secondary.opacity(0.16))
            )
            .overlay(
                Circle().strokeBorder(focused ? Color.clear : Palette.secondary.opacity(0.4),
                                      lineWidth: 1)
            )
            .animation(Motion.fast, value: focused)
    }
}

/// Button that behaves like a native toolbar control: hover tint, press feedback.
struct ToolbarButtonStyle: ButtonStyle {
    var prominent: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        ToolbarButtonBody(prominent: prominent, configuration: configuration)
    }
}

private struct ToolbarButtonBody: View {
    let prominent: Bool
    let configuration: ToolbarButtonStyle.Configuration
    @StateObject private var hover = ViewState(false)

    var body: some View {
        configuration.label
            .font(Typo.body)
            .foregroundStyle(prominent ? Palette.onDecision : Palette.label)
            .padding(.horizontal, Metric.elementGap)
            .frame(height: Metric.controlHeight)
            .background(
                RoundedRectangle(cornerRadius: Metric.radiusButton, style: .continuous)
                    .fill(background)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Metric.radiusButton, style: .continuous)
                    .strokeBorder(Palette.separator, lineWidth: prominent ? 0 : 0.5)
            )
            .opacity(configuration.isPressed ? 0.7 : 1)
            .onHover { hover.value = $0 }
    }

    private var background: Color {
        if prominent { return Palette.accent }
        return hover.value ? Palette.hover : Color.clear
    }
}

/// Native-style empty state: icon, one line of explanation, optional call to action.
struct EmptyState: View {
    private var hasClearing: Bool { library && icon != "exclamationmark.triangle" }
    var library = false
    let icon: String
    let title: String
    var message: String?
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        Group {
            if library {
                ViewThatFits {
                    if hasClearing {
                        VStack(spacing: 0) {
                            ClearingHeader()
                            content(showIcon: false)
                                .padding(20)
                                .frame(width: 336)
                        }
                    }
                    content().padding(24)
                }
                .background {
                    RoundedRectangle(cornerRadius: 20)
                        .fill(Palette.raised)
                        .shadow(color: .black.opacity(0.09), radius: 8, y: 4)
                }
            } else {
                content()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Metric.sectionGap)
    }

    private func content(showIcon: Bool = true) -> some View {
        VStack(spacing: Metric.elementGap + 2) {
            if showIcon && hasClearing {
                PicnickAperture(size: 56)
            } else if showIcon {
                Image(systemName: icon)
                    .font(Typo.iconLarge)
                    .foregroundStyle(icon == "exclamationmark.triangle" ? Palette.warning : Palette.moss)
            }
            Text(title)
                .font(Typo.invitation)
                .multilineTextAlignment(.center)
                .foregroundStyle(library ? Palette.ink : Palette.label)
            if let message {
                Text(message)
                    .font(Typo.callout)
                    .foregroundStyle(library ? Palette.quiet : Palette.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
            if let actionTitle, let action {
                if hasClearing {
                    Button(actionTitle, action: action)
                        .buttonStyle(.borderedProminent)
                        .tint(Palette.moss)
                        .foregroundStyle(Palette.raised)
                        .controlSize(.large)
                } else {
                    Button(actionTitle, action: action)
                        .buttonStyle(ToolbarButtonStyle(prominent: true))
                        .padding(.top, 2)
                }
            }
        }
    }
}

/// Two-column inspector row: label left, value right. One padding value, one
/// label width, shared by every inspector row in the app.
struct InspectorRow<Content: View>: View {
    let label: String
    var value: String?
    var mono: Bool = false
    var tint: Color?
    @ViewBuilder var content: () -> Content

    init(label: String, value: String?, mono: Bool = false, tint: Color? = nil,
         @ViewBuilder content: @escaping () -> Content = { EmptyView() }) {
        self.label = label
        self.value = value
        self.mono = mono
        self.tint = tint
        self.content = content
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metric.elementGap) {
            Text(label)
                .font(Typo.caption)
                .foregroundStyle(Palette.tertiary)
                .frame(width: Metric.inspectorLabelWidth, alignment: .leading)
            if let value, !value.isEmpty {
                Text(value)
                    .font(mono ? Typo.mono : Typo.callout)
                    .foregroundStyle(tint ?? Palette.label)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            content()
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }
}

/// Section header in the small-caps style used by native sidebars and inspectors.
/// Generic trailing content (instead of `AnyView`) keeps structural diffing
/// working across the four panes.
struct SectionHeader<Trailing: View>: View {
    let text: String
    var number: Int?
    var focused: Bool
    var trailing: Trailing

    init(text: String, number: Int? = nil, focused: Bool = false,
         @ViewBuilder trailing: () -> Trailing) {
        self.text = text
        self.number = number
        self.focused = focused
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: Metric.elementGap - 2) {
            if let number { PaneBadge(number: number, focused: focused) }
            Text(text.uppercased())
                .font(Typo.sectionHeader)
                .tracking(0.4)
                .foregroundStyle(focused ? Palette.label : Palette.secondary)
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, Metric.paneInset)
        .padding(.top, Metric.paneInset)
        .padding(.bottom, Metric.paneInset - 4)
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(text: String, number: Int? = nil, focused: Bool = false) {
        self.init(text: text, number: number, focused: focused) { EmptyView() }
    }
}

/// Thin progress line used in session rows and review bar.
struct ProgressLine: View {
    let value: Double
    var tint: Color = Palette.accent
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.quaternary.opacity(0.35))
                Capsule().fill(tint.opacity(0.92))
                    .frame(width: max(0, min(1, value)) * geo.size.width)
            }
        }
        .frame(height: 3.5)
        .animation(Motion.fast, value: value)
    }
}

// MARK: - ViewState

/// Replacement for `@State`.
///
/// A CommandLineTools-only Swift toolchain ships no SwiftUIMacros plugin, so the
/// `@State` macro cannot be expanded. `@StateObject` is an ordinary property
/// wrapper and works, so local view state lives here instead.
final class ViewState<Value>: ObservableObject {
    @Published var value: Value
    init(_ value: Value) { self.value = value }
}
