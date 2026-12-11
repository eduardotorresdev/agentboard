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

    @Test func typingAnAtOffersTheNamesThatFit() {
        #expect(ChatMention.query(in: "hi @Cl") == "Cl")
        #expect(ChatMention.query(in: "@") == "")
        #expect(ChatMention.query(in: "me@cl") == nil)
        #expect(ChatMention.query(in: "@Claude done\nnext") == nil)
        #expect(ChatMention.matches("cl", in: ["Claude", "Claude 2", "Codex"]) == ["Claude", "Claude 2"])
        #expect(ChatMention.matches("Codex", in: ["Codex"]).isEmpty)
        #expect(ChatMention.complete("hi @Cl", with: "Claude 2") == "hi @Claude 2 ")
    }

    /// `@` and a whole agent name, then a space, makes a tag; messages show each mention as one.
    @Test func mentionsBecomeTags() {
        let names = ["Claude", "Claude 2", "Codex"]
        #expect(ChatMention.finished("hi @claude", names: names)?.name == "Claude")
        #expect(ChatMention.finished("hi @Claude 2", names: names)?.name == "Claude 2")
        #expect(ChatMention.finished("hi@Claude", names: names) == nil)
        #expect(ChatMention.finished("hi @Cla", names: names) == nil)
        let parts = ChatMention.segments("@codex and @CLAUDE 2, not me@Claude or @Claudette", names: names)
        #expect(parts.map(\.text) == ["@codex", " and ", "@CLAUDE 2", ", not me@Claude or @Claudette"])
        #expect(parts.map(\.name) == ["Codex", nil, "Claude 2", nil])
    }

    @Test func aReplyCarriesTheQuoteAndSplitsBackApart() {
        let sent = ChatQuote.compose("yes, do it", quoting: "Shall I run\nthe tests?")
        #expect(sent == "> Shall I run\n> the tests?\n\nyes, do it")
        let parts = ChatQuote.split(sent)
        #expect(parts.quote == "Shall I run\nthe tests?")
        #expect(parts.body == "yes, do it")
        #expect(ChatQuote.split("> just a quote").quote == nil)
    }
}
