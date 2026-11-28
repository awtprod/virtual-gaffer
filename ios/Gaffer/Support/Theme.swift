import GafferKit
import SwiftUI

/// Gaffer's look: duvetyne-dark slate, chalk text, spike-tape yellow for anything you can press.
/// Light colours are drawn from what the light will actually emit (Kelvin or HSI).
enum Theme {
    static let duvetyne = Color(hex: 0x13161C)
    static let plot = Color(hex: 0x1C222B)
    static let plotLine = Color(hex: 0x2C3440)
    static let chalk = Color(hex: 0xECE8DF)
    static let dimChalk = Color(hex: 0xA0A8B3)
    static let spike = Color(hex: 0xFFC94A)
    static let fail = Color(hex: 0xFF6F5E)
    static let ok = Color(hex: 0x5FD69C)
    /// Live guide "move" status: amber, kept apart from spike yellow (which means "press this").
    static let move = Color(hex: 0xFF9A3C)

    /// Tape label / title face: condensed heavy, like Sharpie on gaffer tape.
    static func tape(_ style: Font.TextStyle = .title3) -> Font {
        .system(style, design: .default, weight: .heavy).width(.condensed)
    }

    static let minTap: CGFloat = 52
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }

    /// Approximate colour of a black-body source (Tanner Helland's fit), for swatches and beams.
    static func kelvin(_ k: Int) -> Color {
        let t = Double(min(40000, max(1000, k))) / 100
        var r: Double, g: Double, b: Double
        if t <= 66 {
            r = 255
            g = 99.4708025861 * log(t) - 161.1195681661
            b = t <= 19 ? 0 : 138.5177312231 * log(t - 10) - 305.0447927307
        } else {
            r = 329.698727446 * pow(t - 60, -0.1332047592)
            g = 288.1221695283 * pow(t - 60, -0.0755148492)
            b = 255
        }
        func c(_ v: Double) -> Double { min(255, max(0, v)) / 255 }
        return Color(.sRGB, red: c(r), green: c(g), blue: c(b), opacity: 1)
    }

    /// What a light setting looks like (off = dark).
    static func emitted(by s: LightSetting?) -> Color {
        guard let s, s.power else { return Theme.plotLine }
        switch s.mode {
        case .cct: return .kelvin(s.cctK ?? 5600)
        case .hsi: return Color(hue: Double(s.hue ?? 0).truncatingRemainder(dividingBy: 360) / 360,
                                saturation: Double(s.saturation ?? 100) / 100, brightness: 1)
        }
    }
}

/// Big spike-tape button for the one thing to do next. Lives at the bottom of the screen.
struct SpikeButtonStyle: ButtonStyle {
    var tint: Color = Theme.spike
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(isEnabled ? Color.black : Theme.dimChalk)
            .frame(maxWidth: .infinity, minHeight: Theme.minTap)
            .padding(.horizontal, 16)
            .background(RoundedRectangle(cornerRadius: 10).fill(isEnabled ? tint : Theme.plotLine))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// Secondary: outlined, same size.
struct OutlineButtonStyle: ButtonStyle {
    var tint: Color = Theme.chalk
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(isEnabled ? tint : Theme.dimChalk.opacity(0.6))
            .frame(maxWidth: .infinity, minHeight: Theme.minTap)
            .padding(.horizontal, 12)
            .background(RoundedRectangle(cornerRadius: 10).strokeBorder(isEnabled ? tint.opacity(0.7) : Theme.plotLine, lineWidth: 1.5))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// A strip of gaffer tape with the light's name written on it.
struct TapeLabel: View {
    var text: String
    var color: Color = Theme.chalk

    var body: some View {
        Text(text)
            .font(Theme.tape(.headline))
            .foregroundStyle(Color.black.opacity(0.85))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Rectangle().fill(color))
    }
}

/// Inline problem/notice with what to do about it.
struct NoticeView: View {
    enum Kind { case failure, warning, success, info }
    var kind: Kind
    var text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text)
                .font(.callout)
                .foregroundStyle(Theme.chalk)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(color.opacity(0.14)))
        .overlay(alignment: .leading) { Rectangle().fill(color).frame(width: 3) }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    private var icon: String {
        switch kind {
        case .failure: return "exclamationmark.octagon.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private var color: Color {
        switch kind {
        case .failure: return Theme.fail
        case .warning: return Theme.spike
        case .success: return Theme.ok
        case .info: return Theme.dimChalk
        }
    }
}

extension PlacementRole {
    var label: String {
        switch self {
        case .key: return "Key"
        case .fill: return "Fill"
        case .back: return "Back"
        case .hair: return "Hair"
        case .background: return "Background"
        case .practical: return "Practical"
        case .accent: return "Accent"
        case .unused: return "Not used"
        case .other: return "Light"
        }
    }
}

extension LightSetting {
    /// "70 %  3800 K  G−5" / "35 %  hue 185°  sat 80" / "Off"
    var summary: String {
        guard power else { return "Off" }
        switch mode {
        case .cct:
            var s = "\(brightness) %  \(cctK ?? 0) K"
            if let gm, gm != 0 { s += gm > 0 ? "  M+\(gm)" : "  G\(gm)" }
            return s
        case .hsi:
            return "\(brightness) %  hue \(hue ?? 0)°  sat \(saturation ?? 0)"
        }
    }
}

extension CameraSettings {
    var lines: [(String, String)] {
        var out: [(String, String)] = []
        if let iso { out.append(("ISO", "\(iso)")) }
        if let shutterAngle { out.append(("Shutter", shutterAngle == shutterAngle.rounded() ? "\(Int(shutterAngle))°" : "\(shutterAngle)°")) }
        if let whiteBalanceK { out.append(("White balance", "\(whiteBalanceK) K")) }
        if let tint { out.append(("Tint", "\(tint)")) }
        if let aperture { out.append(("Aperture", aperture)) }
        if let nd { out.append(("ND", nd)) }
        return out
    }
}

/// Section heading used on long screens.
struct SectionTitle: View {
    var text: String
    var body: some View {
        Text(text)
            .font(Theme.tape(.title3))
            .foregroundStyle(Theme.chalk)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
            .accessibilityAddTraits(.isHeader)
    }
}
