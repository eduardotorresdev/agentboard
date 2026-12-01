import AgentRuntime
import Connections
import Foundation
import Observation
import Orchestration

/// A chat card has a file tree card's shape: a named frame in a worktree.
typealias ChatRecord = FileTreeRecord

/// The chat cards: one tab per agent a line joins to the card, showing that agent's conversation
/// and sending to it alone.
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

    init(database: Database?) {
        self.database = database
        stored = (try? database?.fileTrees(table: Self.table)) ?? []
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
