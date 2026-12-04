import AgentRuntime
import SwiftUI

extension HostStats {
    /// The most used of processor (its 1-minute load, which a burst doesn't move), memory and
    /// disk, 0 to 1, as the Mac's.
    var strain: Double {
        min(max(load / Double(max(cores, 1)), Self.fraction(memoryUsed, memoryTotal), Self.fraction(diskUsed, diskTotal)), 1)
    }

    static func fraction(_ used: UInt64, _ total: UInt64) -> Double { total > 0 ? Double(used) / Double(total) : 0 }
}

/// A thin bar of how much of something is used.
struct UsageBar: View {
    let fraction: Double
    let color: Color

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous)
        shape.fill(Theme.surfaceDeep)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in shape.fill(color).frame(width: proxy.size.width * min(max(fraction, 0), 1)) }
            }
            .frame(height: 4)
            .accessibilityHidden(true)
    }
}

extension HostStats {
    /// What a strain says of a host's health, as the Mac's compute menu.
    static func verdict(_ strain: Double) -> String {
        strain > 0.9 ? "Critical" : strain > 0.75 ? "Under load" : "Healthy"
    }

    /// "3.1 / 8 GB", as the Mac's compute menu.
    static func used(_ used: UInt64, of total: UInt64) -> String {
        let gigabytes = { (bytes: UInt64, digits: Int) in (Double(bytes) / 1_073_741_824).formatted(.number.precision(.fractionLength(digits))) }
        return "\(gigabytes(used, 1)) / \(gigabytes(total, 0)) GB"
    }
}

/// A control's own area in the bars: a solid fill on a soft continuous shape.
private let chipShape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)

/// The organization screen's bottom bar: the most strained host and the agents' plan, each a
/// small gauge that opens Compute.
struct ComputeStrip: View {
    let hosts: Hosts
    let organization: UUID?

    var body: some View {
        let strains = hosts.list.compactMap { hosts.link(id: $0.id)?.hostStats?.strain }
        HStack(spacing: 8) {
            NavigationLink(value: Route.hosts) {
                HStack(spacing: 8) {
                    Image(systemName: "desktopcomputer").font(Theme.Font.label).foregroundStyle(Theme.ink).accessibilityHidden(true)
                    if let worst = strains.max() {
                        MiniGauge(title: "Load", fraction: worst, color: worst > 0.9 ? Theme.danger : Theme.accent)
                    } else {
                        Text("Compute").font(Theme.Font.label).foregroundStyle(Theme.ink)
                    }
                }
                .chip()
            }
            .accessibilityLabel("Compute")
            .accessibilityValue(strains.max().map { HostStats.verdict($0) } ?? "")
            .accessibilityHint("Each host's processor, memory and storage, and the agents' plan usage.")
            AgentUsageBlock(link: hosts.list.lazy.compactMap { hosts.link(id: $0.id) }.first { $0.phase == .connected },
                            organization: organization, compact: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(Theme.window)
        .animation(.smooth, value: strains)
    }
}

/// A title and a percent over a short bar, for the bars.
struct MiniGauge: View {
    let title: String
    let fraction: Double
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(title).foregroundStyle(Theme.inkMuted)
                Text(fraction, format: .percent.precision(.fractionLength(0))).fontWeight(.semibold).monospacedDigit()
                    .foregroundStyle(Theme.ink).contentTransition(.numericText())
            }
            .font(Theme.Font.caption).lineLimit(1)
            UsageBar(fraction: fraction, color: color)
        }
        .frame(width: 72, alignment: .leading)
    }
}

extension View {
    /// A bar control: its own solid area, a comfortable touch target.
    fileprivate func chip() -> some View {
        padding(.horizontal, 12).frame(minHeight: 44).background(Theme.surfaceDeep, in: chipShape).contentShape(chipShape)
    }
}

/// The account's hosts as the Mac's compute menu shows them: each one's state and health, and
/// what it is using; tapping one opens its worktrees.
struct ComputeHosts: View {
    let hosts: Hosts

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(hosts.list) { host in
                NavigationLink(value: host) { row(host, stats: hosts.link(id: host.id)?.hostStats) }
                    .buttonStyle(.plain)
                    .disabled(!host.online)
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
        .animation(.smooth, value: hosts.list.map { hosts.link(id: $0.id)?.hostStats })
    }

    private func row(_ host: Host, stats: HostStats?) -> some View {
        let state = hosts.state(host)
        let online = state.text == "Online"
        let verdict = online ? stats.map { HostStats.verdict($0.strain) } : nil
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                // Tears and fills with static as the host strains; off while it can't be reached.
                ComputeIcon(system: HostSystem(platform: host.platform ?? ""), strain: online ? stats?.strain ?? 0 : nil)
                    .frame(width: 44, height: 44)
                    .opacity(online ? 1 : 0.55)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(host.name).font(Theme.Font.heading).foregroundStyle(Theme.ink).lineLimit(1)
                    HStack(spacing: 6) {
                        Text(state.text).foregroundStyle(state.color)
                        if let verdict {
                            Text(verdict).foregroundStyle(verdict == "Critical" ? Theme.danger : verdict == "Under load" ? Theme.deep : Theme.inkMuted)
                        }
                    }
                    .font(Theme.Font.caption).lineLimit(1)
                }
                Spacer(minLength: 8)
                if host.online { Image(systemName: "chevron.right").font(Theme.Font.label).foregroundStyle(Theme.inkMuted) }
            }
            if online, let stats {
                HStack(spacing: 12) {
                    item("CPU", stats.cpu.formatted(.percent.precision(.fractionLength(0))), fraction: stats.cpu)
                    item("Memory", HostStats.used(stats.memoryUsed, of: stats.memoryTotal), fraction: HostStats.fraction(stats.memoryUsed, stats.memoryTotal))
                    item("Storage", HostStats.used(stats.diskUsed, of: stats.diskTotal), fraction: HostStats.fraction(stats.diskUsed, stats.diskTotal))
                }
                .font(Theme.Font.caption)
            } else if online {
                // Holds the stats' place until the first ones arrive.
                HStack(spacing: 12) {
                    ForEach(0..<3, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous).fill(Theme.surfaceDeep).frame(height: 13)
                    }
                }
                .accessibilityHidden(true)
            }
        }
        .padding(10)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint(host.online ? "Opens its worktrees." : "")
    }

    private func item(_ title: String, _ value: String, fraction: Double) -> some View {
        let high = fraction > 0.9
        return VStack(alignment: .leading, spacing: 5) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).foregroundStyle(Theme.inkMuted)
                Text(value).fontWeight(.semibold).monospacedDigit().foregroundStyle(high ? Theme.danger : Theme.ink)
                    .contentTransition(.numericText()).minimumScaleFactor(0.8)
            }
            .lineLimit(1)
            UsageBar(fraction: fraction, color: high ? Theme.danger : Theme.accent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The agents' plan limits: how much of the 5-hour session and of the week is used, and when
/// each resets, as the Mac's `ClaudeUsage`.
struct AgentUsage: Equatable {
    struct Window: Equatable {
        /// Percent used, 0 to 100.
        var used: Double
        var resetsAt: Date?
    }
    var session: Window?
    var week: Window?
    /// The subscription ("max", "pro"); nil when unknown.
    var plan: String?

    /// Runs on a host: reads the organization's agent login there (the macOS keychain item the
    /// Mac's `OrganizationHome.keychainService` names, else Linux's `.credentials.json` in its
    /// config folder), asks the usage endpoint, and prints `plan <name>` then the endpoint's JSON.
    /// The token stays in the shell: never in an argument, never printed. Exits 3 without a login.
    /// `$1`: the organization's id in lowercase, empty for the default one (`~/.claude`).
    static let script = #"""
    o="$1"; d="$HOME/.claude"
    if [ -n "$o" ]; then f=$(agentboard data-folder 2>/dev/null) || exit 3; d="${f%/}/organizations/$o/claude"; fi
    c=""
    if [ "$(uname)" = Darwin ]; then
      s="Claude Code-credentials"
      [ -n "$o" ] && s="$s-$(printf %s "$d" | shasum -a 256 | cut -c1-8)"
      c=$(security find-generic-password -s "$s" -w 2>/dev/null)
    fi
    [ -n "$c" ] || c=$(cat "$d/.credentials.json" 2>/dev/null)
    t=$(printf %s "$c" | sed -n 's/.*"accessToken" *: *"\([^"]*\)".*/\1/p' | head -n 1)
    [ -n "$t" ] || exit 3
    echo "plan $(printf %s "$c" | sed -n 's/.*"subscriptionType" *: *"\([^"]*\)".*/\1/p' | head -n 1)"
    printf 'header = "Authorization: Bearer %s"\n' "$t" | curl -sf -m 15 -K - -H 'anthropic-beta: oauth-2025-04-20' https://api.anthropic.com/api/oauth/usage || exit 4
    """#

    /// What `script` printed; nil when it says nothing usable.
    static func parse(_ output: String) -> AgentUsage? {
        let parts = output.split(separator: "\n", maxSplits: 1)
        guard parts.count == 2, parts[0].hasPrefix("plan"),
              let body = try? JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: Any] else { return nil }
        let plan = parts[0].dropFirst(4).trimmingCharacters(in: .whitespaces)
        let usage = AgentUsage(session: window(body["five_hour"]), week: window(body["seven_day"]), plan: plan.isEmpty ? nil : plan)
        return usage.session == nil && usage.week == nil ? nil : usage
    }

    /// "Resets Thu 14:00"; nil without a time.
    static func resets(_ window: Window) -> String? {
        window.resetsAt.map { "Resets \($0.formatted(.dateTime.weekday(.abbreviated).hour().minute()))" }
    }

    private static func window(_ value: Any?) -> Window? {
        guard let value = value as? [String: Any], let used = (value["utilization"] as? NSNumber)?.doubleValue else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let resets = (value["resets_at"] as? String).flatMap { fractional.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) }
        return Window(used: used, resetsAt: resets)
    }

    /// The organization's usage, read on `link`'s host; nil when unknown (no login, no answer).
    @MainActor static func fetch(on link: HostLink, organization: UUID?) async -> AgentUsage? {
        #if DEBUG
        // `-usageSample YES`: a fixed sample, for screenshots (the Mac's AGENTBOARD_USAGE_SAMPLE).
        if UserDefaults.standard.bool(forKey: "usageSample") {
            return AgentUsage(session: .init(used: 37, resetsAt: Date().addingTimeInterval(2 * 3600)), week: .init(used: 84, resetsAt: Date().addingTimeInterval(3 * 86400)), plan: "max")
        }
        #endif
        let id = organization.flatMap { $0 == OrganizationHome.defaultID ? nil : $0.uuidString.lowercased() } ?? ""
        guard let ran = await link.run("sh", ["-c", script, "sh", id]), ran.status == 0 else { return nil }
        return parse(String(decoding: ran.output, as: UTF8.self))
    }
}

/// How much of the agents' plan is used, refreshed every minute while shown. Hidden while unknown.
struct AgentUsageBlock: View {
    let link: HostLink?
    let organization: UUID?
    /// The bottom bar's gauges, which open Compute; else the whole block, with when each resets.
    var compact = false
    @State private var usage: AgentUsage?
    /// The other agents' readings, by provider id.
    @State private var others: [String: ProviderUsage] = [:]
    @State private var selected = "claude"

    var body: some View {
        ZStack {
            if let usage, compact {
                NavigationLink(value: Route.hosts) {
                    HStack(spacing: 10) {
                        AgentIcon(providerID: "claude").frame(width: 14, height: 14).accessibilityHidden(true)
                        if let session = usage.session { MiniGauge(title: "Session", fraction: session.used / 100, color: Self.color(session, Theme.accent)) }
                        if let week = usage.week { MiniGauge(title: "Week", fraction: week.used / 100, color: Self.color(week, Theme.deep)) }
                    }
                    .chip()
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Agent usage")
                .accessibilityHint("Opens Compute, with when each limit resets.")
                .transition(.opacity)
            } else if usage != nil || !others.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    header
                    if selected == "claude", let usage {
                        // Plans without a 5-hour limit get no session: only the week shows.
                        if let session = usage.session { row("Session", session, color: Theme.accent) }
                        if let week = usage.week { row("Week", week, color: Theme.deep) }
                    } else if let other = others[selected] {
                        if other.rows.isEmpty { Text("No active quota limits.").font(Theme.Font.caption).foregroundStyle(Theme.inkMuted) }
                        ForEach(Array(other.rows.enumerated()), id: \.offset) { index, item in
                            row(item.title, item.window, color: index == 0 ? Theme.accent : Theme.deep)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Agent usage")
                .transition(.opacity)
            }
        }
        // Each organization is signed in to its own account: switching starts over.
        .task(id: "\(organization?.uuidString ?? "")\(link?.host.id ?? "")") {
            withAnimation(.smooth) { usage = nil }
            guard let link else { return }
            while !Task.isCancelled {
                let fresh = await AgentUsage.fetch(on: link, organization: organization)
                // A missed answer keeps the last reading, as the Mac's.
                if let fresh, !Task.isCancelled { withAnimation(.smooth) { usage = fresh } }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
        // The other agents keep one login per host, whatever the organization.
        .task(id: compact ? "" : link?.host.id ?? "") {
            withAnimation(.smooth) { others = [:] }
            guard let link, !compact else { return }
            while !Task.isCancelled {
                for provider in ProviderUsage.providers {
                    if let fresh = await ProviderUsage.fetch(provider, on: link), !Task.isCancelled { withAnimation(.smooth) { others[provider] = fresh } }
                }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    /// The providers with a reading, in the catalog's order.
    private var shown: [String] {
        (["claude"] + ProviderUsage.providers).filter { $0 == "claude" ? usage != nil : others[$0] != nil }
    }

    private var plan: String? { selected == "claude" ? usage?.plan?.capitalized : others[selected]?.plan }

    /// The selected agent and its plan; tabs for each agent with a reading, as the Mac's.
    private var header: some View {
        HStack(spacing: 6) {
            AgentIcon(providerID: selected).frame(width: 14, height: 14).accessibilityHidden(true)
            Text(AgentCatalog.provider(id: selected)?.title ?? "").font(Theme.Font.label).foregroundStyle(Theme.ink).lineLimit(1)
            if let plan { Text(plan).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).lineLimit(1) }
            Spacer(minLength: 4)
            if shown.count > 1 {
                HStack(spacing: 2) {
                    ForEach(shown, id: \.self) { id in
                        Button { withAnimation(.snappy) { selected = id } } label: {
                            AgentIcon(providerID: id).frame(width: 14, height: 14)
                                .opacity(selected == id ? 1 : 0.45)
                                .frame(width: 34, height: 30)
                                .background(selected == id ? Theme.accentSoft : .clear, in: RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(AgentCatalog.provider(id: id)?.title ?? id)
                        .accessibilityAddTraits(selected == id ? .isSelected : [])
                    }
                }
                .padding(2)
                .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            }
        }
        .onChange(of: shown, initial: true) { _, shown in if !shown.contains(selected), let first = shown.first { selected = first } }
    }

    private static func color(_ window: AgentUsage.Window, _ color: Color) -> Color { window.used > 80 ? Theme.danger : color }

    private func row(_ title: String, _ window: AgentUsage.Window, color: Color) -> some View {
        let used = window.used / 100
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text(title).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).frame(width: 56, alignment: .leading)
                UsageBar(fraction: used, color: Self.color(window, color))
            Text(used, format: .percent.precision(.fractionLength(0)))
                .font(Theme.Font.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(Theme.ink)
                .frame(minWidth: 36, alignment: .trailing)
                .contentTransition(.numericText())
            }
            // The Mac says it on hover; a phone has none, so it is written under the bar.
            if let resets = AgentUsage.resets(window) {
                Text(resets).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).padding(.leading, 66)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
