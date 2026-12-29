// Deck look for the setup window: black, neon cyan / magenta, monospaced, quiet.
import AppKit
import SwiftUI

enum Deck {
    static let cyan = Color(red: 0, green: 0xF0 / 255, blue: 1)
    static let magenta = Color(red: 1, green: 0x2B / 255, blue: 0xD6 / 255)
    static let green = Color(red: 0x05 / 255, green: 1, blue: 0xA1 / 255)
    static let text = Color(red: 0xD8 / 255, green: 0xF6 / 255, blue: 1)
    static let bright = Color(red: 1, green: 1, blue: 1)
    static let dim = Color(red: 0x7B / 255, green: 0x6F / 255, blue: 0x9E / 255)
    static let line = Color(red: 0, green: 0xF0 / 255, blue: 1).opacity(0.22)
    static let panel = Color(red: 0.035, green: 0.01, blue: 0.07)

    /// JetBrains Mono Nerd Font when installed (it is one of the tools), else the system mono face.
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        let face = weight == .bold || weight == .semibold || weight == .heavy
            ? "JetBrainsMonoNFM-Bold" : "JetBrainsMonoNFM-Regular"
        if NSFont(name: face, size: size) != nil { return .custom(face, size: size) }
        return .system(size: size, weight: weight, design: .monospaced)
    }
}

/// Filled neon button for the main action.
struct PrimaryButton: ButtonStyle {
    var color: Color = Deck.cyan
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Deck.mono(12, .bold))
            .tracking(1.5)
            .foregroundColor(.black)
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .background(color.opacity(configuration.isPressed ? 0.7 : 1))
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .shadow(color: color.opacity(enabled ? 0.55 : 0), radius: configuration.isPressed ? 4 : 10)
            .opacity(enabled ? 1 : 0.35)
            .contentShape(Rectangle())
    }
}

/// Outlined button for secondary actions.
struct GhostButton: ButtonStyle {
    var color: Color = Deck.dim
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Deck.mono(12))
            .tracking(1.2)
            .foregroundColor(configuration.isPressed ? Deck.text : color)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(color.opacity(0.6), lineWidth: 1))
            .opacity(enabled ? 1 : 0.35)
            .contentShape(Rectangle())
    }
}

/// Faint CRT scanlines over the whole window.
struct Scanlines: View {
    var body: some View {
        Canvas { ctx, size in
            var y: CGFloat = 0
            while y < size.height {
                ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)), with: .color(Deck.bright.opacity(0.018)))
                y += 3
            }
        }
        .allowsHitTesting(false)
    }
}

/// Small pulsing dot used for "live" statuses.
struct Pulse: View {
    var color: Color = Deck.cyan
    @State private var on = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .shadow(color: color, radius: on ? 6 : 1)
            .opacity(on ? 1 : 0.35)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { on = true }
            }
    }
}
