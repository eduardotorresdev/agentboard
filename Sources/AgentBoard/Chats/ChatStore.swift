import AgentRuntime
import Connections
import Foundation
import Observation
import Orchestration
import SwiftUI

/// A chat card has a file tree card's shape: a named frame in a worktree.
typealias ChatRecord = FileTreeRecord

/// One message in a chat card: the user's to an agent, or the agent's answer (`chat_send`).
struct ChatMessage: Codable, Hashable, Identifiable {
    var id = UUID()
    let agent: UUID
    let mine: Bool
    var text: String
    var time = Date()
}

/// The chat cards: one tab per agent a line joins to the card. The user's message reaches the
/// agent as a prompt and the agent answers with `chat_send`, so the card holds the conversation
/// on its own, apart from the terminal.
// shortcut: kept in this Mac's database only, so the phone and other Macs don't see them; move
// them to the core (like file trees) when another board needs them.
@MainActor
@Observable
final class ChatStore {
    static let size = CGSize(width: 560, height: 680)
    private static let table = "chats"

    @ObservationIgnored private let database: Database?
    private var stored: [StoredFileTree]
    private var boards: [UUID?: Board] = [:]

    /// Messages by chat card, oldest first; kept in a file per card.
    private(set) var messages: [UUID: [ChatMessage]] = [:]
    /// Chat and agent pairs whose agent hasn't answered the user's last message yet.
    private(set) var waiting: Set<[UUID]> = []

    init(database: Database?) {
        self.database = database
        stored = (try? database?.fileTrees(table: Self.table)) ?? []
        for chat in stored {
            if let data = try? Data(contentsOf: Self.file(of: chat.record.id)),
               let saved = try? JSONDecoder().decode([ChatMessage].self, from: data) { messages[chat.record.id] = saved }
        }
    }

    private static func file(of chat: UUID) -> URL {
        DataFolder.url.appendingPathComponent("chats/\(chat.uuidString).json")
    }

    private func append(_ message: ChatMessage, to chat: UUID) {
        withAnimation(.smooth) { messages[chat, default: []].append(message) }
        save(chat)
    }

    /// Most an agent's call and its whole message hold: the user reads them at a glance.
    static let partLimit = 1500, messageLimit = 4000

    private func save(_ chat: UUID) {
        let url = Self.file(of: chat)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(messages[chat] ?? []).write(to: url, options: .atomic)
    }

    /// Sends the user's text to `agent` as a message from the card; why not, when it can't go.
    func send(_ text: String, from chat: UUID, to agent: UUID) -> String? {
        guard let store = agentStore(of: chat), let name = record(chat)?.name else { return L("The chat isn't on the board.") }
        let prompt = "Message from chat “\(name)” (answer with chat_send):\n\n\(text)"
        guard store.prompt(agent, text: prompt) else { return store.promptBlocker(agent) ?? L("Not sent.") }
        append(ChatMessage(agent: agent, mine: true, text: text), to: chat)
        waiting.insert([chat, agent])
        return nil
    }

    /// `chat_send`: the caller's answer, in the chat card connected to it.
    private func call(_ name: String, _ arguments: [String: Any], caller: UUID, host: UUID?) -> ToolResult {
        guard name == "chat_send" else { return .error("Unknown tool \(name).") }
        let raw = arguments["text"] as? String ?? ""
        // A part keeps its leading space or newline, which joins it to the one before.
        let text = arguments["continues"] == nil ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : raw
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .error("`text` is empty.") }
        let peers = Set(agents(host)?.connections.compactMap { $0.other(than: caller) } ?? [])
        var chats = stored.filter { $0.host == host && peers.contains($0.record.id) }.map(\.record)
        if let wanted = arguments["chat"] as? String {
            chats = chats.filter { $0.id.uuidString.caseInsensitiveCompare(wanted) == .orderedSame || $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
        }
        guard let chat = chats.first else { return .error("No chat card connected to you matches; the user connects one with a line.") }
        guard chats.count == 1 else { return .error("More than one chat is connected to you; name one with `chat`: \(chats.map(\.name).joined(separator: ", ")).") }
        guard text.count <= Self.partLimit else { return .error("Too long: \(text.count) characters, at most \(Self.partLimit) a call. Shorten it, or stream it in parts with `more` and `continues`.") }
        let more = arguments["more"] as? Bool ?? false
        defer { if more { waiting.insert([chat.id, caller]) } else { waiting.remove([chat.id, caller]) } }
        if let continues = arguments["continues"] as? String {
            guard let index = messages[chat.id]?.firstIndex(where: { $0.id.uuidString.caseInsensitiveCompare(continues) == .orderedSame && $0.agent == caller }),
                  let message = messages[chat.id]?[index] else { return .error("No message of yours with id \(continues) in “\(chat.name)”.") }
            let joined = message.text + text
            guard joined.count <= Self.messageLimit else { return .error("The message would pass \(Self.messageLimit) characters; end it and start a new one, or say less.") }
            withAnimation(.smooth) { messages[chat.id]?[index].text = joined }
            save(chat.id)
            return .text("Added to message \(message.id.uuidString).")
        }
        let message = ChatMessage(agent: caller, mine: false, text: text)
        append(message, to: chat.id)
        return .text("Sent to chat “\(chat.name)” as message \(message.id.uuidString)\(more ? "; add to it with `continues`" : "").")
    }

    private struct Board { weak var store: AgentStore? }

    private func agents(_ host: UUID? = nil) -> AgentStore? { boards[host]?.store }

    func attach(to agents: AgentStore) {
        let host = agents.host?.id
        boards[host] = Board(store: agents)
        agents.elementSources[ElementKind.chat.rawValue] = { [weak self] in
            (self?.stored ?? []).filter { $0.host == host }.map(\.record).map {
                ElementInfo(id: $0.id, name: $0.name, kind: ElementKind.chat.rawValue, detail: nil, worktree: $0.worktree, frame: $0.frame,
                            organization: $0.organizationID)
            }
        }
        agents.chatTools = { [weak self] name, arguments, caller in
            self?.call(name, arguments, caller: caller, host: host) ?? .error("Chats aren't available.")
        }
        agents.elementRemovers[ElementKind.chat.rawValue] = { [weak self] id in
            if self?.record(id) != nil { self?.remove(id) }
        }
        agents.elementsChanged()
    }

    private func host(of id: UUID) -> UUID? { stored.first { $0.record.id == id }?.host }

    func chats(in worktree: String, on host: UUID? = nil) -> [ChatRecord] {
        let organization = agents()?.organizationID ?? OrganizationHome.defaultID
        return stored.filter { $0.host == host && $0.record.worktree == worktree && $0.record.organizationID == organization }.map(\.record)
    }

    func record(_ id: UUID) -> ChatRecord? { stored.first { $0.record.id == id }?.record }

    @discardableResult
    func add(to worktree: String, on host: UUID? = nil, at origin: CGPoint) -> ChatRecord {
        let organization = agents()?.organizationID ?? OrganizationHome.defaultID
        let taken = Set(chats(in: worktree, on: host).map { $0.name.lowercased() })
        let base = L("Chat")
        var name = base
        var number = 2
        while taken.contains(name.lowercased()) {
            name = "\(base) \(number)"
            number += 1
        }
        let record = ChatRecord(id: UUID(), worktree: worktree, name: name, frame: CGRect(origin: origin, size: Self.size), organization: organization)
        stored.append(StoredFileTree(record: record, host: host))
        try? database?.saveFileTree(stored[stored.count - 1], table: Self.table)
        agents(host)?.elementsChanged()
        return record
    }

    func remove(_ id: UUID) {
        let agents = self.agents(host(of: id))
        agents?.dropConnections(touching: id)
        stored.removeAll { $0.record.id == id }
        messages[id] = nil
        try? FileManager.default.removeItem(at: Self.file(of: id))
        try? database?.deleteFileTree(id: id, table: Self.table)
        agents?.elementsChanged()
    }

    func raise(_ id: UUID) {
        guard let index = stored.firstIndex(where: { $0.record.id == id }), index != stored.count - 1 else { return }
        stored.append(stored.remove(at: index))
    }

    func setFrame(_ frame: CGRect, for id: UUID, persist: Bool) {
        guard let index = stored.firstIndex(where: { $0.record.id == id }) else { return }
        stored[index].record.frame = frame
        if persist {
            try? database?.saveFileTree(stored[index], table: Self.table)
            agents(stored[index].host)?.elementsChanged()
        }
    }

    /// The store the card's agents are on.
    func agentStore(of id: UUID) -> AgentStore? { agents(host(of: id)) }

    /// The agents a line joins to the card: one tab each.
    func connectedAgents(of id: UUID) -> [AgentRecord] {
        guard let agents = agentStore(of: id) else { return [] }
        let peers = Set(agents.connections.compactMap { $0.other(than: id) })
        return agents.agents.filter { peers.contains($0.id) && $0.runner == nil }
    }
}
