@testable import AgentBoardPhone
import AgentRuntime
import XCTest

final class BrowseTests: XCTestCase {
    private func worktree(_ path: String, project: String = "p", position: Int? = nil) -> Worktree {
        Worktree(path: path, project: project, host: "h", position: position)
    }

    private func order(_ browse: Browse) -> [String] {
        OrganizationGroup.group(browse).flatMap(\.projects).flatMap(\.worktrees).map(\.path)
    }

    func testBrowseCacheRoundTrips() throws {
        let host = Host(id: UUID().uuidString, name: "h", platform: "linux", public_key: "k", online: true, paths: [TailscaleTransport.id: HostPath(addresses: ["10.0.0.1"])])
        let org = Organization(id: UUID(), name: "Work", color: 2, image: Data([1, 2, 3]))
        let snapshot = BrowseCache.Snapshot(hosts: [host], browse: Browse(organizations: [org], worktrees: [worktree("/b", position: 1), worktree("/a")]))
        let decoded = try JSONDecoder().decode(BrowseCache.Snapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(decoded.browse.worktrees.map(\.path), ["/b", "/a"], "the order shown is kept")
    }

    @MainActor func testBoardCacheRoundTrips() throws {
        let card = Card(id: UUID(), worktree: "/w", providerID: "claude", name: "Claude", frame: CGRect(x: 1, y: 2, width: 3, height: 4), runner: nil)
        let cache = BoardCache(cards: [card], lines: [Line(id: UUID(), a: card.id, b: UUID())],
                               postIts: [PostIt(id: UUID(), worktree: "/w", name: "Post-it", frame: .zero, text: "hi")],
                               media: [Media(id: UUID(), worktree: "/w", name: "Picture", frame: .zero, file: "a.png")],
                               elements: [Element(id: UUID(), name: "Browser", kind: "browser", detail: nil, worktree: "/w", frame: .zero)])
        XCTAssertEqual(try JSONDecoder().decode(BoardCache.self, from: JSONEncoder().encode(cache)), cache)
        let host = UUID().uuidString
        BoardCache.save(cache, host: host)
        XCTAssertEqual(BoardCache.load(host: host), cache)
        // A link starts from it, not live, before any welcome.
        let link = HostLink(host: Host(id: host, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        XCTAssertEqual(link.cards, [card])
        XCTAssertFalse(link.live)
    }

    func testReconcileKeepsTheShownOrderAndAppendsNewOnes() {
        let shown = Browse(worktrees: [worktree("/c"), worktree("/a"), worktree("/gone")])
        let next = Browse(worktrees: [worktree("/a"), worktree("/new"), worktree("/c")])
        XCTAssertEqual(order(shown.reconciled(next)), ["/c", "/a", "/new"])
    }

    func testCatalogPositionWinsOverTheRememberedOrder() {
        let shown = Browse(worktrees: [worktree("/b"), worktree("/a"), worktree("/x")])
        let next = Browse(worktrees: [worktree("/x"), worktree("/b", position: 1), worktree("/a", position: 0)])
        XCTAssertEqual(order(shown.reconciled(next)), ["/a", "/b", "/x"])
    }

    func testProjectsKeepTheirPlaceWithoutCatalogPositions() {
        let shown = Browse(worktrees: [worktree("/z1", project: "zeta"), worktree("/a1", project: "alpha")])
        let next = Browse(worktrees: [worktree("/a1", project: "alpha"), worktree("/z1", project: "zeta"), worktree("/m1", project: "mid")])
        XCTAssertEqual(OrganizationGroup.group(shown.reconciled(next)).flatMap(\.projects).map(\.name), ["zeta", "alpha", "mid"])
    }

    func testAFailedOrPartialLoadNeverReplacesWhatIsShown() {
        let org = Organization(id: UUID(), name: "Work")
        let shown = Browse(organizations: [org], worktrees: [worktree("/a")])
        XCTAssertNil(shown.updated(with: nil, settled: true), "the account server didn't answer")
        XCTAssertNil(shown.updated(with: Browse(organizations: [org], worktrees: [worktree("/b")]), settled: false), "a host still connecting")
        XCTAssertNil(shown.updated(with: Browse(), settled: true), "empty over something shown")
        XCTAssertEqual(shown.updated(with: Browse(organizations: [org], worktrees: [worktree("/b")]), settled: true)?.worktrees.map(\.path), ["/b"])
        // Nothing shown yet: whatever arrives is better than nothing.
        XCTAssertEqual(Browse().updated(with: Browse(worktrees: [worktree("/a")]), settled: false)?.worktrees.map(\.path), ["/a"])
    }

    func testOrganizationsFollowTheCatalogOrder() {
        let first = Organization(id: OrganizationHome.defaultID, name: "Default"), second = Organization(id: UUID(), name: "Alpha")
        let browse = Browse(organizations: [first, second], worktrees: [Worktree(path: "/a", project: "p", organization: second.id, host: "h")])
        XCTAssertEqual(OrganizationGroup.group(browse).map(\.organization.name), ["Default", "Alpha"])
    }

    func testParsesTheUsageScriptsOutput() throws {
        let output = """
        plan max
        {"five_hour":{"utilization":37.5,"resets_at":"2026-11-28T15:00:00.123+00:00"},"seven_day":{"utilization":84,"resets_at":"2026-12-01T00:00:00Z"},"seven_day_opus":null}
        """
        let usage = try XCTUnwrap(AgentUsage.parse(output))
        XCTAssertEqual(usage.plan, "max")
        XCTAssertEqual(usage.session?.used, 37.5)
        XCTAssertEqual(usage.week?.used, 84)
        XCTAssertNotNil(usage.session?.resetsAt)
        XCTAssertEqual(usage.week?.resetsAt, ISO8601DateFormatter().date(from: "2026-12-01T00:00:00Z"))
        // No 5-hour window, no plan known.
        let weekOnly = try XCTUnwrap(AgentUsage.parse("plan \n{\"five_hour\":null,\"seven_day\":{\"utilization\":5}}"))
        XCTAssertNil(weekOnly.plan)
        XCTAssertNil(weekOnly.session)
        // Nothing usable: hidden.
        XCTAssertNil(AgentUsage.parse(""))
        XCTAssertNil(AgentUsage.parse("plan pro\nnot json"))
        XCTAssertNil(AgentUsage.parse("plan pro\n{\"error\":\"unauthorized\"}"))
    }

    func testComputeFormatsAsTheMac() {
        let tenth = Locale.current.decimalSeparator ?? "."
        XCTAssertEqual(HostStats.used(3_328_599_655, of: 8_589_934_592), "3\(tenth)1 / 8 GB")
        XCTAssertEqual(HostStats.verdict(0.5), "Healthy")
        XCTAssertEqual(HostStats.verdict(0.8), "Under load")
        XCTAssertEqual(HostStats.verdict(0.95), "Critical")
        let stats = HostStats(cpu: 0.99, memoryUsed: 1, memoryTotal: 4, diskUsed: 9, diskTotal: 10, load: 2, cores: 8)
        XCTAssertEqual(stats.strain, 0.9, accuracy: 0.0001, "the most used of load per core, memory and disk, not a CPU burst")
        XCTAssertNil(AgentUsage.resets(.init(used: 10, resetsAt: nil)))
        XCTAssertEqual(AgentUsage.resets(.init(used: 10, resetsAt: Date()))?.hasPrefix("Resets "), true)
    }
}
