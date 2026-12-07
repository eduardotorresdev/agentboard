@testable import AgentBoardPhone
import XCTest

final class VaultReportTests: XCTestCase {
    func testReadsTheLastLineAndSplitsServersThatWontStart() throws {
        let output = Data("pulling\n{\"version\":3,\"files\":2,\"removed\":1,\"servers\":[\"a\",\"b\"],\"lacking\":[{\"server\":\"b\",\"command\":\"uvx\"}],\"github\":true}\n".utf8)
        let report = try XCTUnwrap(VaultReport(output))
        XCTAssertEqual(report.working, ["a"])
        XCTAssertEqual(report.lacking, ["b": "uvx"])
        XCTAssertEqual(report.summary, "Synced: 2 files written, 1 removed.")
        XCTAssertNil(VaultReport(Data("not json".utf8)))
    }
}
