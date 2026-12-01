@testable import AgentBoard
import Foundation
import Testing

@Test func antigravityCredentialDecodesGoKeyringPayload() throws {
    let payload = #"{"token":{"access_token":"tok_123","expiry":"2026-12-01T16:01:49.384Z"}}"#
    let encoded = "go-keyring-base64:" + Data(payload.utf8).base64EncodedString()
    let parsed = try #require(AntigravityUsageClient.parseCredential(encoded))
    #expect(parsed.token == "tok_123")
    #expect(parsed.expiresAt != nil)
}

@Test func antigravityCodeAssistExtractsProjectAndShortPlan() {
    let pro = Data(#"{"cloudaicompanionProject":"proj-1","paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"},"currentTier":{"id":"free-tier","name":"Antigravity"}}"#.utf8)
    let parsedPro = AntigravityUsageClient.parseCodeAssist(pro)
    #expect(parsedPro.project == "proj-1")
    #expect(parsedPro.plan == "Pro")

    let free = Data(#"{"cloudaicompanionProject":"proj-2","currentTier":{"id":"free-tier","name":"Antigravity"}}"#.utf8)
    let parsedFree = AntigravityUsageClient.parseCodeAssist(free)
    #expect(parsedFree.project == "proj-2")
    #expect(parsedFree.plan == "Free")
}

@Test func antigravityQuotaGroupsGeminiAndPartnerPools() throws {
    let json = Data("""
    {
      "buckets": [
        {"modelId": "gemini-3-flash", "remainingFraction": 0.92, "resetTime": "2026-12-01T22:30:30Z"},
        {"modelId": "gemini-2.5-pro", "remainingFraction": 0.80, "resetTime": "2026-12-01T22:30:30Z"},
        {"modelId": "claude-opus-5-5-high", "remainingFraction": 0.65, "resetTime": "2026-12-01T23:00:00Z"},
        {"modelId": "tab_flash_lite_preview", "remainingFraction": 1.0}
      ]
    }
    """.utf8)
    let usage = AntigravityUsageClient.parseQuota(json, plan: "Pro")
    #expect(usage.plan == "Pro")
    let gemini = try #require(usage.gemini)
    #expect(abs(gemini.used - 20) < 0.001)
    #expect(gemini.resetsAt != nil)
    let partner = try #require(usage.partner)
    #expect(abs(partner.used - 35) < 0.001)
    #expect(partner.resetsAt != nil)
}

@Test func codexUsageParsesCredentialAndWindows() throws {
    let auth = Data(#"{"tokens":{"access_token":"codex_tok","account_id":"acct_1"}}"#.utf8)
    let cred = try #require(CodexUsageClient.parseCredential(auth))
    #expect(cred.token == "codex_tok")
    #expect(cred.accountID == "acct_1")

    let json = Data("""
    {
      "plan_type": "go",
      "rate_limit": {
        "primary_window": {"used_percent": 12, "limit_window_seconds": 2592000, "reset_at": 1798738238},
        "secondary_window": null
      }
    }
    """.utf8)
    let usage = CodexUsageClient.parseUsage(json)
    #expect(usage.plan == "Go")
    let primary = try #require(usage.primary)
    #expect(primary.used == 12)
    #expect(primary.windowSeconds == 2592000)
    #expect(primary.resetsAt != nil)
    #expect(usage.secondary == nil)
}

@Test func copilotUsageParsesPlainTokenAndQuotaSnapshots() throws {
    #expect(CopilotUsageClient.parseToken("gho_abc123\n") == "gho_abc123")
    #expect(CopilotUsageClient.parseToken(#"{"oauth_token":"gho_json"}"#) == "gho_json")

    let json = Data("""
    {
      "copilot_plan": "individual",
      "quota_reset_date_utc": "2027-01-01T00:00:00.000Z",
      "quota_snapshots": {
        "premium_interactions": {"percent_remaining": 85.0, "unlimited": false, "entitlement": 200, "remaining": 170},
        "chat": {"percent_remaining": 100.0, "unlimited": true}
      }
    }
    """.utf8)
    let usage = CopilotUsageClient.parseUsage(json)
    #expect(usage.plan == "Pro")
    let premium = try #require(usage.premium)
    #expect(abs(premium.used - 15) < 0.001)
    #expect(premium.remainingCount == 170)
    #expect(premium.entitlement == 200)
    #expect(premium.resetsAt != nil)
    #expect(usage.chat?.unlimited == true)
}
