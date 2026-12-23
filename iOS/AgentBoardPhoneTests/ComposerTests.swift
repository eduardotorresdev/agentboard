import Foundation
import XCTest
@testable import ComposerKit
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
        defer { ComposerDrafts.forget(agent) }
        ComposerDrafts.save("also lint", for: agent)
        link.serviced(try fixture("event_promptReturned"))
        XCTAssertEqual(ComposerDrafts.text(agent), "run the tests also lint")
        XCTAssertEqual(link.composerNotices[agent], "Not sent: it exited.")
        link.serviced(try fixture("event_held"))
        XCTAssertEqual(link.heldMessages[agent], 2)
        link.serviced(Data(#"{"held":{"id":"\#(agent.uuidString)","count":0}}"#.utf8))
        XCTAssertNil(link.heldMessages[agent])
    }

    /// The list offers the agent's board but the agent: cards, post-its, pictures, elements.
    @MainActor func testMentionablesAreTheAgentsBoard() {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        let runner = UUID(), note = UUID(), other = UUID()
        for event in [#"{"cardAdded":{"_0":{"id":"\#(agent.uuidString)","worktree":"/w","providerID":"claude","name":"A","frame":[[0,0],[1,1]]}}}"#,
                      #"{"cardAdded":{"_0":{"id":"\#(runner.uuidString)","worktree":"/w","providerID":"runner","name":"dev","frame":[[0,0],[1,1]],"runner":{"command":"npm run dev"}}}}"#,
                      #"{"cardAdded":{"_0":{"id":"\#(other.uuidString)","worktree":"/other","providerID":"claude","name":"B","frame":[[0,0],[1,1]]}}}"#,
                      #"{"postItAdded":{"_0":{"id":"\#(note.uuidString)","worktree":"/w","name":"Plan","frame":[[0,0],[1,1]],"text":""}}}"#] {
            link.serviced(Data(event.utf8))
        }
        XCTAssertEqual(link.mentionables(in: "/w", except: agent).map { "\($0.type) \($0.name)" }, ["runner dev", "postit Plan"])
        // `@@` offers the agent of the other worktree, and a draft that mentions it goes there.
        XCTAssertEqual(link.agentsElsewhere(than: "/w").map(\.shown), ["other › B"])
        let draft = { (id: UUID) in ComposerTextView.token(BoardMention(name: "x", type: "agent", id: id)) }
        XCTAssertEqual(link.elsewhere(in: draft(other), than: "/w").map(\.id), [other])
        XCTAssertEqual(link.elsewhere(in: draft(agent), than: "/w").map(\.id), [])
    }
}
