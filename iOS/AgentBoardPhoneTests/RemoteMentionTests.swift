import XCTest
@testable import AgentBoardPhone

final class RemoteMentionTests: XCTestCase {
    func testDoubleAtTakesSpacesAndPicksTheAgent() {
        var draft = ComposerDraft(text: "please @@other wt")
        let query = draft.remoteQuery(before: draft.text.endIndex)
        XCTAssertEqual(query?.word, "other wt")
        XCTAssertNil(draft.query(before: draft.text.endIndex), "a single-@ list must not open for @@")
        let id = UUID()
        _ = draft.pickRemote(BoardMention(name: "Reviewer", type: "agent", id: id), before: draft.text.endIndex)
        XCTAssertEqual(draft.text, "please @Reviewer ")
        XCTAssertEqual(draft.remoteTargets { $0 == id }, [id])
        XCTAssertEqual(draft.remoteTargets { _ in false }, [])
    }

    func testDoubleAtInsideAWordAsksNothing() {
        let draft = ComposerDraft(text: "mail@@x")
        XCTAssertNil(draft.remoteQuery(before: draft.text.endIndex))
    }
}

final class AttachmentPathTests: XCTestCase {
    func testSpacesAndShellCharactersAreEscaped() {
        XCTAssertEqual(ComposerDraft.typed("/Users/a/Library/Application Support/x (1).png"),
                       "/Users/a/Library/Application\\ Support/x\\ \\(1\\).png ")
    }
}
