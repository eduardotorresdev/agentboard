import AgentRuntime
import Connections
import Foundation

/// A board element the user can mention in a prompt. `type` is its `ElementKind.rawValue` and
/// `id` the one the board tools accept, so the agent can find it with `list_peers`.
public struct BoardMention: Hashable {
    public let name: String
    public let type: String
    public let id: UUID
    /// An agent's provider, for its mark in the picker; never serialized.
    public var provider: String?

    public init(name: String, type: String, id: UUID, provider: String? = nil) {
        (self.name, self.type, self.id, self.provider) = (name, type, id, provider)
    }

    /// `@[Name](type:id)`, on one line; brackets in the name would end it early, so they become
    /// parentheses.
    public var serialized: String {
        let safe = (BoardName.clean(name) ?? type).replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
        return "@[\(safe)](\(type):\(id.uuidString))"
    }

    /// The type as people read it; the raw `type` stays in the serialized mention.
    public var typeLabel: String {
        switch type {
        case "agent": L("Agent")
        case "runner": L("Runner")
        case "postit": L("Post-it")
        case "image": L("Image")
        case "video": L("Video")
        case "browser": L("Browser")
        case "simulator": L("Simulator")
        case "filetree": L("File tree")
        default: type.capitalized
        }
    }

    public static let attribute = NSAttributedString.Key("boardMention")

    /// The draft's plain text, with each mention token replaced by its serialized form; an agent of
    /// `named` goes as `@Name`, which is how a chat tells whom a message is for.
    public static func serialize(_ draft: NSAttributedString, naming named: [UUID] = []) -> String {
        var text = ""
        draft.enumerateAttributes(in: NSRange(location: 0, length: draft.length)) { attributes, range, _ in
            // The `@@` chip only marks the picker's mode: nothing of it is sent or kept.
            guard attributes[ComposerTextView.chip] == nil else { return }
            guard let mention = attributes[attribute] as? BoardMention else { return text += draft.attributedSubstring(from: range).string }
            text += named.contains(mention.id) ? "@" + mention.name : mention.serialized
        }
        return text
    }

    /// The elements the draft mentions, in order.
    public static func mentions(in draft: NSAttributedString) -> [BoardMention] {
        var found: [BoardMention] = []
        draft.enumerateAttribute(attribute, in: NSRange(location: 0, length: draft.length)) { value, _, _ in
            if let mention = value as? BoardMention, !found.contains(mention) { found.append(mention) }
        }
        return found
    }

    /// `serialize` read back: the text, with a mention wherever `@[Name](type:id)` stood.
    public static func parse(_ text: String) -> [Either] {
        var parts: [Either] = []
        var rest = Substring(text)
        while let match = rest.firstMatch(of: pattern) {
            if match.range.lowerBound > rest.startIndex { parts.append(.text(String(rest[..<match.range.lowerBound]))) }
            if let id = UUID(uuidString: String(match.output.3)) {
                parts.append(.mention(BoardMention(name: String(match.output.1), type: String(match.output.2), id: id)))
            } else {
                parts.append(.text(String(rest[match.range])))
            }
            rest = rest[match.range.upperBound...]
        }
        if !rest.isEmpty { parts.append(.text(String(rest))) }
        return parts
    }

    /// A sent text as people read it, `@Name` for each mention, and what it mentions.
    public static func shown(_ text: String) -> (text: String, mentions: [BoardMention]) {
        var shown = "", mentions: [BoardMention] = []
        for part in parse(text) {
            switch part {
            case .text(let text): shown += text
            case .mention(let mention):
                shown += "@" + mention.name
                mentions.append(mention)
            }
        }
        return (shown, mentions)
    }

    public enum Either: Equatable {
        case text(String)
        case mention(BoardMention)
    }

    nonisolated(unsafe) private static let pattern = #/@\[([^\]\n]*)\]\(([a-z]+):([0-9A-Fa-f-]{36})\)/#
}

/// What the text before the cursor asks the picker for: a `/command` that starts the draft, or
/// a word starting with `@@` (a worktree) or `@` (a board element), with where it starts.
public enum PickerQuery: Equatable {
    case command(String)
    case mention(at: Int, String)
    case place(at: Int, String)

    public static func parse(_ before: String) -> PickerQuery? {
        if before.hasPrefix("/"), !before.contains(where: \.isWhitespace) { return .command(before.dropFirst().lowercased()) }
        guard let at = before.range(of: "@", options: .backwards),
              !before[at.upperBound...].contains(where: \.isWhitespace) else { return nil }
        let query = before[at.upperBound...].lowercased()
        let startsWord = { (i: String.Index) in i == before.startIndex || before[before.index(before: i)].isWhitespace }
        let offset = { (i: String.Index) in before.utf16.distance(from: before.startIndex, to: i) }
        if startsWord(at.lowerBound) { return .mention(at: offset(at.lowerBound), query) }
        let first = before.index(before: at.lowerBound)
        return before[first] == "@" && startsWord(first) ? .place(at: offset(first), query) : nil
    }
}

/// An agent of another worktree, offered after `@@`.
public struct RemoteAgent: Hashable {
    /// Nil in a loose workspace, which no project holds.
    public let project: String?
    public let worktree: String
    public let isBoard: Bool
    public let agent: BoardMention
    /// The host it runs on, when not the composer's.
    public var host: String? = nil
    /// Its worktree's folder, and the host that is on (nil: this Mac), to group it by place.
    public var path = ""
    public var hostID: UUID? = nil

    public init(project: String?, worktree: String, isBoard: Bool, agent: BoardMention, host: String? = nil, path: String = "", hostID: UUID? = nil) {
        (self.project, self.worktree, self.isBoard, self.agent) = (project, worktree, isBoard, agent)
        (self.host, self.path, self.hostID) = (host, path, hostID)
    }

    /// Compact, for its token: Project › Worktree › Agent.
    public var shown: String { [project, worktree, agent.name].compactMap(\.self).joined(separator: " › ") }

    /// Every word of `query` is in one of the three names, in any order.
    public func matches(_ query: String) -> Bool {
        let names = [project ?? "", worktree, agent.name, host ?? ""].joined(separator: " ").lowercased()
        return query.lowercased().split(whereSeparator: \.isWhitespace).allSatisfy { names.contains($0) }
    }
}

/// A place of the composer's project in the `@@` list: its board or a workspace, by folder.
public struct RemoteGroup: Equatable {
    public var title: String
    public var path: String
    /// Nil: this Mac.
    public var host: UUID?

    public init(title: String, path: String, host: UUID? = nil) { (self.title, self.path, self.host) = (title, path, host) }

    /// The agent works here, or in a worktree made inside this folder.
    public func holds(_ agent: RemoteAgent) -> Bool {
        agent.hostID == host && (agent.path == path || agent.path.hasPrefix(path + "/"))
    }
}

extension RemoteAgent {
    /// `agents`, in their order, as the `@@` list shows them: first `project`'s, under a header
    /// per place (`places` in order, then each other worktree of the project by its title), then
    /// everyone else under "Other projects". A place without agents is left out.
    public static func grouped(_ agents: [RemoteAgent], places: [RemoteGroup], project: String) -> [PickerItem] {
        var groups = places.map { (place: $0, agents: [RemoteAgent]()) }
        var rest: [RemoteAgent] = []
        for agent in agents {
            if let index = groups.firstIndex(where: { $0.place.holds(agent) }) {
                groups[index].agents.append(agent)
            } else if agent.project == project, !agent.isBoard {
                // A worktree of the project that isn't a workspace (an agent made it): a group of its own.
                groups.append((RemoteGroup(title: agent.worktree, path: agent.path, host: agent.hostID), [agent]))
            } else {
                rest.append(agent)
            }
        }
        var items: [PickerItem] = []
        for group in groups where !group.agents.isEmpty {
            items.append(.header([group.place.title, group.agents[0].host].compactMap(\.self).joined(separator: " · ")))
            // A worktree inside the workspace names itself on its row.
            items += group.agents.map { .member($0, detail: $0.path == group.place.path ? "" : $0.worktree) }
        }
        if !items.isEmpty, !rest.isEmpty { items.append(.header(L("Other projects"))) }
        return items + rest.map(PickerItem.remote)
    }
}

/// A row of the composer's picker: a board element after `@`, the agent's command after `/`, or
/// another worktree's agent after `@@`: of the composer's project under its place's header, else
/// with its project and worktree.
public enum PickerItem: Hashable {
    case mention(BoardMention)
    case command(AgentCommand)
    case remote(RemoteAgent)
    case member(RemoteAgent, detail: String)
    /// Names the rows below it; never picked.
    case header(String)

    public var isHeader: Bool { if case .header = self { true } else { false } }

    public var title: String {
        switch self {
        case .mention(let mention): BoardName.clean(mention.name) ?? mention.type
        case .command(let command): "/" + command.name
        case .remote(let remote): remote.shown
        case .member(let remote, _): BoardName.clean(remote.agent.name) ?? remote.agent.name
        case .header(let title): title
        }
    }

    public var detail: String {
        switch self {
        case .mention(let mention): mention.typeLabel
        case .command(let command): command.summary
        case .member(_, let detail): detail
        case .remote, .header: ""
        }
    }

    /// The program whose mark it shows, for an agent; nil inside when it isn't known.
    public var agentProvider: String?? {
        switch self {
        case .mention(let mention): mention.type == "agent" ? .some(mention.provider) : nil
        case .remote(let remote), .member(let remote, _): .some(remote.agent.provider)
        case .command, .header: nil
        }
    }

    /// The symbol it shows when it isn't an agent: the board's cards' own; commands by where they come from.
    public var symbol: String {
        switch self {
        case .mention(let mention): Self.elementSymbols[mention.type] ?? "square.dashed"
        case .command(let command):
            switch command.kind {
            case .builtin: "command"
            case .skill: "sparkles"
            case .command: "doc.text"
            }
        case .remote, .member, .header: "square.dashed"
        }
    }

    private static let elementSymbols = ["runner": "play.rectangle", "postit": "note.text", "image": "photo", "video": "film",
                                         "browser": "globe", "simulator": "iphone", "filetree": "folder"]
}

