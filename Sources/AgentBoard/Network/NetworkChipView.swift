import Orchestration
import SwiftUI

/// The state of a project's network on each host that has one, small and quiet: a mark per host
/// on its own fill, its state and host in the tooltip. Sign-in needed says so in words when it
/// is the only one.
struct NetworkChips: View {
    let chips: [NetworkStore.Chip]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(chips) { chip in
                NetworkChip(chip: chip, showsText: chips.count == 1)
            }
        }
    }
}

struct NetworkChip: View {
    let chip: NetworkStore.Chip
    var showsText = false

    /// A mark and the fill under it, each pair passing AA: up in the accent, connecting and off
    /// muted, waiting for the user in amber, an error in red.
    private var style: (symbol: String, ink: Color, fill: Color) {
        switch chip.state {
        case .up: ("network", Theme.accentText, Theme.surfaceDeep)
        case .connecting: ("ellipsis", Theme.inkMuted, Theme.surfaceDeep)
        case .needsAuth: ("key.fill", Theme.onYou, Theme.you)
        case .failed: ("exclamationmark.triangle.fill", Theme.danger, Theme.surfaceDeep)
        case .down: ("network.slash", Theme.inkMuted, Theme.surfaceDeep)
        }
    }

    /// The host and the state; for a failure, what went wrong.
    var help: String {
        let said = chip.state == .failed ? chip.error ?? chip.state.label : chip.state.label
        return L("\(chip.hostName): \(said)")
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: style.symbol).font(Theme.Font.caption.weight(.bold))
            if showsText && chip.state == .needsAuth {
                Text(chip.state.label).font(Theme.Font.caption.weight(.semibold)).lineLimit(1)
            }
        }
        .foregroundStyle(style.ink)
        .padding(.horizontal, 5)
        .frame(minWidth: 20, minHeight: 20)
        .background(style.fill, in: .rect(cornerRadius: Theme.Radius.thumb, style: .continuous))
        .animation(.snappy(duration: 0.2), value: chip.state)
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(help)
    }
}
