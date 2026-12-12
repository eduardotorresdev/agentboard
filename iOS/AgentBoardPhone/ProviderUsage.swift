import AgentRuntime
import Foundation

/// The plan limits of the agents other than Claude (`AgentUsage`), read on a host as the Mac's
/// CodexUsageClient, CopilotUsageClient and AntigravityUsageClient read them on itself.
/// Each script keeps its token in the shell (never an argument, never printed), prints the
/// endpoint's JSON, and exits 3 without a login.
struct ProviderUsage: Equatable {
    struct Row: Equatable {
        /// "Session", "Week", "Premium"...
        let title: String
        let window: AgentUsage.Window
    }
    var rows: [Row]
    var plan: String?

    /// The providers read this way, in the catalog's order; Claude is `AgentUsage`.
    static let providers = ["codex", "antigravity", "copilot"]

    static func script(_ provider: String) -> String? {
        switch provider {
        case "codex": codexScript
        case "copilot": copilotScript
        case "antigravity": antigravityScript
        default: nil
        }
    }

    static func parse(_ provider: String, _ output: String) -> ProviderUsage? {
        switch provider {
        case "codex": parseCodex(Data(output.utf8))
        case "copilot": parseCopilot(Data(output.utf8))
        case "antigravity": parseAntigravity(output)
        default: nil
        }
    }

    /// The provider's usage, read on `link`'s host; nil when unknown (no login, no answer).
    @MainActor static func fetch(_ provider: String, on link: HostLink) async -> ProviderUsage? {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "usageSample") {
            return ProviderUsage(rows: [.init(title: "Session", window: .init(used: 24, resetsAt: Date().addingTimeInterval(3 * 3600))),
                                        .init(title: "Week", window: .init(used: 51, resetsAt: Date().addingTimeInterval(4 * 86400)))], plan: "Plus")
        }
        #endif
        guard let script = script(provider), let ran = await link.run("sh", ["-c", script]), ran.status == 0 else { return nil }
        return parse(provider, String(decoding: ran.output, as: UTF8.self))
    }

    // MARK: Codex

    /// `$CODEX_HOME/auth.json`'s OAuth token, on any host.
    static let codexScript = #"""
    c=$(tr -d '\n' < "${CODEX_HOME:-$HOME/.codex}/auth.json" 2>/dev/null) || exit 3
    t=$(printf %s "$c" | sed -n 's/.*"access_token" *: *"\([^"]*\)".*/\1/p')
    a=$(printf %s "$c" | sed -n 's/.*"account_id" *: *"\([^"]*\)".*/\1/p')
    [ -n "$t" ] || exit 3
    { printf 'header = "Authorization: Bearer %s"\n' "$t"; [ -n "$a" ] && printf 'header = "ChatGPT-Account-Id: %s"\n' "$a"; } |
      curl -sf -m 15 -K - -A codex-cli https://chatgpt.com/backend-api/wham/usage || exit 4
    """#

    static func parseCodex(_ data: Data) -> ProviderUsage? {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let limits = body["rate_limit"] as? [String: Any]
        let rows = ["primary_window", "secondary_window"].compactMap { key -> Row? in
            guard let window = limits?[key] as? [String: Any], let used = (window["used_percent"] as? NSNumber)?.doubleValue else { return nil }
            let resets: Date? = if let epoch = (window["reset_at"] as? NSNumber)?.doubleValue { Date(timeIntervalSince1970: epoch) }
                else if let after = (window["reset_after_seconds"] as? NSNumber)?.doubleValue { Date().addingTimeInterval(after) }
                else { nil }
            let seconds = (window["limit_window_seconds"] as? NSNumber)?.intValue ?? 0
            let title = seconds > 691_200 ? "Month" : seconds > 86400 ? "Week" : "Session"
            return Row(title: title, window: .init(used: min(max(used, 0), 100), resetsAt: resets))
        }
        let plan = (body["plan_type"] as? String).flatMap { $0.isEmpty ? nil : $0.capitalized }
        return rows.isEmpty && plan == nil ? nil : ProviderUsage(rows: rows, plan: plan)
    }

    // MARK: Copilot

    /// The `copilot-cli` keychain item; macOS hosts only.
    static let copilotScript = #"""
    [ "$(uname)" = Darwin ] || exit 3
    r=$(security find-generic-password -s copilot-cli -w 2>/dev/null) || exit 3
    case "$r" in \{*) t=$(printf %s "$r" | tr -d '\n' | sed -En 's/.*"(oauth_token|access_token|token)" *: *"([^"]*)".*/\2/p' | head -n 1) ;; *) t=$(printf %s "$r" | tr -d ' \n') ;; esac
    [ -n "$t" ] || exit 3
    printf 'header = "Authorization: token %s"\n' "$t" |
      curl -sf -m 15 -K - -A GithubCopilot/1.0 -H 'Accept: application/json' https://api.github.com/copilot_internal/user || exit 4
    """#

    static func parseCopilot(_ data: Data) -> ProviderUsage? {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let resets = ((body["quota_reset_date_utc"] as? String) ?? (body["quota_reset_date"] as? String)).flatMap(date)
        let snapshots = body["quota_snapshots"] as? [String: Any]
        let rows = [("premium_interactions", "Premium"), ("chat", "Chat")].compactMap { key, title -> Row? in
            guard let snapshot = snapshots?[key] as? [String: Any], snapshot["unlimited"] as? Bool != true else { return nil }
            let remaining = (snapshot["percent_remaining"] as? NSNumber)?.doubleValue ?? 100
            return Row(title: title, window: .init(used: min(max(100 - remaining, 0), 100), resetsAt: resets))
        }
        let plan: String? = switch (body["copilot_plan"] as? String)?.lowercased() {
        case nil, "": nil
        case "individual", "pro": "Pro"
        case "individual_pro_plus", "pro_plus": "Pro+"
        case "individual_free", "free", "free_limited_copilot": "Free"
        case let other?: other.capitalized
        }
        return rows.isEmpty && plan == nil ? nil : ProviderUsage(rows: rows, plan: plan)
    }

    // MARK: Antigravity

    /// The `gemini`/`antigravity` keychain item; macOS hosts only. Prints the code-assist answer,
    /// a `----` line, then the quota.
    static let antigravityScript = #"""
    [ "$(uname)" = Darwin ] || exit 3
    r=$(security find-generic-password -s gemini -a antigravity -w 2>/dev/null) || exit 3
    case "$r" in go-keyring-base64:*) r=$(printf %s "${r#go-keyring-base64:}" | base64 -d 2>/dev/null) ;; esac
    t=$(printf %s "$r" | tr -d '\n' | sed -n 's/.*"access_token" *: *"\([^"]*\)".*/\1/p')
    [ -n "$t" ] || exit 3
    u=https://daily-cloudcode-pa.googleapis.com/v1internal
    ask() { printf 'header = "Authorization: Bearer %s"\n' "$t" | curl -sf -m 15 -K - -A antigravity -H 'Content-Type: application/json' -X POST -d "$2" "$u:$1"; }
    a=$(ask loadCodeAssist '{"metadata":{"ideType":"ANTIGRAVITY"}}') || exit 4
    p=$(printf %s "$a" | tr -d '\n' | sed -n 's/.*"cloudaicompanionProject" *: *"\([^"]*\)".*/\1/p')
    b='{}'; [ -n "$p" ] && b="{\"project\":\"$p\"}"
    printf '%s\n----\n' "$a"
    ask retrieveUserQuota "$b" || exit 4
    """#

    static func parseAntigravity(_ output: String) -> ProviderUsage? {
        let parts = output.components(separatedBy: "\n----\n")
        guard parts.count == 2,
              let quota = try? JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: Any] else { return nil }
        let assist = (try? JSONSerialization.jsonObject(with: Data(parts[0].utf8)) as? [String: Any]) ?? [:]
        var gemini: AgentUsage.Window?, partner: AgentUsage.Window?, other: AgentUsage.Window?
        // The pool's worst bucket: most used, then soonest reset.
        func worst(_ a: AgentUsage.Window?, _ b: AgentUsage.Window) -> AgentUsage.Window {
            guard let a else { return b }
            if b.used != a.used { return b.used > a.used ? b : a }
            return (b.resetsAt ?? .distantFuture) < (a.resetsAt ?? .distantFuture) ? b : a
        }
        for bucket in quota["buckets"] as? [[String: Any]] ?? [] {
            guard let model = bucket["modelId"] as? String, let remaining = (bucket["remainingFraction"] as? NSNumber)?.doubleValue else { continue }
            let window = AgentUsage.Window(used: min(max((1 - remaining) * 100, 0), 100), resetsAt: (bucket["resetTime"] as? String).flatMap(date))
            if model.hasPrefix("gemini-") { gemini = worst(gemini, window) }
            else if model.hasPrefix("claude-") || model.hasPrefix("gpt-") { partner = worst(partner, window) }
            else if window.resetsAt != nil { other = worst(other, window) }
        }
        if gemini == nil, partner == nil { gemini = other }
        let rows = [gemini.map { Row(title: "Gemini", window: $0) }, partner.map { Row(title: "Partner", window: $0) }].compactMap { $0 }
        var plan = ((assist["paidTier"] as? [String: Any])?["name"] as? String)?.trimmingCharacters(in: .whitespaces)
        for prefix in ["Google AI ", "Google One AI "] where plan?.hasPrefix(prefix) == true { plan = String(plan!.dropFirst(prefix.count)) }
        if plan?.isEmpty != false {
            let tier = assist["currentTier"] as? [String: Any]
            let name = (tier?["name"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            plan = tier?["id"] as? String == "free-tier" ? "Free" : name.isEmpty || name.caseInsensitiveCompare("Antigravity") == .orderedSame ? nil : name
        }
        return rows.isEmpty && plan == nil ? nil : ProviderUsage(rows: rows, plan: plan)
    }

    private static func date(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) ?? ISO8601DateFormatter().date(from: string) { return date }
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(secondsFromGMT: 0)
        day.dateFormat = "yyyy-MM-dd"
        return day.date(from: string)
    }
}
