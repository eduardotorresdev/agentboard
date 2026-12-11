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

    public init(id: UUID = UUID(), chat: UUID, agent: UUID, mine: Bool, text: String, time: Date = Date(), files: [String]? = nil,
                to: [UUID]? = nil) {
        self.id = id
        self.chat = chat
        self.agent = agent
        self.mine = mine
        self.text = text
        self.time = time
        self.files = files
        self.to = to
    }

    /// Whether it went to `agent`: the user's to it, or another agent's naming it.
    public func reached(_ agent: UUID) -> Bool {
        to?.contains(agent) ?? (mine && self.agent == agent)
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

/// Naming an agent in a group chat: `@` and the start of its name offers the names that fit; one
/// picked completes it. The phone has the same (iOS/AgentBoardPhone/ChatPage.swift).
public enum ChatMention {
    /// What follows the `@` the user is typing at the end of `draft`, if any.
    public static func query(in draft: String) -> String? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        let typed = draft[draft.index(after: at)...]
        guard at == draft.startIndex || draft[draft.index(before: at)].isWhitespace,
              !typed.contains("\n"), typed.count <= 40 else { return nil }
        return String(typed)
    }

    /// The names that fit what is typed after the `@`.
    public static func matches(_ query: String, in names: [String]) -> [String] {
        names.filter { $0.lowercased().hasPrefix(query.lowercased()) && $0.count > query.count }
    }

    /// The name `text` ends with as a whole `@Name` (case ignored), the longest that fits: typing a
    /// space after it makes it a tag. Its range covers the `@`.
    public static func finished(_ text: String, names: [String]) -> (range: Range<String.Index>, name: String)? {
        for name in names.sorted(by: { $0.count > $1.count }) where !name.isEmpty {
            let needle = "@" + name
            guard text.count >= needle.count else { continue }
            let start = text.index(text.endIndex, offsetBy: -needle.count)
            guard text[start...].caseInsensitiveCompare(needle) == .orderedSame,
                  start == text.startIndex || text[text.index(before: start)].isWhitespace else { continue }
            return (start..<text.endIndex, name)
        }
        return nil
    }

    /// `text` cut where it names an agent with `@Name` (case ignored, a whole word, the longest name
    /// first): the plain pieces with nil, each mention with the agent's name as written in `names`.
    public static func segments(_ text: String, names: [String]) -> [(text: String, name: String?)] {
        let sorted = names.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        var parts: [(text: String, name: String?)] = []
        var plain = "", index = text.startIndex
        while index < text.endIndex {
            let atWordStart = index == text.startIndex || !text[text.index(before: index)].isLetter && !text[text.index(before: index)].isNumber
            if text[index] == "@", atWordStart, let name = sorted.first(where: { name in
                guard let end = text.index(index, offsetBy: name.count + 1, limitedBy: text.endIndex) else { return false }
                let next = end < text.endIndex ? text[end] : nil
                return text[text.index(after: index)..<end].caseInsensitiveCompare(name) == .orderedSame
                    && next.map { !$0.isLetter && !$0.isNumber } ?? true
            }) {
                if !plain.isEmpty { parts.append((plain, nil)) }
                plain = ""
                parts.append((String(text[index..<text.index(index, offsetBy: name.count + 1)]), name))
                index = text.index(index, offsetBy: name.count + 1)
            } else {
                plain.append(text[index])
                index = text.index(after: index)
            }
        }
        if !plain.isEmpty { parts.append((plain, nil)) }
        return parts
    }

    /// `draft` with the `@` being typed completed to `name`.
    public static func complete(_ draft: String, with name: String) -> String {
        guard let at = draft.lastIndex(of: "@") else { return draft }
        return String(draft[..<at]) + "@" + name + " "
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
