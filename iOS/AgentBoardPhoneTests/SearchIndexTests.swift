import XCTest
@testable import AgentBoardPhone

final class SearchIndexTests: XCTestCase {
    private func entry(_ title: String, _ detail: String = "", _ group: SearchEntry.Group = .cards) -> SearchEntry {
        SearchEntry(id: title, group: group, title: title, detail: detail, worktree: Worktree(path: "/w"))
    }

    func testRanksTitleStartThenWordThenInsideThenDetailAndIgnoresAccents() {
        let found = SearchIndex.results([entry("Detail", "Revisão"), entry("Inside xrev"), entry("Word rev"), entry("Revisor")], query: "revi")
        XCTAssertEqual(found.map(\.title), ["Revisor", "Detail"])
        let all = SearchIndex.results([entry("Inside xrev"), entry("Word rev"), entry("Rev")], query: "rev")
        XCTAssertEqual(all.map(\.title), ["Rev", "Word rev", "Inside xrev"])
    }

    func testGroupsKeepTheirOrder() {
        let found = SearchIndex.results([entry("a", "", .worktrees), entry("a2", "", .queue)], query: "a")
        XCTAssertEqual(found.map(\.group), [.queue, .worktrees])
    }
}
