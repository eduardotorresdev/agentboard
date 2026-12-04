@testable import AgentBoardPhone
import XCTest

final class ProviderUsageTests: XCTestCase {
    func testCodexNamesWindowsByLength() throws {
        let json = #"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":24,"limit_window_seconds":18000,"reset_at":1800000000},"secondary_window":{"used_percent":120,"limit_window_seconds":604800}}}"#
        let usage = try XCTUnwrap(ProviderUsage.parse("codex", json))
        XCTAssertEqual(usage.plan, "Plus")
        XCTAssertEqual(usage.rows.map(\.title), ["Session", "Week"])
        XCTAssertEqual(usage.rows[0].window.resetsAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(usage.rows[1].window.used, 100, "clamped")
        XCTAssertNil(ProviderUsage.parse("codex", "not json"))
        XCTAssertNil(ProviderUsage.parse("codex", "{}"))
    }

    func testCopilotSkipsUnlimitedQuotas() throws {
        let json = #"{"copilot_plan":"individual","quota_reset_date":"2026-12-31","quota_snapshots":{"premium_interactions":{"percent_remaining":85,"unlimited":false},"chat":{"unlimited":true}}}"#
        let usage = try XCTUnwrap(ProviderUsage.parse("copilot", json))
        XCTAssertEqual(usage.plan, "Pro")
        XCTAssertEqual(usage.rows.map(\.title), ["Premium"])
        XCTAssertEqual(usage.rows[0].window.used, 15, accuracy: 0.001)
        XCTAssertNotNil(usage.rows[0].window.resetsAt)
    }

    func testAntigravityKeepsEachPoolsWorstBucket() throws {
        let assist = #"{"cloudaicompanionProject":"p1","paidTier":{"name":"Google AI Pro"}}"#
        let quota = #"{"buckets":[{"modelId":"gemini-2.5-pro","remainingFraction":0.8},{"modelId":"gemini-flash","remainingFraction":0.5},{"modelId":"claude-sonnet","remainingFraction":0.9}]}"#
        let usage = try XCTUnwrap(ProviderUsage.parse("antigravity", "\(assist)\n----\n\(quota)"))
        XCTAssertEqual(usage.plan, "Pro")
        XCTAssertEqual(usage.rows.map(\.title), ["Gemini", "Partner"])
        XCTAssertEqual(usage.rows[0].window.used, 50, accuracy: 0.001)
        XCTAssertEqual(usage.rows[1].window.used, 10, accuracy: 0.001)
        XCTAssertNil(ProviderUsage.parse("antigravity", quota), "needs both answers")
    }

    func testAntigravityFreeTier() throws {
        let usage = try XCTUnwrap(ProviderUsage.parse("antigravity", "{\"currentTier\":{\"id\":\"free-tier\"}}\n----\n{\"buckets\":[]}"))
        XCTAssertEqual(usage.plan, "Free")
        XCTAssertTrue(usage.rows.isEmpty)
    }
}
