import AgentRuntime
import Connections
import Foundation
import Testing
@testable import Orchestration

/// The core keeps chat cards and their messages (Chat.swift): the user's reach the agent as a
/// prompt, `chat_send` works with no board open, a board's old copy comes in once, and
/// `agent_clear` empties the tabs. Port of chat.rs's `chats_live_in_the_core`.
@Suite(.serialized)
struct ChatTests {
    @Test func chatsLiveInTheCore() async throws {
        let core = try await MainActor.run { try Core() }
        defer { Task { @MainActor in core.stop() } }
        let folder = await MainActor.run { core.folder }
        let a = agent("Ada", in: folder), b = agent("Bob", in: folder)
        let chat = ChatRecord(id: UUID(), worktree: folder.path, name: "Chat", frame: CGRect(x: 0, y: 900, width: 560, height: 680))
        let first = try await board(core)
        first.send(.addCard(a))
        first.send(.addCard(b))
        first.send(.open(id: a.id, cols: 80, rows: 24, start: true))
        first.send(.addChat(chat))
        first.send(.connect(Connection(a: chat.id, b: a.id)))
        try await waitUntil { core.screen(a.id).contains("ready") && core.orchestrator.chat(chat.id) != nil }
        first.send(.sendChat(chat: chat.id, agent: a.id, text: "hi there"))
        try await waitUntil { core.screen(a.id).contains("Message from chat “Chat”") }
        first.disconnect()
        try await Task.sleep(for: .milliseconds(100))

        let sent = try await call("chat_send", ["text": "hello from Ada"], as: a.id, on: core)
        #expect(!sent.isError && sent.text == "Sent to chat “Chat”.", "\(sent.text)")
        #expect(try await call("chat_send", ["text": "no chat"], as: b.id, on: core).isError)
        #expect(try await call("chat_send", ["text": String(repeating: "x", count: 2001)], as: a.id, on: core).isError)
        let messages = { @MainActor in core.orchestrator.chatMessages }
        #expect(await messages().map(\.text) == ["hi there", "hello from Ada"])

        // A board's old copy: what the core has is not taken twice, and older ones go first.
        let kept = try #require(await messages().first)
        let old = ChatMessage(chat: chat.id, agent: a.id, mine: true, text: "from the file", time: kept.time.addingTimeInterval(-60))
        let next = try await board(core)
        let state = try #require(next.serviceState.flatMap(BoardState.init))
        #expect(state.chatMessages?.count == 2)
        next.send(.importChats(chats: [chat], messages: [kept, old, old]))
        next.send(.importChats(chats: [chat], messages: [kept, old]))
        try await waitUntil { core.orchestrator.chatMessages.count == 3 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await messages().map(\.text) == ["from the file", "hi there", "hello from Ada"])

        let cleared = try await call("agent_clear", as: a.id, on: core)
        #expect(!cleared.isError, "\(cleared.text)")
        #expect(await messages().isEmpty)
        next.disconnect()
    }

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
