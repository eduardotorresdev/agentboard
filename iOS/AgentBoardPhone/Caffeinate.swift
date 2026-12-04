import SwiftUI
import UIKit

/// Keeps a Mac host awake while agents work, as the Mac's caffeinate button in its sidebar.
/// The phone writes the board's default on the host, then posts the notification the board
/// listens to (Sources/AgentBoard/Caffeinate.swift), which re-reads it.
enum Caffeinate {
    static let domain = "dev.agentboard.AgentBoard"
    static let key = "caffeinate.isOn"
    static let changed = "dev.agentboard.caffeinate"

    /// Whether the host's board keeps it awake; nil when unknown (not a Mac, no answer).
    @MainActor static func read(on link: HostLink) async -> Bool? {
        guard let ran = await link.run("defaults", ["read", domain, key]) else { return nil }
        // An unset default reads as off, as the board's `bool(forKey:)`.
        guard ran.status == 0 else { return false }
        return String(decoding: ran.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    @MainActor static func set(_ isOn: Bool, on link: HostLink) async -> Bool {
        let script = "defaults write \(domain) \(key) -bool \(isOn ? "true" : "false") && notifyutil -p \(changed)"
        return await link.run("sh", ["-c", script])?.status == 0
    }

    /// One that says neither Linux nor Windows is a Mac, as the Mac's `HostSystem`.
    static func isMac(_ host: Host) -> Bool {
        let platform = host.platform ?? ""
        return !platform.hasPrefix("linux") && !platform.hasPrefix("windows")
    }
}

/// The online Mac hosts' caffeinate switches. Each one's fill is its state: the coffee pack's
/// maroon while on, with steam rising from the cup.
struct CaffeinateHosts: View {
    let hosts: Hosts

    var body: some View {
        let macs = hosts.list.filter { $0.online && Caffeinate.isMac($0) }
        if !macs.isEmpty {
            VStack(spacing: 8) {
                ForEach(macs) { host in
                    if let link = hosts.link(id: host.id) { CaffeinateButton(host: host, link: link, named: macs.count > 1) }
                }
            }
        }
    }
}

private struct CaffeinateButton: View {
    let host: Host
    let link: HostLink
    /// With more than one Mac, each says which it keeps awake.
    let named: Bool
    @State private var isOn: Bool?
    @State private var busy = false
    private static let on = UIImage(named: "CaffeinateOn")
    private static let off = UIImage(named: "CaffeinateOff")

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        let lit = isOn == true
        Button { toggle() } label: {
            HStack(spacing: 10) {
                ZStack(alignment: .top) {
                    (lit ? Self.on : Self.off).map { Image(uiImage: $0).resizable().scaledToFit() }
                        .frame(width: 34, height: 34)
                    if lit { CaffeinateSteam(color: Theme.onCaffeinate).offset(y: -10) }
                }
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(lit ? "Caffeinated" : "Relaxed").font(Theme.Font.label)
                        .foregroundStyle(lit ? Theme.onCaffeinate : Theme.ink)
                        .contentTransition(.opacity)
                    Text(named ? host.name : lit ? "The Mac and its display stay awake." : "Keeps the Mac and its display awake while agents work.")
                        .font(Theme.Font.caption)
                        .foregroundStyle(lit ? Theme.onCaffeinate : Theme.inkMuted)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                if busy || isOn == nil { ProgressView().tint(lit ? Theme.onCaffeinate : Theme.inkMuted) }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 56)
            .background(lit ? Theme.caffeinate : Theme.surfaceDeep, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(isOn == nil || busy)
        .accessibilityLabel("Caffeinate")
        .accessibilityValue(lit ? "On" : "Off")
        .task(id: host.id) {
            // Follows a switch made on the Mac itself.
            while !Task.isCancelled {
                if !busy, let read = await Caffeinate.read(on: link) { withAnimation(.snappy) { isOn = read } }
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
    }

    private func toggle() {
        guard let current = isOn else { return }
        busy = true
        withAnimation(.snappy) { isOn = !current }
        Task {
            if await !Caffeinate.set(!current, on: link) { withAnimation(.snappy) { isOn = current } }
            busy = false
        }
    }
}

/// Wisps of steam rising from the cup while caffeinate is on, drifting slowly like smoke
/// (the Mac's `CaffeinateSteam`).
struct CaffeinateSteam: View {
    var color: Color

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 10)) { context in
            Canvas { canvas, size in
                canvas.addFilter(.blur(radius: 1.2))
                let t = context.date.timeIntervalSinceReferenceDate
                for i in 0..<3 {
                    let period = 2.4 + Double(i) * 0.35
                    let phase = (t / period + Double(i) / 3).truncatingRemainder(dividingBy: 1)
                    let rise = CGFloat(phase)
                    let sway = CGFloat(sin(t * 1.3 + Double(i) * 2)) * 2.5 * rise
                    let x = size.width / 2 + CGFloat(i - 1) * 3 + sway
                    let y = size.height * (1 - rise)
                    let radius = 1.5 + 2.5 * rise
                    let alpha = sin(Double(rise) * .pi) * 0.55
                    canvas.fill(Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)),
                                with: .color(color.opacity(alpha)))
                }
            }
        }
        .frame(width: 16, height: 14)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
