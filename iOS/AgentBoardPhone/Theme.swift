import CoreText
import SwiftUI

/// The Mac board's tokens (Sources/AgentBoard/UI/Theme.swift), without its AppKit parts.
/// Grafite: dark mode only. Keep the hex values in step with the Mac's.
enum Theme {
    enum Hex {
        /// The light panels of organizational groups, by `ImageGroup.colors` name.
        static let group: [String: UInt32] = ["blue": 0xB5CCFF, "amber": 0xFFD9A8, "rose": 0xFFC4D2, "violet": 0xD5C7FF, "gray": 0xC9CCD3]
        static let accent: UInt32 = 0x1F5BFF
        static let accentText: UInt32 = 0x6B97FF
        static let accentSoft: UInt32 = 0x102A6B
        static let accentTint: UInt32 = 0x163A94
        static let sky: UInt32 = 0x0F1013
        /// Decorative blue (the blob's little clouds).
        static let blueLight: UInt32 = 0x3B6FFF
        static let deep: UInt32 = 0xB5CCFF
        static let ink: UInt32 = 0xF1F2F4
        static let inkMuted: UInt32 = 0xA3A6AE
        static let faint: UInt32 = 0x757880
        static let paper: UInt32 = 0x1B1C21
        static let paperDeep: UInt32 = 0x25272D
        static let window: UInt32 = 0x0A0B0D
        static let plane: UInt32 = 0x131418
        static let canvas: UInt32 = 0x0F1013
        static let dot: UInt32 = 0x24262C
        static let you: UInt32 = 0xFFB86B
        static let onYou: UInt32 = 0x1A0F02
        static let danger: UInt32 = 0xFF6369
        /// Caffeinate's on state: the coffee pack's maroon, cream text on it.
        static let caffeinate: UInt32 = 0x4E0C10
        static let onCaffeinate: UInt32 = 0xFFF4E0
        static let white: UInt32 = 0xFFFFFF
    }

    static func color(_ hex: UInt32) -> Color {
        Color(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    /// Solid blue: primary actions, focus, selection, running. White text on it.
    static let accent = color(Hex.accent)
    /// The accent as text or a small mark on the dark planes.
    static let accentText = color(Hex.accentText)
    /// Selected rows, quiet accent fills; ink text on it.
    static let accentSoft = color(Hex.accentSoft)
    static let accentTint = color(Hex.accentTint)
    static let sky = color(Hex.sky)
    /// Pale blue: strong emphasis. As a fill, `onDeep` text on it.
    static let deep = color(Hex.deep)
    static let onDeep = color(Hex.window)
    static let blueLight = color(Hex.blueLight)
    static let onAccent = Color.white
    static let ink = color(Hex.ink)
    static let inkMuted = color(Hex.inkMuted)
    /// Tertiary marks: counts, hints, placeholders.
    static let faint = color(Hex.faint)
    static let canvas = color(Hex.canvas)
    static let window = color(Hex.window)
    static let plane = color(Hex.plane)
    /// The canvas's faint dot grid.
    static let dot = color(Hex.dot)
    static let surface = color(Hex.paper)
    static let surfaceDeep = color(Hex.paperDeep)
    /// Hairlines, tinted by ink. Use with opacity, and only where a stroke is required.
    static let line = color(Hex.ink)
    /// "Waiting for you", with its text color.
    static let you = color(Hex.you)
    static let onYou = color(Hex.onYou)
    static let danger = color(Hex.danger)
    static let onDanger = color(Hex.window)
    static let caffeinate = color(Hex.caffeinate)
    static let onCaffeinate = color(Hex.onCaffeinate)

    /// Soft continuous (squircle) corners: always `style: .continuous`, never pills.
    enum Radius {
        static let thumb: CGFloat = 8
        static let control: CGFloat = 10
        static let card: CGFloat = 14
        static let dialog: CGFloat = 18
    }

    /// At most this one short, discreet shadow, and never on board elements.
    enum Shadow {
        static let opacity: Double = 0.12
        static let radius: CGFloat = 2
        static let y: CGFloat = 1
    }

    /// The Mac's scale, a step up for a phone held at reading distance.
    enum Font {
        static let headline = SwiftUI.Font.system(size: 26, weight: .bold)
        static let title = SwiftUI.Font.system(size: 17, weight: .semibold)
        static let heading = SwiftUI.Font.system(size: 15, weight: .semibold)
        static let bodySize: CGFloat = 15
        static let body = SwiftUI.Font.system(size: bodySize)
        static let labelSize: CGFloat = 13
        static let label = SwiftUI.Font.system(size: labelSize, weight: .semibold)
        static let captionSize: CGFloat = 12
        static let caption = SwiftUI.Font.system(size: captionSize)
        static let eyebrow = SwiftUI.Font.system(size: 11, weight: .bold)
        static let mono = SwiftUI.Font.system(size: 15, weight: .medium, design: .monospaced)
        static let headlineTracking: CGFloat = -0.4
        static let titleTracking: CGFloat = -0.1
        static let eyebrowTracking: CGFloat = 0.8

        /// The app's own handwriting faces (Sources/AgentBoard/Resources), registered on first use.
        private static let handFaces: Void = {
            for face in ["BoardHand-Regular", "BoardHand-Bold"] {
                if let url = Bundle.main.url(forResource: face, withExtension: "ttf") { CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil) }
            }
        }()

        /// Handwriting leaning to the right, only for what is written on a post-it.
        static func hand(size: CGFloat, bold: Bool = false) -> SwiftUI.Font {
            _ = handFaces
            return .custom(bold ? "BoardHand-Bold" : "BoardHand-Regular", fixedSize: size)
        }
    }

    /// WCAG relative-luminance contrast ratio between two sRGB hex colors.
    static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        func luminance(_ hex: UInt32) -> Double {
            let channels = [hex >> 16 & 0xFF, hex >> 8 & 0xFF, hex & 0xFF].map { value -> Double in
                let c = Double(value) / 255
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
}

/// A solid, firmly rounded button: the house control.
struct SolidButton: ButtonStyle {
    var fill: Color = Theme.accent
    var text: Color = Theme.onAccent

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Font.label)
            .foregroundStyle(text)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(fill.opacity(configuration.isPressed ? 0.85 : 1), in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .animation(.snappy, value: configuration.isPressed)
    }
}
