import AgentRuntime
import Foundation

/// GitHub Copilot's quota usage: premium interactions (and chat when limited), with the monthly
/// reset date. Read with the OAuth token Copilot CLI keeps in the keychain (`copilot-cli`).
struct CopilotUsage: Equatable {
    struct Window: Equatable {
        /// Percent used, 0 to 100.
        var used: Double
        var resetsAt: Date?
        var remainingCount: Int?
        var entitlement: Int?
        var unlimited: Bool
        var remaining: Double { max(0, 100 - used) }
    }

    var premium: Window?
    var chat: Window?
    /// Short plan label ("Pro", "Free", "Business", "Enterprise"); nil when unknown.
    var plan: String? = nil
}

enum CopilotUsageClient {
    private static let usageURL = URL(string: "https://api.github.com/copilot_internal/user")!

    /// The usage of the GitHub Copilot account signed in on this Mac.
    static func fetch() async throws -> CopilotUsage {
        if ProcessInfo.processInfo.environment["AGENTBOARD_USAGE_SAMPLE"] == "1" {
            return CopilotUsage(
                premium: .init(used: 15, resetsAt: Date().addingTimeInterval(12 * 86400),
                               remainingCount: 170, entitlement: 200, unlimited: false),
                chat: nil,
                plan: "Pro"
            )
        }
        guard !DataFolder.isIsolated(), ProcessInfo.processInfo.environment["AGENTBOARD_TEST"] != "1" else {
            throw URLError(.userAuthenticationRequired)
        }
        guard let token = readToken() else { throw URLError(.userAuthenticationRequired) }

        var request = URLRequest(url: usageURL)
        request.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("GithubCopilot/1.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 401 || http.statusCode == 403 { throw URLError(.userAuthenticationRequired) }
        guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
        return parseUsage(data)
    }

    /// Parses a raw keychain secret (either a plain OAuth token or JSON containing one).
    static func parseToken(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("{"),
           let json = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] {
            for key in ["oauth_token", "access_token", "token"] {
                if let value = json[key] as? String, !value.isEmpty { return value }
            }
            return nil
        }
        return trimmed
    }

    /// Parses `/copilot_internal/user` into premium and chat quota windows.
    static func parseUsage(_ data: Data) -> CopilotUsage {
        guard let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return CopilotUsage()
        }
        let resetDate = (body["quota_reset_date_utc"] as? String).flatMap(parseDate)
            ?? (body["quota_reset_date"] as? String).flatMap(parseDate)
        let snapshots = body["quota_snapshots"] as? [String: Any]
        return CopilotUsage(
            premium: snapshot(snapshots?["premium_interactions"], resetsAt: resetDate),
            chat: snapshot(snapshots?["chat"], resetsAt: resetDate),
            plan: shortPlan(body["copilot_plan"] as? String)
        )
    }

    static func shortPlan(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !value.isEmpty else {
            return nil
        }
        switch value {
        case "individual", "pro": return "Pro"
        case "individual_pro_plus", "pro_plus": return "Pro+"
        case "individual_free", "free", "free_limited_copilot": return "Free"
        case "business": return "Business"
        case "enterprise": return "Enterprise"
        default: return value.capitalized
        }
    }

    private static func snapshot(_ value: Any?, resetsAt: Date?) -> CopilotUsage.Window? {
        guard let dict = value as? [String: Any] else { return nil }
        let unlimited = dict["unlimited"] as? Bool ?? false
        let percentRemaining = (dict["percent_remaining"] as? NSNumber)?.doubleValue ?? 100
        let used = min(max(100 - percentRemaining, 0), 100)
        let entitlement = (dict["entitlement"] as? NSNumber)?.intValue
        let remaining = (dict["remaining"] as? NSNumber)?.intValue
            ?? (dict["quota_remaining"] as? NSNumber).map { Int($0.doubleValue.rounded()) }
        return CopilotUsage.Window(used: used, resetsAt: resetsAt, remainingCount: remaining,
                                   entitlement: entitlement, unlimited: unlimited)
    }

    private static func parseDate(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) ?? ISO8601DateFormatter().date(from: string) {
            return date
        }
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(secondsFromGMT: 0)
        day.dateFormat = "yyyy-MM-dd"
        return day.date(from: string)
    }

    /// Read through `security`, so the keychain doesn't prompt.
    private static func readToken() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "copilot-cli", "-w"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return parseToken(String(decoding: data, as: UTF8.self))
    }
}
