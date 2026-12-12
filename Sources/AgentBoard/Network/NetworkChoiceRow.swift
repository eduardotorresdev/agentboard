import SwiftUI

/// One option among several, on its own fill: its name, one line saying what it does, and a
/// check when chosen.
struct NetworkChoiceRow: View {
    let title: String
    let detail: String
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Theme.Font.heading).foregroundStyle(Theme.ink)
                    Text(detail)
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark").font(Theme.Font.caption.weight(.bold)).foregroundStyle(Theme.accentText)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Theme.accentSoft : Theme.surfaceDeep, in: .rect(cornerRadius: Theme.Radius.control, style: .continuous))
            .brightness(isHovered && !isSelected ? 0.04 : 0)
            .contentShape(.rect(cornerRadius: Theme.Radius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { inside in withAnimation(.snappy(duration: 0.15)) { isHovered = inside } }
        .animation(.snappy(duration: 0.2), value: isSelected)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

/// A small button on its own fill, for the rows of a list.
struct NetworkCompactButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Font.caption.weight(.semibold))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Theme.surfaceDeep, in: .rect(cornerRadius: Theme.Radius.thumb, style: .continuous))
            .brightness(configuration.isPressed ? -0.06 : 0)
            .contentShape(.rect)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

/// The names of the VPN protocols `openconnect` speaks, with what each is: protocol names, so
/// not translated.
enum VpnProtocols {
    static func title(_ id: String) -> String {
        switch id {
        case "openvpn": "OpenVPN"
        case "anyconnect": "AnyConnect"
        case "gp": "GlobalProtect"
        case "pulse": "Pulse"
        case "nc": "Juniper"
        case "fortinet": "Fortinet"
        case "f5": "F5"
        case "array": "Array"
        default: id
        }
    }
}
