import XCTest
@testable import AgentBoardPhone

final class TemplateTests: XCTestCase {
    func testReadsTheMacsTemplateRows() {
        let row = ##"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Review","cards":[{"provider":"claude","kind":"agent","name":"Planner","frame":[[0,0],[600,400]]},{"kind":"postIt","name":"Plan","frame":[[700,0],[340,320]],"text":"# Plan"}],"lines":[{"a":0,"b":1,"aSide":1,"bSide":3}]}"##
        let found = CanvasTemplate.parse(row + "\nnot json\n")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found[0].title, "Review")
        XCTAssertEqual(found[0].summary, "1 agent · 1 post-it")
        XCTAssertEqual(found[0].cards[1].frame, CGRect(x: 700, y: 0, width: 340, height: 320))
        XCTAssertEqual(found[0].lines[0].aSide, .right)
    }
}
