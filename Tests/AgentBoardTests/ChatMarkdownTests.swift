@testable import AgentBoard
import XCTest

final class ChatMarkdownTests: XCTestCase {
    func testBlocksSplitHeadingsListsQuotesAndCode() {
        let text = "# Done\nFixed the **bug**\nin two places.\n\n- one\n2. two\n> note\n```\nlet x = 1\n\n```"
        XCTAssertEqual(MarkdownBlocks.blocks(text), [
            .heading("Done"), .paragraph("Fixed the **bug**\nin two places."),
            .bullet("one", marker: "•"), .bullet("two", marker: "2."), .quote("note"), .code("let x = 1\n"),
        ])
    }
}
