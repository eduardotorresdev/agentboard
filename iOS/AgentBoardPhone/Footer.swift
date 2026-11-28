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

/// The organization screen's foot: the agents' plan usage, then each connected host's processor,
/// memory and storage. Each part hides while it has nothing to say.
struct BrowseFooter: View {
    let hosts: Hosts
    let organization: UUID?

    var body: some View {
        let measured = hosts.list.compactMap { host in hosts.link(id: host.id).flatMap { link in link.hostStats.map { (host, $0) } } }
        VStack(spacing: 8) {
            AgentUsageBlock(link: hosts.list.lazy.compactMap { hosts.link(id: $0.id) }.first { $0.phase == .connected }, organization: organization)
            if !measured.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(measured, id: \.0.id) { host, stats in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(host.name).font(Theme.Font.label).foregroundStyle(Theme.ink).lineLimit(1)
                            HStack(spacing: 12) {
                                item("CPU", stats.cpu)
                                item("Memory", HostStats.fraction(stats.memoryUsed, stats.memoryTotal))
                                item("Storage", HostStats.fraction(stats.diskUsed, stats.diskTotal))
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .animation(.smooth, value: measured.map(\.1))
    }

    private func item(_ title: String, _ fraction: Double) -> some View {
        let high = fraction > 0.9
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(title).foregroundStyle(Theme.inkMuted)
                Text(fraction, format: .percent.precision(.fractionLength(0))).fontWeight(.semibold).monospacedDigit()
                    .foregroundStyle(high ? Theme.danger : Theme.ink).contentTransition(.numericText())
            }
            .font(Theme.Font.caption).lineLimit(1)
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
    @State private var usage: AgentUsage?
    private static let provider = AgentCatalog.provider(id: "claude")

    var body: some View {
        ZStack {
            if let usage {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        AgentIcon(providerID: "claude").frame(width: 14, height: 14).accessibilityHidden(true)
                        Text(Self.provider?.title ?? "").font(Theme.Font.label).foregroundStyle(Theme.ink)
                        if let plan = usage.plan { Text(plan.capitalized).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted) }
                    }
                    // Plans without a 5-hour limit get no session: only the week shows.
                    if let session = usage.session { row("Session", session, color: Theme.accent) }
                    if let week = usage.week { row("Week", week, color: Theme.deep) }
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
    }

    private func row(_ title: String, _ window: AgentUsage.Window, color: Color) -> some View {
        let used = window.used / 100
        return HStack(spacing: 10) {
            Text(title).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).frame(width: 56, alignment: .leading)
            UsageBar(fraction: used, color: used > 0.8 ? Theme.danger : color)
            Text(used, format: .percent.precision(.fractionLength(0)))
                .font(Theme.Font.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(Theme.ink)
                .frame(minWidth: 36, alignment: .trailing)
                .contentTransition(.numericText())
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(window.resetsAt.map { "Resets \($0.formatted(.dateTime.weekday(.abbreviated).hour().minute()))" } ?? "")
    }
}
