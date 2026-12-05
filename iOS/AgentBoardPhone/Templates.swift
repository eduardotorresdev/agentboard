import Connections
import Foundation

/// A memorized canvas, as the Mac's `CanvasTemplate` (Sources/AgentBoard/Board/CanvasTemplate.swift)
/// keeps it in its database per project: cards, where they sit, and the lines between them.
struct CanvasTemplate: Identifiable, Decodable, Hashable {
    struct Card: Decodable, Hashable {
        var kind: String
        var name: String
        var frame: CGRect
        var provider: String?
        var command: String?
        var text: String?

        /// A runner's folder as the Mac's template keeps it: empty is the worktree, a relative path is inside it.
        static func resolve(_ directory: String, in worktree: String) -> String {
            if directory.isEmpty { return worktree }
            return directory.hasPrefix("/") ? directory : worktree + "/" + directory
        }
    }
    struct Line: Decodable, Hashable {
        var a: Int
        var b: Int
        var aSide: Side?
        var bSide: Side?
    }
    var id: UUID
    var name: String?
    var cards: [Card]
    var lines: [Line]

    var title: String { name ?? "Untitled template" }

    /// The kinds the phone lays out itself: agents, runners and post-its.
    // shortcut: browsers, simulators, file trees and chats are left out; add them when the core can add every element.
    static let kinds: Set<String> = ["agent", "runner", "postIt"]

    /// One line on what it holds.
    var summary: String {
        let agents = cards.count { $0.kind == "agent" }, runners = cards.count { $0.kind == "runner" }, notes = cards.count { $0.kind == "postIt" }
        return [agents > 0 ? "\(agents) agent\(agents == 1 ? "" : "s")" : nil,
                runners > 0 ? "\(runners) runner\(runners == 1 ? "" : "s")" : nil,
                notes > 0 ? "\(notes) post-it\(notes == 1 ? "" : "s")" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    /// Reads one JSON per line, newest first; a template that doesn't decode is skipped.
    static func parse(_ output: String) -> [CanvasTemplate] {
        output.split(separator: "\n").compactMap { try? JSONDecoder().decode(CanvasTemplate.self, from: Data($0.utf8)) }
    }

    /// The project's templates on the host's board, newest first.
    @MainActor static func list(project: String, on link: HostLink) async -> [CanvasTemplate] {
        let script = #"""
        f=$(agentboard data-folder 2>/dev/null) || exit 3; command -v sqlite3 >/dev/null || exit 3
        q=$(printf %s "$1" | sed "s/'/''/g")
        sqlite3 -readonly "${f%/}/agentboard.sqlite" "SELECT data FROM templates WHERE project = '$q' ORDER BY rowid DESC" 2>/dev/null
        """#
        guard let ran = await link.run("sh", ["-c", script, "sh", project]), ran.status == 0 else { return [] }
        return parse(String(decoding: ran.output, as: UTF8.self))
    }

    /// Lays its cards and lines out on `worktree`'s board, right of what is there, as new cards
    /// (the Mac's apply replaces the canvas; the phone only adds).
    @MainActor func apply(to worktree: String, organization: UUID?, on link: HostLink) {
        let existing = link.cards(in: worktree).map(\.frame) + link.postIts.filter { $0.worktree == worktree }.map(\.frame)
            + link.media.filter { $0.worktree == worktree }.map(\.frame) + link.elements.filter { $0.worktree == worktree }.map(\.frame)
        let shift = (existing.map(\.maxX).max().map { $0 + 80 } ?? 0) - (cards.map(\.frame.minX).min() ?? 0)
        let org = organization?.uuidString
        let ids = cards.map { card -> UUID? in
            guard Self.kinds.contains(card.kind) else { return nil }
            let id = UUID(), frame = card.frame.offsetBy(dx: shift, dy: 0)
            switch card.kind {
            case "postIt":
                link.send(BoardSay.addPostIt(id, worktree: worktree, name: card.name, frame: frame, text: card.text ?? "", organization: org))
            case "runner":
                link.send(BoardSay.addCard(id, worktree: worktree, providerID: "runner", name: card.name, frame: frame, command: card.command ?? "", organization: org))
            default:
                link.send(BoardSay.addCard(id, worktree: worktree, providerID: card.provider ?? "claude", name: card.name, frame: frame, organization: org))
            }
            return id
        }
        for line in lines where ids.indices.contains(line.a) && ids.indices.contains(line.b) {
            guard let a = ids[line.a], let b = ids[line.b] else { continue }
            link.send(BoardSay.connect(AgentBoardPhone.Line(id: UUID(), a: a, b: b, aSide: line.aSide, bSide: line.bSide)))
        }
    }
}
