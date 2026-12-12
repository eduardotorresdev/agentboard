import Foundation
import Orchestration
import Testing
@testable import AgentBoard

/// The chats this Mac kept before the core did go to the core once, and leave this Mac only
/// after the core lists them.
struct ChatMigrationTests {
    private let host = UUID()
    private func card(_ name: String, on host: UUID?) -> StoredFileTree {
        StoredFileTree(record: ChatRecord(id: UUID(), worktree: "/work", name: name, frame: .zero), host: host)
    }

    @Test func readsTheFilesThisMacWrote() throws {
        let chat = UUID(), agent = UUID(), id = UUID()
        let json = #"[{"id":"\#(id.uuidString)","agent":"\#(agent.uuidString)","mine":true,"text":"hi","time":10.5}]"#
        let messages = ChatStore.legacyMessages(Data(json.utf8), chat: chat)
        #expect(messages == [ChatMessage(id: id, chat: chat, agent: agent, mine: true, text: "hi", time: Date(timeIntervalSinceReferenceDate: 10.5))])
        #expect(ChatStore.legacyMessages(Data("not json".utf8), chat: chat).isEmpty)
    }

    @Test func handsOverWhatTheCoreLacksAndDropsWhatItHas() {
        let mine = card("Mine", on: host), other = card("Elsewhere", on: nil), done = card("Done", on: host)
        let message = { (chat: UUID) in ChatMessage(chat: chat, agent: UUID(), mine: true, text: "x") }
        let (kept, missing, confirmed) = (message(mine.record.id), message(mine.record.id), message(done.record.id))
        let plan = ChatStore.migration(stored: [mine, other, done], pending: [mine.record.id: [kept, missing], done.record.id: [confirmed]],
                                       host: host, kept: [mine.record, done.record], keptMessages: [kept.id, confirmed.id])
        // The card the core has, but one of its messages it lacks: sent again, only that message.
        #expect(plan.confirmed == [done.record.id])
        #expect(plan.chats == [mine.record])
        #expect(plan.messages == [missing])
        // Before the core has the card, it goes with all its messages; another host's stays out.
        let first = ChatStore.migration(stored: [mine, other], pending: [mine.record.id: [kept]], host: host, kept: [], keptMessages: [])
        #expect(first.confirmed.isEmpty && first.chats == [mine.record] && first.messages == [kept])
    }
}
