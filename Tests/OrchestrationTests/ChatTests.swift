import AgentRuntime
import Connections
import Foundation
import Testing
@testable import Orchestration

@Suite(.serialized)
struct ChatTests {

    @Test func messagesMergeByIDInTimeOrder() {
        let chat = UUID(), agent = UUID()
        let late = ChatMessage(chat: chat, agent: agent, mine: false, text: "late", time: Date(timeIntervalSinceReferenceDate: 20))
        let early = ChatMessage(chat: chat, agent: agent, mine: true, text: "early", time: Date(timeIntervalSinceReferenceDate: 10))
        let merged = ChatMessage.merged([late], [early, late, early])
        #expect(merged.map(\.text) == ["early", "late"])
        #expect(!ChatMessage.waiting(merged, chat: chat, agent: agent))
        #expect(ChatMessage.waiting([early], chat: chat, agent: agent))
    }

    @Test func inAGroupAnAgentWaitsOnlyForWhatReachedIt() {
        let chat = UUID(), ada = UUID(), bob = UUID()
        let toBoth = ChatMessage(chat: chat, agent: ada, mine: true, text: "plan it", time: Date(timeIntervalSinceReferenceDate: 1), to: [ada, bob])
        let adaAnswers = ChatMessage(chat: chat, agent: ada, mine: false, text: "@Bob yours", time: Date(timeIntervalSinceReferenceDate: 2), to: [bob])
        #expect(ChatMessage.waiting([toBoth], chat: chat, agent: bob))
        #expect(!ChatMessage.waiting([toBoth, adaAnswers], chat: chat, agent: ada))
        #expect(ChatMessage.waiting([toBoth, adaAnswers], chat: chat, agent: bob))
        let toAdaOnly = ChatMessage(chat: chat, agent: ada, mine: true, text: "@Ada you", time: Date(timeIntervalSinceReferenceDate: 3), to: [ada])
        #expect(!ChatMessage.waiting([toAdaOnly], chat: chat, agent: bob))
    }

    /// Suggested answers stay while only agents write, and go once the user does.
    @Test func suggestionsLastUntilTheUserWrites() {
        let chat = UUID(), ada = UUID()
        func message(_ text: String, mine: Bool = false, suggestions: [String]? = nil) -> ChatMessage {
            ChatMessage(chat: chat, agent: ada, mine: mine, text: text, suggestions: suggestions)
        }
        let asks = message("Merge it?", suggestions: ["Yes", "No"])
        #expect(ChatMessage.suggesting([]) == nil)
        #expect(ChatMessage.suggesting([asks]) == asks)
        #expect(ChatMessage.suggesting([asks, message("tests passed")]) == asks)
        #expect(ChatMessage.suggesting([asks, message("yes", mine: true)]) == nil)
        #expect(ChatMessage.suggesting([asks, message("yes", mine: true), message("done")]) == nil)
    }
}
