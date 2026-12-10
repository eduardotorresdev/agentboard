import Foundation

/// A chat card has a file tree card's shape: a named frame in a worktree. The core keeps it and
/// its messages, so `chat_send` works with no board open and every board shows the same.
public typealias ChatRecord = FileTreeRecord

/// One message in a chat card: the user's to an agent (`mine`), or the agent's answer.
public struct ChatMessage: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public let chat: UUID
    public let agent: UUID
    public let mine: Bool
    public let text: String
    public var time: Date

    public init(id: UUID = UUID(), chat: UUID, agent: UUID, mine: Bool, text: String, time: Date = Date()) {
        self.id = id
        self.chat = chat
        self.agent = agent
        self.mine = mine
        self.text = text
        self.time = time
    }

    /// Most an agent's message holds: the user reads it at a glance.
    public static let limit = 2000

    /// The prompt an agent gets for the user's message.
    public static func prompt(_ text: String, chat name: String) -> String {
        "Message from chat “\(name)” (answer with chat_send):\n\n\(text)"
    }

    /// `messages` with `new` ones it lacks (by id), oldest first: how a board mirrors the core's.
    public static func merged(_ messages: [ChatMessage], _ new: [ChatMessage]) -> [ChatMessage] {
        var ids = Set(messages.map(\.id))
        var result = messages
        for message in new where ids.insert(message.id).inserted { result.append(message) }
        // Stable: equal times keep the order they came in.
        return result.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
    }

    /// Whether the agent hasn't answered the user's last message in this chat yet.
    public static func waiting(_ messages: [ChatMessage], chat: UUID, agent: UUID) -> Bool {
        messages.last { $0.chat == chat && $0.agent == agent }?.mine == true
    }
}

/// A reply carries the message it answers as a markdown quote ahead of the text, so the agent
/// reads it too; the bubble shows it apart. The phone has the same (iOS/AgentBoardPhone/ChatPage.swift).
public enum ChatQuote {
    public static func compose(_ text: String, quoting quoted: String) -> String {
        let short = quoted.count > 300 ? String(quoted.prefix(300)) + "…" : quoted
        return short.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n") + "\n\n" + text
    }

    /// The leading quote, if any, and the rest.
    public static func split(_ text: String) -> (quote: String?, body: String) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let quoted = lines.prefix { $0.hasPrefix(">") }
        guard !quoted.isEmpty, quoted.count < lines.count else { return (nil, text) }
        let quote = quoted.map { line in line.dropFirst().drop(while: { $0 == " " }) }.joined(separator: "\n")
        let body = lines.dropFirst(quoted.count).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (quote, body)
    }
}
