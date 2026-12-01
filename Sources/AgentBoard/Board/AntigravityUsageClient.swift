import AgentRuntime
import Foundation

/// Antigravity's rate limits: how much of the Gemini and partner model pools is used, and when
/// each resets. Read with the OAuth token `agy` keeps in the keychain.
struct AntigravityUsage: Equatable {
    struct Window: Equatable {
        /// Percent used, 0 to 100.
        var used: Double
        var resetsAt: Date?
        var remaining: Double { max(0, 100 - used) }
    }

    /// The Gemini model pool, nil when absent from the quota response.
    var gemini: Window?
    /// The partner model pool (Claude / GPT models hosted in Antigravity), nil when absent.
    var partner: Window?
    /// Short plan label ("Pro", "Ultra", "Plus", "Free"); nil when unknown.
    var plan: String? = nil
}

enum AntigravityUsageClient {
    private static let baseURL = "https://daily-cloudcode-pa.googleapis.com/v1internal"
    private static let keyringPrefix = "go-keyring-base64:"

    /// The usage of the Antigravity account signed in on this Mac.
    static func fetch() async throws -> AntigravityUsage {
        // For screenshots of a build under test (see docs/core.md).
        if ProcessInfo.processInfo.environment["AGENTBOARD_USAGE_SAMPLE"] == "1" {
            return AntigravityUsage(
                gemini: .init(used: 18, resetsAt: Date().addingTimeInterval(3 * 3600)),
                partner: .init(used: 44, resetsAt: Date().addingTimeInterval(4 * 3600)),
                plan: "Pro"
            )
        }
        // An isolated instance (tests, harnesses) never reads the user's keychain, not even to look.
        guard !DataFolder.isIsolated(), ProcessInfo.processInfo.environment["AGENTBOARD_TEST"] != "1" else {
            throw URLError(.userAuthenticationRequired)
        }
        guard let credential = readCredential() else { throw URLError(.userAuthenticationRequired) }
        if let expiresAt = credential.expiresAt, expiresAt <= Date() {
            throw URLError(.userAuthenticationRequired)
        }

        let assistData = try await post(method: "loadCodeAssist",
                                        body: ["metadata": ["ideType": "ANTIGRAVITY"]],
                                        token: credential.token)
        let assist = parseCodeAssist(assistData)

        let quotaBody: [String: Any] = assist.project.map { ["project": $0] } ?? [:]
        let quotaData = try await post(method: "retrieveUserQuota", body: quotaBody, token: credential.token)
        return parseQuota(quotaData, plan: assist.plan)
    }

    private static func post(method: String, body: [String: Any], token: String) async throws -> Data {
        var request = URLRequest(url: URL(string: "\(baseURL):\(method)")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("antigravity", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 401 || http.statusCode == 403 { throw URLError(.userAuthenticationRequired) }
        guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    /// Parses the `go-keyring-base64:` payload (or plain JSON) stored by `agy` in the keychain.
    static func parseCredential(_ raw: String) -> (token: String, expiresAt: Date?)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload: Data
        if trimmed.hasPrefix(keyringPrefix) {
            let encoded = String(trimmed.dropFirst(keyringPrefix.count))
            guard let decoded = Data(base64Encoded: encoded) else { return nil }
            payload = decoded
        } else {
            payload = Data(trimmed.utf8)
        }
        guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let tokenObj = json["token"] as? [String: Any],
              let accessToken = tokenObj["access_token"] as? String, !accessToken.isEmpty else { return nil }
        let expiresAt = (tokenObj["expiry"] as? String).flatMap(parseDate)
        return (accessToken, expiresAt)
    }

    /// Extracts the companion project id and a short plan name from `loadCodeAssist`.
    static func parseCodeAssist(_ data: Data) -> (project: String?, plan: String?) {
        guard let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return (nil, nil) }
        let project = body["cloudaicompanionProject"] as? String
        let paidName = (body["paidTier"] as? [String: Any])?["name"] as? String
        let currentTier = body["currentTier"] as? [String: Any]
        let currentId = currentTier?["id"] as? String
        let currentName = currentTier?["name"] as? String
        return (project, shortPlan(paidName: paidName, currentId: currentId, currentName: currentName))
    }

    /// Shortens Google's tier names ("Google AI Pro" -> "Pro") to fit the compact sidebar header.
    static func shortPlan(paidName: String?, currentId: String?, currentName: String?) -> String? {
        if let paid = paidName?.trimmingCharacters(in: .whitespacesAndNewlines), !paid.isEmpty {
            for prefix in ["Google AI ", "Google One AI "] where paid.hasPrefix(prefix) {
                return String(paid.dropFirst(prefix.count))
            }
            return paid
        }
        if currentId == "free-tier" { return "Free" }
        if let current = currentName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !current.isEmpty, current.caseInsensitiveCompare("Antigravity") != .orderedSame {
            return current
        }
        return nil
    }

    /// Groups `retrieveUserQuota` buckets into the Gemini and partner model pools.
    static func parseQuota(_ data: Data, plan: String?) -> AntigravityUsage {
        guard let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let buckets = body["buckets"] as? [[String: Any]] else {
            return AntigravityUsage(gemini: nil, partner: nil, plan: plan)
        }
        var gemini: AntigravityUsage.Window?
        var partner: AntigravityUsage.Window?
        var fallback: AntigravityUsage.Window?

        for bucket in buckets {
            guard let modelId = bucket["modelId"] as? String,
                  let remaining = bucket["remainingFraction"] as? Double else { continue }
            let used = min(max((1 - remaining) * 100, 0), 100)
            let resetsAt = (bucket["resetTime"] as? String).flatMap(parseDate)
            let window = AntigravityUsage.Window(used: used, resetsAt: resetsAt)

            if modelId.hasPrefix("gemini-") {
                gemini = worst(gemini, window)
            } else if modelId.hasPrefix("claude-") || modelId.hasPrefix("gpt-") {
                partner = worst(partner, window)
            } else if resetsAt != nil {
                fallback = worst(fallback, window)
            }
        }
        return AntigravityUsage(gemini: gemini ?? (partner == nil ? fallback : nil), partner: partner, plan: plan)
    }

    /// Keeps the tighter limit of a pool (higher usage, or earlier reset on a tie).
    private static func worst(_ current: AntigravityUsage.Window?, _ candidate: AntigravityUsage.Window) -> AntigravityUsage.Window {
        guard let current else { return candidate }
        if candidate.used > current.used { return candidate }
        if candidate.used == current.used,
           let nextReset = candidate.resetsAt,
           current.resetsAt.map({ nextReset < $0 }) ?? true {
            return candidate
        }
        return current
    }

    private static func parseDate(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }

    /// Read through `security`, so the keychain doesn't prompt.
    private static func readCredential() -> (token: String, expiresAt: Date?)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "gemini", "-a", "antigravity", "-w"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return parseCredential(String(decoding: data, as: UTF8.self))
    }
}
