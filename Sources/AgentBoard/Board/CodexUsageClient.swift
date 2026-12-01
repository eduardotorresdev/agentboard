import AgentRuntime
import Foundation

/// Codex's rate limits: how much of the primary (and optional secondary) window is used, and when
/// each resets. Read with the OAuth token Codex CLI keeps in `$CODEX_HOME/auth.json`.
struct CodexUsage: Equatable {
    struct Window: Equatable {
        /// Percent used, 0 to 100.
        var used: Double
        var resetsAt: Date?
        /// Length of the rolling window in seconds (e.g. 5h = 18000, 7d = 604800, 30d = 2592000).
        var windowSeconds: Int?
        var remaining: Double { max(0, 100 - used) }
    }

    var primary: Window?
    var secondary: Window?
    /// Short plan label ("Go", "Plus", "Pro", "Team"); nil when unknown.
    var plan: String? = nil
}

enum CodexUsageClient {
    private static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    /// The usage of the Codex account signed in on this Mac.
    static func fetch() async throws -> CodexUsage {
        if ProcessInfo.processInfo.environment["AGENTBOARD_USAGE_SAMPLE"] == "1" {
            return CodexUsage(
                primary: .init(used: 24, resetsAt: Date().addingTimeInterval(3 * 3600), windowSeconds: 18000),
                secondary: .init(used: 51, resetsAt: Date().addingTimeInterval(4 * 86400), windowSeconds: 604800),
                plan: "Plus"
            )
        }
        guard !DataFolder.isIsolated(), ProcessInfo.processInfo.environment["AGENTBOARD_TEST"] != "1" else {
            throw URLError(.userAuthenticationRequired)
        }
        guard let credential = readCredential() else { throw URLError(.userAuthenticationRequired) }

        var request = URLRequest(url: usageURL)
        request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
        request.setValue("codex-cli", forHTTPHeaderField: "User-Agent")
        if let accountID = credential.accountID, !accountID.isEmpty {
            request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 401 || http.statusCode == 403 { throw URLError(.userAuthenticationRequired) }
        guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
        return parseUsage(data)
    }

    /// Parses `~/.codex/auth.json` for the OAuth access token and optional ChatGPT account id.
    static func parseCredential(_ data: Data) -> (token: String, accountID: String?)? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tokens = json["tokens"] as? [String: Any],
              let accessToken = tokens["access_token"] as? String, !accessToken.isEmpty else { return nil }
        return (accessToken, tokens["account_id"] as? String)
    }

    /// Parses `/backend-api/wham/usage` into primary and secondary windows.
    static func parseUsage(_ data: Data) -> CodexUsage {
        guard let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return CodexUsage()
        }
        let rateLimit = body["rate_limit"] as? [String: Any]
        let plan = (body["plan_type"] as? String).flatMap { $0.isEmpty ? nil : $0.capitalized }
        return CodexUsage(
            primary: window(rateLimit?["primary_window"]),
            secondary: window(rateLimit?["secondary_window"]),
            plan: plan
        )
    }

    private static func window(_ value: Any?) -> CodexUsage.Window? {
        guard let dict = value as? [String: Any],
              let used = (dict["used_percent"] as? NSNumber)?.doubleValue else { return nil }
        let resetsAt: Date? = if let epoch = (dict["reset_at"] as? NSNumber)?.doubleValue {
            Date(timeIntervalSince1970: epoch)
        } else if let after = (dict["reset_after_seconds"] as? NSNumber)?.doubleValue {
            Date().addingTimeInterval(after)
        } else {
            nil
        }
        let seconds = (dict["limit_window_seconds"] as? NSNumber)?.intValue
        return CodexUsage.Window(used: min(max(used, 0), 100), resetsAt: resetsAt, windowSeconds: seconds)
    }

    private static func readCredential() -> (token: String, accountID: String?)? {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"]
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex").path
        let path = URL(fileURLWithPath: home).appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: path) else { return nil }
        return parseCredential(data)
    }
}
