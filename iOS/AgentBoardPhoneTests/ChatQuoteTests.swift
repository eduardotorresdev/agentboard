import XCTest
@testable import AgentBoardPhone

final class ChatQuoteTests: XCTestCase {
    func testAReplyCarriesTheQuoteAndSplitsBackApart() {
        let sent = ChatQuote.compose("yes, do it", quoting: "Shall I run\nthe tests?")
        XCTAssertEqual(sent, "> Shall I run\n> the tests?\n\nyes, do it")
        let parts = ChatQuote.split(sent)
        XCTAssertEqual(parts.quote, "Shall I run\nthe tests?")
        XCTAssertEqual(parts.body, "yes, do it")
    }

    func testAMessageThatIsOnlyAQuoteStaysWhole() {
        XCTAssertNil(ChatQuote.split("> just a quote").quote)
        XCTAssertNil(ChatQuote.split("plain").quote)
    }
}
