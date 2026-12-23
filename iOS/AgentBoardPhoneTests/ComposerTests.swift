import Foundation
import XCTest
@testable import AgentBoardPhone

final class ComposerTests: XCTestCase {
    private let agent = UUID(uuidString: "00000001-ABCD-4EF0-8A1B-000000000001")!

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../core/fixtures/orchestration/\(name).json"))
    }

    func testDecodesHeldAndReturnedPromptsFromTheCoresFixtures() throws {
        guard case .held(agent, 2) = try JSONDecoder().decode(BoardUpdate.self, from: fixture("event_held")) else { return XCTFail("held") }
        guard case .promptReturned(agent, "run the tests", "it exited") = try JSONDecoder().decode(BoardUpdate.self, from: fixture("event_promptReturned"))
        else { return XCTFail("promptReturned") }
        XCTAssertEqual(try JSONSerialization.jsonObject(with: BoardSay.deliverHeld(agent)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: fixture("request_deliverHeld")) as? NSDictionary)
        let chat = UUID(uuidString: "00000004-ABCD-4EF0-8A1B-000000000004")!
        XCTAssertEqual(try JSONSerialization.jsonObject(with: BoardSay.clearChat(chat, agent: agent)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: fixture("request_clearChat")) as? NSDictionary)
    }

    /// The returned prompt goes back in front of what was typed since, with the Mac's notice;
    /// the held count shows until it drops to zero.
    @MainActor func testAReturnedPromptComesBackToItsComposer() throws {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        link.drafts[agent] = ComposerDraft(text: "also lint")
        link.serviced(try fixture("event_promptReturned"))
        XCTAssertEqual(link.drafts[agent]?.text, "run the tests also lint")
        XCTAssertEqual(link.composerNotices[agent], "Not sent: it exited.")
        link.serviced(try fixture("event_held"))
        XCTAssertEqual(link.heldMessages[agent], 2)
        link.serviced(Data(#"{"held":{"id":"\#(agent.uuidString)","count":0}}"#.utf8))
        XCTAssertNil(link.heldMessages[agent])
    }

    func testARestoredPromptKeepsItsMentions() {
        let post = BoardMention(name: "Plan", type: "postit", id: UUID())
        var draft = ComposerDraft()
        draft.restore("read \(post.serialized) first")
        XCTAssertEqual(draft.text, "read @Plan first")
        XCTAssertEqual(draft.serialized, "read \(post.serialized) first")
    }

    /// Picking replaces the `@word` with the readable name; sending writes the Mac's token.
    func testPickingInsertsTheMacsToken() throws {
        let a = BoardMention(name: "Claude", type: "agent", id: UUID())
        let b = BoardMention(name: "Claude 2", type: "agent", id: UUID())
        let odd = BoardMention(name: "x[1]", type: "postit", id: UUID())
        var draft = ComposerDraft(text: "ask @cl")
        let caret = try XCTUnwrap(draft.pick(b, before: draft.text.endIndex))
        XCTAssertEqual(draft.text, "ask @Claude 2 ")
        XCTAssertEqual(caret, draft.text.endIndex)
        draft.text += "and @"
        _ = draft.pick(a, before: draft.text.endIndex)
        draft.text += "about @x"
        _ = draft.pick(odd, before: draft.text.endIndex)
        XCTAssertEqual(draft.serialized, "ask @[Claude 2](agent:\(b.id.uuidString)) and @[Claude](agent:\(a.id.uuidString)) about @[x(1)](postit:\(odd.id.uuidString)) ")
    }

    func testTheListOpensOnlyOnAnAtThatStartsAWord() {
        let draft = { (text: String) in ComposerDraft(text: text).query(before: text.endIndex)?.word }
        XCTAssertEqual(draft("@"), "")
        XCTAssertEqual(draft("hi @Pla"), "pla")
        XCTAssertNil(draft("me@mail"))
        XCTAssertNil(draft("@@other"))
        XCTAssertNil(draft("@plan done"))
        let elements = [BoardMention(name: "Plan", type: "postit", id: UUID()), BoardMention(name: "Tests", type: "runner", id: UUID())]
        XCTAssertEqual(ComposerDraft.matches("an", in: elements).map(\.name), ["Plan"])
        XCTAssertEqual(ComposerDraft.matches("", in: elements).count, 2)
    }

    /// The list offers the agent's board but the agent: cards, post-its, pictures, elements.
    @MainActor func testMentionablesAreTheAgentsBoard() {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        let runner = UUID(), note = UUID()
        for event in [#"{"cardAdded":{"_0":{"id":"\#(agent.uuidString)","worktree":"/w","providerID":"claude","name":"A","frame":[[0,0],[1,1]]}}}"#,
                      #"{"cardAdded":{"_0":{"id":"\#(runner.uuidString)","worktree":"/w","providerID":"runner","name":"dev","frame":[[0,0],[1,1]],"runner":{"command":"npm run dev"}}}}"#,
                      #"{"cardAdded":{"_0":{"id":"\#(UUID().uuidString)","worktree":"/other","providerID":"claude","name":"B","frame":[[0,0],[1,1]]}}}"#,
                      #"{"postItAdded":{"_0":{"id":"\#(note.uuidString)","worktree":"/w","name":"Plan","frame":[[0,0],[1,1]],"text":""}}}"#] {
            link.serviced(Data(event.utf8))
        }
        XCTAssertEqual(link.mentionables(for: agent).map { "\($0.type) \($0.name)" }, ["runner dev", "postit Plan"])
    }
}
