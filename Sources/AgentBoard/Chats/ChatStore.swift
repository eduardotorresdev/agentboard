import AgentRuntime
import Connections
import Foundation
import notify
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
    let text: String
    var time = Date()
}

/// The chat cards: one tab per agent a line joins to the card. The user's message reaches the
/// agent as a prompt and the agent answers with `chat_send`, so the card holds the conversation
/// on its own, apart from the terminal.
// shortcut: kept in this Mac's database only; the phone reads and writes the message files through
// this Mac as its host, then posts `changed`. Move them to the core (like file trees) when other
// hosts' boards need them.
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
    /// The Darwin notification posted after another process (the phone) wrote a chat's file.
    static let changed = "dev.agentboard.chats"
    @ObservationIgnored private var token: Int32 = 0

    init(database: Database?) {
        self.database = database
        stored = (try? database?.fileTrees(table: Self.table)) ?? []
        for chat in stored {
            if let data = try? Data(contentsOf: Self.file(of: chat.record.id)),
               let saved = try? JSONDecoder().decode([ChatMessage].self, from: data) { messages[chat.record.id] = saved }
        }
        notify_register_dispatch(Self.changed, &token, .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mergeFiles() }
        }
    }

    /// Takes in what another process wrote to the files: both sides' messages, by id, in time
    /// order, so an answer that landed meanwhile isn't lost. An agent whose last message is the
    /// user's is waiting for it.
    private func mergeFiles() {
        for chat in stored.map(\.record.id) {
            guard let data = try? Data(contentsOf: Self.file(of: chat)),
                  let saved = try? JSONDecoder().decode([ChatMessage].self, from: data) else { continue }
            let mine = messages[chat] ?? []
            var merged = mine
            for message in saved where !merged.contains(where: { $0.id == message.id }) { merged.append(message) }
            merged.sort { $0.time < $1.time }
            guard merged != mine else { continue }
            withAnimation(.smooth) { messages[chat] = merged }
            for agent in Set(merged.map(\.agent)) where merged.last(where: { $0.agent == agent })?.mine == true {
                waiting.insert([chat, agent])
            }
            save(chat)
        }
    }

    private static func file(of chat: UUID) -> URL {
        DataFolder.url.appendingPathComponent("chats/\(chat.uuidString).json")
    }

    private func append(_ message: ChatMessage, to chat: UUID) {
        withAnimation(.smooth) { messages[chat, default: []].append(message) }
        save(chat)
    }

    /// Most an agent's message holds: the user reads it at a glance.
    static let limit = 2000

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

    /// Removes the messages with `agent` from `chat`.
    func clear(_ chat: UUID, with agent: UUID) {
        withAnimation(.smooth) { messages[chat]?.removeAll { $0.agent == agent } }
        waiting.remove([chat, agent])
        save(chat)
    }

    /// `chat_send`: the caller's answer, in the chat card connected to it. `chat_clear`, sent by the
    /// core when `agent_clear` wipes an agent: every card of this board forgets its messages with it.
    private func call(_ name: String, _ arguments: [String: Any], caller: UUID, host: UUID?) -> ToolResult {
        if name == "chat_clear" {
            guard let agent = (arguments["agent"] as? String).flatMap(UUID.init(uuidString:)) else { return .error("`agent` is missing.") }
            for chat in stored where chat.host == host && messages[chat.record.id]?.contains(where: { $0.agent == agent }) == true {
                clear(chat.record.id, with: agent)
            }
            return .text("Cleared.")
        }
        guard name == "chat_send" else { return .error("Unknown tool \(name).") }
        let text = (arguments["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .error("`text` is empty.") }
        let peers = Set(agents(host)?.connections.compactMap { $0.other(than: caller) } ?? [])
        var chats = stored.filter { $0.host == host && peers.contains($0.record.id) }.map(\.record)
        if let wanted = arguments["chat"] as? String {
            chats = chats.filter { $0.id.uuidString.caseInsensitiveCompare(wanted) == .orderedSame || $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
        }
        guard let chat = chats.first else { return .error("No chat card connected to you matches; the user connects one with a line.") }
        guard chats.count == 1 else { return .error("More than one chat is connected to you; name one with `chat`: \(chats.map(\.name).joined(separator: ", ")).") }
        guard text.count <= Self.limit else { return .error("Too long: \(text.count) characters, at most \(Self.limit). Say less: the user reads it at a glance.") }
        append(ChatMessage(agent: caller, mine: false, text: text), to: chat.id)
        waiting.remove([chat.id, caller])
        return .text("Sent to chat “\(chat.name)”.")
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
