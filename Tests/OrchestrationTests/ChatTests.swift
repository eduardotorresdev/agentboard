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
}
