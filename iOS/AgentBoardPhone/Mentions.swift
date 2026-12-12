import Connections
import Foundation
import SwiftUI

/// A board element the user can mention in a prompt, as the Mac's `BoardMention`
/// (Sources/AgentBoard/Agents/AgentComposer.swift): `type` is its `ElementKind` text and `id` the
/// one the board tools accept.
struct BoardMention: Hashable {
    let name: String
    let type: String
    let id: UUID

    /// `@[Name](type:id)`, on one line; brackets in the name would end it early, so they become
    /// parentheses.
    var serialized: String {
        let safe = shownName.replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
        return "@[\(safe)](\(type):\(id.uuidString))"
    }

    /// What the field shows for it, as the Mac's token reads.
    var shown: String { "@" + shownName }

    var shownName: String { BoardName.clean(name) ?? type }

    /// The type as people read it.
    var typeLabel: String {
        switch type {
        case "agent": "Agent"
        case "runner": "Runner"
        case "postit": "Post-it"
        case "image": "Image"
        case "video": "Video"
        case "browser": "Browser"
        case "simulator": "Simulator"
        case "filetree": "File tree"
        default: type.capitalized
        }
    }

    var symbol: String {
        ["agent": "sparkles", "runner": "play.rectangle", "postit": "note.text", "image": "photo", "video": "film",
         "browser": "globe", "simulator": "iphone", "filetree": "folder"][type] ?? "square.dashed"
    }

    nonisolated(unsafe) static let pattern = #/@\[([^\]\n]*)\]\(([a-z]+):([0-9A-Fa-f-]{36})\)/#
}

/// An agent's unsent composer text: what the field shows (`@Name` for each mention) and the
/// mentions picked, turned back into `@[Name](type:id)` when it is sent.
struct ComposerDraft: Equatable {
    var text = ""
    var mentions: [BoardMention] = []

    /// A sent prompt read back (`BoardMention.parse` on the Mac): its tokens become mentions.
    init(text: String = "", mentions: [BoardMention] = []) { (self.text, self.mentions) = (text, mentions) }

    init(serialized: String) {
        var rest = Substring(serialized)
        while let match = rest.firstMatch(of: BoardMention.pattern) {
            text += rest[..<match.range.lowerBound]
            if let id = UUID(uuidString: String(match.output.3)) {
                let mention = BoardMention(name: String(match.output.1), type: String(match.output.2), id: id)
                mentions.append(mention)
                text += mention.shown
            } else {
                text += rest[match.range]
            }
            rest = rest[match.range.upperBound...]
        }
        text += rest
    }

    /// What the Mac would send: each picked mention still in the text as its token. Longest
    /// first, so `@Claude` never takes the start of `@Claude 2`.
    var serialized: String {
        var out = text
        for mention in Set(mentions).sorted(by: { $0.shown.count > $1.shown.count }) {
            out = out.replacingOccurrences(of: mention.shown, with: mention.serialized)
        }
        return out
    }

    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The `@word` being typed before `cursor` (the Mac's `PickerQuery.mention`): where its `@`
    /// sits and the word, lowercased. `@@` (other worktrees) and an `@` inside a word ask nothing.
    func query(before cursor: String.Index) -> (at: String.Index, word: String)? {
        let before = text[..<min(cursor, text.endIndex)]
        guard let at = before.range(of: "@", options: .backwards),
              !before[at.upperBound...].contains(where: \.isWhitespace),
              at.lowerBound == before.startIndex || before[before.index(before: at.lowerBound)].isWhitespace else { return nil }
        return (at.lowerBound, before[at.upperBound...].lowercased())
    }

    /// Replaces the `@word` before `cursor` with the mention and a space; the cursor after it.
    mutating func pick(_ mention: BoardMention, before cursor: String.Index) -> String.Index? {
        guard let (at, _) = query(before: cursor) else { return nil }
        let inserted = mention.shown + " "
        let offset = text.distance(from: text.startIndex, to: at) + inserted.count
        text.replaceSubrange(at..<min(cursor, text.endIndex), with: inserted)
        mentions.append(mention)
        return text.index(text.startIndex, offsetBy: offset)
    }

    /// A prompt the core gave back, in front of whatever the user wrote since (`ComposerDrafts.restore`).
    mutating func restore(_ returned: String) {
        let back = ComposerDraft(serialized: returned)
        text = text.isEmpty ? back.text : back.text + " " + text
        mentions = back.mentions + mentions
    }

    /// The elements whose name has `word` in it, as the Mac's picker filters.
    static func matches(_ word: String, in elements: [BoardMention]) -> [BoardMention] {
        elements.filter { word.isEmpty || $0.name.lowercased().contains(word) }
    }
}

/// The `@` list over the composer: each element with its type; the top row, which Return picks,
/// selected.
struct MentionList: View {
    let matches: [BoardMention]
    /// Where each agent of another worktree is (`@@`), said in place of its type.
    var places: [UUID: String] = [:]
    let pick: (BoardMention) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 4) {
                ForEach(Array(matches.enumerated()), id: \.element) { index, mention in
                    Button { pick(mention) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: mention.symbol).font(Theme.Font.label).foregroundStyle(Theme.inkMuted).frame(width: 20)
                            Text(mention.shownName).font(Theme.Font.body).foregroundStyle(Theme.ink).lineLimit(1)
                            Spacer(minLength: 8)
                            Text(places[mention.id] ?? mention.typeLabel).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).lineLimit(1)
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(index == 0 ? Theme.accentSoft : Theme.surfaceDeep,
                                    in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Mentions it in the prompt.")
                }
            }
            .padding(6)
        }
        .scrollBounceBehavior(.basedOnSize)
        // Rows of 44 with 4 between, in 6 of padding; four at most before it scrolls.
        .frame(height: CGFloat(min(matches.count, 4)) * 48 + 8)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

/// `@@`: agents of other worktrees, as the Mac composer's `RemoteAgent`. Mentioning one sends the
/// draft to it instead of to this agent.
extension ComposerDraft {
    /// The `@@query` being typed before `cursor`: where `@@` sits and the query (spaces too, up to
    /// the line's end), lowercased.
    func remoteQuery(before cursor: String.Index) -> (at: String.Index, word: String)? {
        let before = text[..<min(cursor, text.endIndex)]
        guard let at = before.range(of: "@@", options: .backwards),
              at.lowerBound == before.startIndex || before[before.index(before: at.lowerBound)].isWhitespace,
              !before[at.upperBound...].contains(where: \.isNewline) else { return nil }
        return (at.lowerBound, before[at.upperBound...].lowercased())
    }

    /// Replaces the `@@query` before `cursor` with the agent's mention and a space; the cursor after it.
    mutating func pickRemote(_ mention: BoardMention, before cursor: String.Index) -> String.Index? {
        guard let (at, _) = remoteQuery(before: cursor) else { return nil }
        let inserted = mention.shown + " "
        let offset = text.distance(from: text.startIndex, to: at) + inserted.count
        text.replaceSubrange(at..<min(cursor, text.endIndex), with: inserted)
        mentions.append(mention)
        return text.index(text.startIndex, offsetBy: offset)
    }

    /// The agents still mentioned in the text that `isElsewhere` says live in another worktree.
    func remoteTargets(_ isElsewhere: (UUID) -> Bool) -> [UUID] {
        var seen = Set<UUID>()
        return mentions.filter { $0.type == "agent" && text.contains($0.shown) && isElsewhere($0.id) && seen.insert($0.id).inserted }.map(\.id)
    }

    /// A path as a shell reads it, then a space, as the Mac's `AgentStore.typed` puts attachments in.
    static func typed(_ path: String) -> String {
        path.unicodeScalars.map { " \\'\"()[]{}&;|<>$`!*?#~".unicodeScalars.contains($0) ? "\\" + String($0) : String($0) }.joined() + " "
    }

    /// Agents of other worktrees whose name or place has `word` in it.
    static func remoteMatches(_ word: String, in agents: [(mention: BoardMention, place: String)]) -> [(mention: BoardMention, place: String)] {
        agents.filter { word.isEmpty || $0.mention.name.lowercased().contains(word) || $0.place.lowercased().contains(word) }
    }
}
