import ComposerKit
import AgentRuntime
import Connections
import Foundation
import Observation
import Orchestration
import SwiftUI

/// The chat cards: one tab per agent a line joins to the card. The user's message reaches the
/// agent as a prompt and the agent answers with `chat_send`, so the card holds the conversation
/// on its own, apart from the terminal. The core of the card's host keeps the cards and their
/// messages (see Chat.swift); this mirrors them.
@MainActor
@Observable
final class ChatStore {
    static let size = CGSize(width: 560, height: 680)
    private static let table = "chats"

    @ObservationIgnored private let database: Database?
    /// Cards only this Mac's database has: from before the cores kept them, or added while the
    /// host's core can't keep them (it predates them, or hasn't answered yet).
    private var stored: [StoredFileTree]
    /// Messages of those cards from the files this Mac kept them in, by chat, until the core has them.
    private var pending: [UUID: [ChatMessage]] = [:]
    private var boards: [UUID?: Board] = [:]

    init(database: Database?) {
        self.database = database
        stored = (try? database?.fileTrees(table: Self.table)) ?? []
        for chat in stored.map(\.record.id) {
            if let data = try? Data(contentsOf: Self.file(of: chat)) { pending[chat] = Self.legacyMessages(data, chat: chat) }
        }
    }

    /// The file this Mac kept a chat's messages in before the core did.
    private static func file(of chat: UUID) -> URL {
        DataFolder.url.appendingPathComponent("chats/\(chat.uuidString).json")
    }

    /// The messages of a file this Mac wrote, which leave out the chat they are in.
    nonisolated static func legacyMessages(_ data: Data, chat: UUID) -> [ChatMessage] {
        struct Legacy: Decodable {
            let id: UUID
            let agent: UUID
            let mine: Bool
            let text: String
            let time: Date
        }
        let saved = (try? JSONDecoder().decode([Legacy].self, from: data)) ?? []
        return saved.map { ChatMessage(id: $0.id, chat: chat, agent: $0.agent, mine: $0.mine, text: $0.text, time: $0.time) }
    }

    /// Messages by chat card, oldest first: the cores', and those only this Mac has yet.
    var messages: [UUID: [ChatMessage]] {
        var result: [UUID: [ChatMessage]] = [:]
        for board in boards.values {
            for message in board.store?.chatMessages ?? [] { result[message.chat, default: []].append(message) }
        }
        for (chat, local) in pending { result[chat] = ChatMessage.merged(result[chat] ?? [], local) }
        return result
    }

    /// Chat and agent pairs whose agent hasn't answered the user's last message yet.
    var waiting: Set<[UUID]> {
        var result: Set<[UUID]> = []
        for (chat, list) in messages {
            for agent in Set(list.map(\.agent)) where ChatMessage.waiting(list, chat: chat, agent: agent) { result.insert([chat, agent]) }
        }
        return result
    }

    /// Most an agent's message holds: the user reads it at a glance.
    static let limit = ChatMessage.limit

    /// Sends the user's text and files (paths on the card's host) as a message from the card: the
    /// core gives it to the agents it names with `@`, else to every agent joined to the card.
    /// `replyingTo`, an agent's message, sends it to that message's author alone. Why not, when it
    /// can't go.
    func send(_ text: String, files: [String] = [], from chat: UUID, replyingTo answered: ChatMessage? = nil, now: Bool = false) -> String? {
        guard let store = agentStore(of: chat), record(chat) != nil else { return L("The chat isn't on the board.") }
        guard store.chats?.contains(where: { $0.id == chat }) == true else {
            return L("The running core is older than this board; reopen the app to send from here.")
        }
        let agents = connectedAgents(of: chat)
        guard let first = agents.first else { return L("Connect agents to this card to talk to them here.") }
        let answered = answered.flatMap { $0.mine ? nil : $0 }
        let to = answered.map { message in agents.filter { $0.id == message.agent } } ?? agents
        guard !to.isEmpty else { return L("The agent you're answering isn't connected to this card anymore.") }
        let blockers = to.compactMap { store.promptBlocker($0.id) }
        if blockers.count == to.count, let blocker = blockers.first { return blocker }
        store.send(.sendChat(chat: chat, agent: answered?.agent ?? first.id, text: text, files: files.isEmpty ? nil : files, group: true,
                             replyTo: answered?.id, now: now ? true : nil))
        return nil
    }

    /// The largest file of a message brought from another host.
    static let fileLimit = 512 * 1024 * 1024

    /// `message`'s file at `index` (`path` on the card's host) on this Mac: the file itself when
    /// the host is this Mac, else a copy fetched once into the data folder. Nil when it can't come.
    func localFile(_ path: String, index: Int, of message: ChatMessage) async -> URL? {
        guard let store = agentStore(of: message.chat) else { return nil }
        guard store.host != nil else { return FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil }
        let url = DataFolder.url.appendingPathComponent("chats/files/\(message.id.uuidString)/\(index)/\((path as NSString).lastPathComponent)")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        var data = Data()
        while data.count <= Self.fileLimit {
            guard let read = try? await store.ask("fs.read", IntentArgs(path: path, range: IntentRange(offset: data.count, length: Self.readPiece))) else { return nil }
            let piece = read.data ?? Data()
            data += piece
            if piece.count < Self.readPiece { break }
        }
        guard data.count <= Self.fileLimit else { return nil }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? data.write(to: url, options: .atomic)) != nil ? url : nil
    }

    /// `message`'s pictures (`urls`, on this Mac) as a gallery to open in the lightbox; its id.
    func gallery(_ urls: [URL], of message: ChatMessage) async -> UUID? {
        guard let store = agentStore(of: message.chat), let chat = record(message.chat) else { return nil }
        let name = message.mine ? L("Your pictures") : store.record(message.agent)?.name ?? L("Agent")
        return await store.chatGallery(urls, of: message, named: name, in: chat.worktree)
    }

    /// The most one `fs.read` answers with (the core's `READ_LIMIT`).
    private static let readPiece = 16 * 1024 * 1024

    /// Removes every message from `chat`.
    func clear(_ chat: UUID) {
        let agents = Set((messages[chat] ?? []).map(\.agent))
        pending[chat] = nil
        for agent in agents { agentStore(of: chat)?.send(.clearChat(chat: chat, agent: agent)) }
    }

    /// Has every agent of `chat` summarize its own conversation, and clears the chat. Why not, when
    /// one can't take it now: then nothing changes.
    func compact(_ chat: UUID) -> String? {
        guard let store = agentStore(of: chat) else { return L("The chat isn't on the board.") }
        let agents = connectedAgents(of: chat)
        for agent in agents {
            if let blocker = store.promptBlocker(agent.id) { return "\(agent.name): \(blocker)" }
        }
        for agent in agents { _ = store.prompt(agent.id, text: "/compact") }
        clear(chat)
        return nil
    }

    private struct Board { weak var store: AgentStore? }

    private func agents(_ host: UUID? = nil) -> AgentStore? { boards[host]?.store }

    func attach(to agents: AgentStore) {
        let host = agents.host?.id
        boards[host] = Board(store: agents)
        // Only what the core can't keep is listed to it as a board element.
        agents.elementSources[ElementKind.chat.rawValue] = { [weak self, weak agents] in
            guard let self, agents?.chats == nil else { return [] }
            return stored.filter { $0.host == host }.map(\.record).map {
                ElementInfo(id: $0.id, name: $0.name, kind: ElementKind.chat.rawValue, detail: nil, worktree: $0.worktree, frame: $0.frame,
                            organization: $0.organizationID)
            }
        }
        agents.elementRemovers[ElementKind.chat.rawValue] = { [weak self] id in
            if self?.record(id) != nil { self?.remove(id) }
        }
        agents.onChats = { [weak self] in self?.migrate(host) }
        migrate(host)
        agents.elementsChanged()
    }

    /// What of this Mac's own copy the core has (`confirmed`, to delete here), and what to hand
    /// it: the cards on `host` with their messages it lacks. Nothing goes before the core lists it.
    nonisolated static func migration(stored: [StoredFileTree], pending: [UUID: [ChatMessage]], host: UUID?, kept: [ChatRecord],
                                      keptMessages: Set<UUID>) -> (confirmed: [UUID], chats: [ChatRecord], messages: [ChatMessage]) {
        var confirmed: [UUID] = [], chats: [ChatRecord] = [], messages: [ChatMessage] = []
        for card in stored where card.host == host {
            let missing = (pending[card.record.id] ?? []).filter { !keptMessages.contains($0.id) }
            if kept.contains(where: { $0.id == card.record.id }) && missing.isEmpty {
                confirmed.append(card.record.id)
            } else {
                chats.append(card.record)
                messages += missing
            }
        }
        return (confirmed, chats, messages)
    }

    /// Hands the cards and messages only this Mac has to the host's core, once it keeps chats.
    /// They leave this Mac only once the core lists them, so one lost on the way goes again.
    func migrate(_ host: UUID?) {
        guard let agents = agents(host), let kept = agents.chats else { return }
        let plan = Self.migration(stored: stored, pending: pending, host: host, kept: kept, keptMessages: Set(agents.chatMessages.map(\.id)))
        for id in plan.confirmed {
            try? database?.deleteFileTree(id: id, table: Self.table)
            try? FileManager.default.removeItem(at: Self.file(of: id))
            stored.removeAll { $0.record.id == id }
            pending[id] = nil
        }
        if !plan.chats.isEmpty { agents.send(.importChats(chats: plan.chats, messages: plan.messages)) }
        if !plan.confirmed.isEmpty { agents.elementsChanged() }
    }

    /// The cards on the host, the core's first.
    private func cards(on host: UUID?) -> [ChatRecord] {
        let kept = agents(host)?.chats ?? []
        return kept + stored.filter { card in card.host == host && !kept.contains { $0.id == card.record.id } }.map(\.record)
    }

    private func host(of id: UUID) -> UUID? {
        boards.keys.first { cards(on: $0).contains { $0.id == id } } ?? nil
    }

    func chats(in worktree: String, on host: UUID? = nil) -> [ChatRecord] {
        let organization = agents()?.organizationID ?? OrganizationHome.defaultID
        return cards(on: host).filter { $0.worktree == worktree && $0.organizationID == organization }
    }

    func record(_ id: UUID) -> ChatRecord? {
        for host in boards.keys { if let found = cards(on: host).first(where: { $0.id == id }) { return found } }
        return nil
    }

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
        if let agents = agents(host), agents.chats != nil {
            agents.chats?.append(record)
            agents.send(.addChat(record))
        } else {
            stored.append(StoredFileTree(record: record, host: host))
            try? database?.saveFileTree(stored[stored.count - 1], table: Self.table)
            agents(host)?.elementsChanged()
        }
        return record
    }

    func remove(_ id: UUID) {
        let agents = self.agents(host(of: id))
        agents?.dropConnections(touching: id)
        ComposerDrafts.forget(id)
        if agents?.chats?.contains(where: { $0.id == id }) == true {
            agents?.chats?.removeAll { $0.id == id }
            agents?.chatMessages.removeAll { $0.chat == id }
            agents?.send(.removeChat(id))
        }
        // From this Mac's database too, or the next welcome would hand it back to the core.
        if stored.contains(where: { $0.record.id == id }) {
            stored.removeAll { $0.record.id == id }
            pending[id] = nil
            try? FileManager.default.removeItem(at: Self.file(of: id))
            try? database?.deleteFileTree(id: id, table: Self.table)
            agents?.elementsChanged()
        }
    }

    func raise(_ id: UUID) {
        guard let agents = agents(host(of: id)), var chats = agents.chats, let index = chats.firstIndex(where: { $0.id == id }),
              index != chats.count - 1 else { return }
        chats.append(chats.remove(at: index))
        agents.chats = chats
    }

    func setFrame(_ frame: CGRect, for id: UUID, persist: Bool) {
        let host = host(of: id)
        if let agents = agents(host), let index = agents.chats?.firstIndex(where: { $0.id == id }) {
            agents.chats?[index].frame = frame
            if persist, let chat = agents.chats?[index] { agents.send(.updateChat(chat)) }
        } else if let index = stored.firstIndex(where: { $0.record.id == id }) {
            stored[index].record.frame = frame
            if persist {
                try? database?.saveFileTree(stored[index], table: Self.table)
                agents(host)?.elementsChanged()
            }
        }
    }

    /// Its title, as the user wrote it; an empty one keeps the old.
    func rename(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let host = host(of: id)
        if let agents = agents(host), let index = agents.chats?.firstIndex(where: { $0.id == id }) {
            agents.chats?[index].name = name
            if let chat = agents.chats?[index] { agents.send(.updateChat(chat)) }
        } else if let index = stored.firstIndex(where: { $0.record.id == id }) {
            stored[index].record.name = name
            try? database?.saveFileTree(stored[index], table: Self.table)
            agents(host)?.elementsChanged()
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
