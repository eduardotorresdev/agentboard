import AgentRuntime
import Connections
import Foundation

// The chat cards and their messages, kept by the core (see Chat.swift), as chat.rs does in Rust.
extension Orchestrator {
    func chat(_ id: UUID) -> ChatRecord? { chats.first { $0.id == id } }

    func addChat(_ record: ChatRecord, from sender: CoreBoard?) {
        guard chat(record.id) == nil else { return }
        chats.append(record)
        bus.register(ChatElement(id: record.id, store: self))
        try? database?.saveChat(record)
        broadcast(.chatAdded(record), except: sender)
    }

    func updateChat(_ id: UUID, from sender: CoreBoard? = nil, _ change: (inout ChatRecord) -> Void) {
        guard let index = chats.firstIndex(where: { $0.id == id }) else { return }
        change(&chats[index])
        try? database?.saveChat(chats[index])
        broadcast(.chatUpdated(chats[index]), except: sender)
    }

    func removeChat(_ id: UUID, from sender: CoreBoard? = nil) {
        guard chat(id) != nil else { return }
        bus.remove(element: id)
        chats.removeAll { $0.id == id }
        chatMessages.removeAll { $0.chat == id }
        try? database?.deleteChat(id: id)
        broadcast(.chatRemoved(id), except: sender)
    }

    /// Keeps the messages it doesn't have yet (by id), in time order, and tells every board.
    func addChatMessages(_ messages: [ChatMessage]) {
        let known = Set(chats.map(\.id))
        let merged = ChatMessage.merged(chatMessages, messages.filter { known.contains($0.chat) })
        let added = merged.filter { message in !chatMessages.contains { $0.id == message.id } }
        guard !added.isEmpty else { return }
        chatMessages = merged
        for message in added { try? database?.saveChatMessage(message) }
        broadcast(.chatMessages(added))
    }

    /// Forgets the messages with `agent` in `chat`, or in every chat.
    func clearChats(with agent: UUID, in chat: UUID? = nil) {
        for id in chats.map(\.id) where chat == nil || chat == id {
            guard chatMessages.contains(where: { $0.chat == id && $0.agent == agent }) else { continue }
            chatMessages.removeAll { $0.chat == id && $0.agent == agent }
            try? database?.clearChatMessages(chat: id, agent: agent)
            broadcast(.chatCleared(chat: id, agent: agent))
        }
    }

    /// The user's message from a chat card: typed into the agent's terminal as a prompt and
    /// kept in the card. Why not, when the agent can't take it.
    func sendChat(_ text: String, in chat: UUID, to agent: UUID) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name = self.chat(chat)?.name else { return "the chat isn't on the board" }
        guard !text.isEmpty else { return "it is empty" }
        guard let endpoint = agentEndpoints[agent] else { return "it isn't an agent on the board" }
        if let reason = endpoint.promptBlocker { return reason }
        endpoint.prompt(ChatMessage.prompt(text, chat: name))
        addChatMessages([ChatMessage(chat: chat, agent: agent, mine: true, text: text)])
        return nil
    }
}

/// `chat_send`: the caller's answer, in the chat card connected to it. Run by the core, so it
/// works with no board open.
@MainActor
final class ChatTools: ToolProvider {
    private unowned let store: Orchestrator

    init(store: Orchestrator) {
        self.store = store
    }

    func tools(for caller: UUID) -> [ToolDefinition] {
        [ToolDefinition(
            name: "chat_send",
            description: "Writes to a chat card connected to you, where the user reads it formatted as markdown (headings, lists, code, links). When a message comes from a chat, answer it with this, not in your terminal. Be brief: at most 2000 characters; the user reads it at a glance. `chat` names the card, needed only when more than one is connected to you.",
            inputSchema: ["type": "object", "properties": [
                "text": ["type": "string", "description": "The message, in markdown."],
                "chat": ["type": "string", "description": "Name or id of the chat card."],
            ] as [String: Any], "required": ["text"]])]
    }

    func call(_ name: String, arguments: [String: Any], caller: UUID) async -> ToolResult {
        let text = (arguments["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .error("`text` is empty.") }
        var chats = store.bus.peers(of: caller).filter { $0.kind == .chat }
        let missing = ToolResult.error("No chat card connected to you matches; the user connects one with a line.")
        if let wanted = (arguments["chat"] as? String)?.trimmingCharacters(in: .whitespaces), !wanted.isEmpty {
            chats = chats.filter { $0.id.uuidString.caseInsensitiveCompare(wanted) == .orderedSame || $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
        }
        guard let chat = chats.first else { return missing }
        guard chats.count == 1 else { return .error("More than one chat is connected to you; name one with `chat`: \(chats.map(\.name).joined(separator: ", ")).") }
        guard text.count <= ChatMessage.limit else { return .error("Too long: \(text.count) characters, at most \(ChatMessage.limit). Say less: the user reads it at a glance.") }
        store.addChatMessages([ChatMessage(chat: chat.id, agent: caller, mine: false, text: text)])
        return .text("Sent to chat “\(chat.name)”.")
    }
}

/// A chat card as the message bus sees it: `chat_send` finds it along the caller's lines.
@MainActor
final class ChatElement: BoardElement {
    let id: UUID
    private weak var store: Orchestrator?

    init(id: UUID, store: Orchestrator) {
        self.id = id
        self.store = store
    }

    var name: String { store?.chat(id)?.name ?? "" }
    var kind: ElementKind { .chat }
    var detail: String? { nil }
    var board: String? { store?.chat(id).map { boardKey($0.worktree, $0.organizationID) } }
}
