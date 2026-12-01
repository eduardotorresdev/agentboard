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
