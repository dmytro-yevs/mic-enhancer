import AppKit
import SwiftUI

/// Colors of the status panel. Text uses the system label colors and the accent is the system
/// blue (not the user's accent, which could clash with the red tints); the translucent fills
/// adapt to dark and light appearance.
enum Palette {
    static let accent = Color(nsColor: .systemBlue)
    static let accentSoft = Color(nsColor: .systemBlue).opacity(0.2)
    static let red = Color(nsColor: .systemRed)
    static let redSoft = Color(nsColor: .systemRed).opacity(0.17)
    static let orange = Color(nsColor: .systemOrange)
    static let tertiary = Color(nsColor: .tertiaryLabelColor)

    static let card = dynamic(dark: .white.withAlphaComponent(0.065), light: .white.withAlphaComponent(0.78))
    static let cardLine = dynamic(dark: .white.withAlphaComponent(0.07), light: .black.withAlphaComponent(0.045))
    static let fill = dynamic(dark: .white.withAlphaComponent(0.08), light: .black.withAlphaComponent(0.05))
    static let fill2 = dynamic(dark: .white.withAlphaComponent(0.15), light: .black.withAlphaComponent(0.085))
    static let hover = dynamic(dark: .white.withAlphaComponent(0.07), light: .black.withAlphaComponent(0.045))
    static let track = dynamic(dark: .white.withAlphaComponent(0.1), light: .black.withAlphaComponent(0.07))
    static let thumb = dynamic(dark: .white.withAlphaComponent(0.24), light: .white)
    static let sliderFill = dynamic(dark: .white.withAlphaComponent(0.9), light: .white)
    static let sliderIcon = Color.black.opacity(0.5)
    static let hair = dynamic(dark: .white.withAlphaComponent(0.09), light: .black.withAlphaComponent(0.08))
    /// Signal before noise removal in the live waveform.
    static let before = dynamic(dark: NSColor(red: 235 / 255, green: 235 / 255, blue: 245 / 255, alpha: 0.26),
                                light: NSColor(red: 60 / 255, green: 60 / 255, blue: 67 / 255, alpha: 0.2))
    /// Noise the denoiser removed.
    static let removed = dynamic(dark: NSColor(red: 1, green: 0x6B / 255, blue: 0x81 / 255, alpha: 1),
                                 light: NSColor(red: 0xF0 / 255, green: 0x47 / 255, blue: 0x6A / 255, alpha: 1))

    private static func dynamic(dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
}

/// A rounded module of the panel.
struct CardBackground: ViewModifier {
    var radius: CGFloat = 12

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Palette.card)
                    .overlay {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(Palette.cardLine, lineWidth: 0.5)
                    }
                    .shadow(color: .black.opacity(0.05), radius: 0.75, y: 0.5)
            }
    }
}

extension View {
    func card(radius: CGFloat = 12) -> some View { modifier(CardBackground(radius: radius)) }
}

/// Plain row or link button: hover fill and a slight press scale.
struct HoverButtonStyle: ButtonStyle {
    var radius: CGFloat = 7
    var pressedScale: CGFloat = 0.98

    func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration, radius: radius, pressedScale: pressedScale)
    }

    private struct HoverBody: View {
        let configuration: Configuration
        let radius: CGFloat
        let pressedScale: CGFloat
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            configuration.label
                .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .background {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(hovering && enabled ? Palette.hover : .clear)
                }
                .scaleEffect(configuration.isPressed ? pressedScale : 1)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.12), value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

/// Small push button (26 pt): neutral fill, or accent with white text.
struct PillButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(prominent ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(Palette.fill2))
                    .brightness(configuration.isPressed ? -0.04 : 0)
            }
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Press feedback only (for circular buttons that draw their own background).
struct PressScaleButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.94

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

enum Format {
    /// "−24", "+6", "0" with a typographic minus.
    static func signed(_ value: Float) -> String {
        let rounded = Int(value.rounded())
        return rounded < 0 ? "\u{2212}\(-rounded)" : rounded > 0 ? "+\(rounded)" : "0"
    }

    /// Level in dB, or "–" for silence.
    static func level(_ db: Float) -> String { db <= -119 ? "\u{2013}" : "\(signed(db)) dB" }
}
