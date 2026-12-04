import XCTest
@testable import AgentBoardPhone

final class FileEntryTests: XCTestCase {
    func testFoldersFirstThenFilesByNameAndMissingDropped() {
        let listed = FileEntry.parse(["entries": [
            ["name": "b.swift", "kind": "file", "size": 10],
            ["name": "Sources", "kind": "folder"],
            ["name": "gone", "kind": "missing"],
            ["name": "A.md", "kind": "file"],
            ["name": ".github", "kind": "folder"],
        ]])
        XCTAssertEqual(listed.map(\.name), [".github", "Sources", "A.md", "b.swift"])
        XCTAssertEqual(listed.last?.size, 10)
    }
}
