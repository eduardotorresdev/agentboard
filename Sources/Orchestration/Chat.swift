import Foundation

/// A chat card has a file tree card's shape: a named frame in a worktree. The core keeps it and
/// its messages, so `chat_send` works with no board open and every board shows the same.
public typealias ChatRecord = FileTreeRecord

/// One message in a chat card: the user's (`mine`), or an agent's. A card joined to more agents is
/// a group: the user's goes to every agent or to those it names with `@Name`, and an agent's
/// reaches the user and the agents it names. `agent` wrote it; for the user's, the first it reached.
public struct ChatMessage: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public let chat: UUID
    public let agent: UUID
    public let mine: Bool
    public let text: String
    public var time: Date
    /// Files sent with it, as paths on the core's machine.
    public var files: [String]?
    /// The agents it reached; nil in messages from before groups.
    public var to: [UUID]?
    /// Short answers its agent offers the user, one tap each.
    public var suggestions: [String]?

    public init(id: UUID = UUID(), chat: UUID, agent: UUID, mine: Bool, text: String, time: Date = Date(), files: [String]? = nil,
                to: [UUID]? = nil, suggestions: [String]? = nil) {
        self.id = id
        self.chat = chat
        self.agent = agent
        self.mine = mine
        self.text = text
        self.time = time
        self.files = files
        self.to = to
        self.suggestions = suggestions
    }

    /// Whether it went to `agent`: the user's to it, or another agent's naming it.
    public func reached(_ agent: UUID) -> Bool {
        to?.contains(agent) ?? (mine && self.agent == agent)
    }

    /// The newest message of a chat (`messages`) with answers to offer; none once the user wrote after it.
    public static func suggesting(_ messages: [ChatMessage]) -> ChatMessage? {
        messages.reversed().prefix { !$0.mine }.first { $0.suggestions?.isEmpty == false }
    }

    /// Most an agent's message holds: the user reads it at a glance.
    public static let limit = 2000

    /// `messages` with `new` ones it lacks (by id), oldest first: how a board mirrors the core's.
    public static func merged(_ messages: [ChatMessage], _ new: [ChatMessage]) -> [ChatMessage] {
        var ids = Set(messages.map(\.id))
        var result = messages
        for message in new where ids.insert(message.id).inserted { result.append(message) }
        // Stable: equal times keep the order they came in.
        return result.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
    }

    /// Whether the agent hasn't answered the last message that reached it in this chat yet.
    public static func waiting(_ messages: [ChatMessage], chat: UUID, agent: UUID) -> Bool {
        messages.last { $0.chat == chat && ($0.reached(agent) || (!$0.mine && $0.agent == agent)) }?.reached(agent) == true
    }
}

/// An agent writing an answer in a chat, as the core tells: a message reached it there and it has
/// neither answered nor ended its turn since. The chat shows "typing…" for it.
public struct ChatTyping: Codable, Hashable, Sendable {
    public let chat: UUID
    public let agent: UUID

    public init(chat: UUID, agent: UUID) {
        self.chat = chat
        self.agent = agent
    }
}
