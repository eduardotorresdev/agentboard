import AgentRuntime
import SwiftUI

/// A runner's strip, as the Mac's `RunnerChromeLayer`: the command, the addresses it serves,
/// and on the right what it costs while it runs, otherwise its state.
struct RunnerStrip: View {
    let link: HostLink
    let card: Card
    @Environment(\.openURL) private var openURL

    var body: some View {
        let stats = link.runners.stats[card.id]
        let metrics = Self.metrics(link.statuses[card.id], stats: stats)
        HStack(spacing: 6) {
            Text("$ " + Self.shown(card.runner?.command ?? ""))
                .font(.system(size: Theme.Font.captionSize, design: .monospaced)).foregroundStyle(Theme.inkMuted)
                .lineLimit(1).truncationMode(.tail)
                .layoutPriority(-1)
            ForEach(Self.chips(stats?.ports ?? [], network: link.runners.networkAddress), id: \.label) { chip in
                if let url = chip.url {
                    Button(chip.label + " ↗") { openURL(url) }
                        .font(.system(size: Theme.Font.captionSize, weight: .medium)).foregroundStyle(Theme.accentText)
                        .padding(.horizontal, 8).frame(height: 22)
                        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                        .accessibilityHint("Opens the address in the browser.")
                } else {
                    // Only the host itself reaches it.
                    Text(chip.label).font(.system(size: Theme.Font.captionSize, weight: .medium)).foregroundStyle(Theme.inkMuted)
                        .padding(.horizontal, 8).frame(height: 22)
                        .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                }
            }
            Spacer(minLength: 0)
            Text(metrics.text).font(.system(size: Theme.Font.captionSize).monospacedDigit())
                .foregroundStyle(metrics.attention ? Theme.danger : Theme.inkMuted).lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 12).frame(height: 30)
        .background(Theme.surface)
    }

    /// The shell when it runs no command, as the Mac's `RunnerSpec.shownCommand`.
    static func shown(_ command: String) -> String {
        command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "shell" : command
    }

    /// One chip per port. The phone isn't the host, so its localhost leads nowhere: a port open
    /// to other devices opens at the host's network address; the others only show their number.
    static func chips(_ ports: [RunnerReport.Stats.Port], network: String?) -> [(label: String, url: URL?)] {
        ports.sorted { $0.port < $1.port }.map { port in
            if port.exposed, let network { return ("\(network):\(port.port)", URL(string: "http://\(network):\(port.port)")) }
            return ("localhost:\(port.port)", nil)
        }
    }

    /// What the strip's right side says, as the Mac's `RunnerChromeLayer.metricsText`.
    static func metrics(_ status: SessionStatus?, stats: RunnerReport.Stats?) -> (text: String, attention: Bool) {
        switch status?.state ?? (stats == nil ? .stopped : .running) {
        case .starting: return ("Starting…", false)
        case .running:
            guard let stats else { return ("Running", false) }
            let memory = ByteCountFormatter.string(fromByteCount: Int64(stats.memory), countStyle: .memory)
            guard let cpu = stats.cpu else { return (memory, false) }
            return ("\(String(format: "%.1f", cpu))% CPU · \(memory)", false)
        case .exited:
            let code = status?.exitCode ?? 0
            return (code == 0 ? "Finished" : "Exited with code \(code)", code != 0)
        case .failed: return ("Failed to start", true)
        case .stopped: return ("Stopped", false)
        }
    }
}
