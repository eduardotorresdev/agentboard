import Connections
import Foundation

/// What the user changes on the board's elements, as the Mac's board sends it: moving, naming,
/// removing, the Orchestrator toggle, and lines. Shown at once; the core tells the other boards.
extension HostLink {
    /// Where the user let go of a lifted card, post-it, picture or file tree.
    func place(_ id: UUID, at frame: CGRect) {
        if var note = postIts.first(where: { $0.id == id }) {
            note.frame = frame
            shown(BoardSay.updatePostIt(note), as: "postItUpdated")
        } else if var item = media.first(where: { $0.id == id }) {
            item.frame = frame
            shown(BoardSay.updateImage(item), as: "imageUpdated")
        } else if var tree = fileTrees.first(where: { $0.id == id }) {
            tree.frame = frame
            shown(BoardSay.updateFileTree(tree), as: "fileTreeUpdated")
        } else if var chat = chats.first(where: { $0.id == id }) {
            chat.frame = frame
            shown(BoardSay.updateChat(chat), as: "chatUpdated")
        } else {
            move(id, to: frame)
        }
    }

    /// An empty name keeps the old one, as the core does.
    func rename(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if var note = postIts.first(where: { $0.id == id }) {
            note.name = name
            shown(BoardSay.updatePostIt(note), as: "postItUpdated")
        } else if var item = media.first(where: { $0.id == id }) {
            item.name = name
            shown(BoardSay.updateImage(item), as: "imageUpdated")
        } else if var tree = fileTrees.first(where: { $0.id == id }) {
            tree.name = name
            shown(BoardSay.updateFileTree(tree), as: "fileTreeUpdated")
        } else if var chat = chats.first(where: { $0.id == id }) {
            chat.name = name
            shown(BoardSay.updateChat(chat), as: "chatUpdated")
        } else {
            changeCard(id) { $0["name"] = name }
        }
    }

    /// The agents connected to it report their finished turns to it instead of to Needs you.
    func setOrchestrator(_ id: UUID, _ on: Bool) { changeCard(id) { $0["orchestrates"] = on } }

    /// Takes a post-it, a picture or a file tree off the board (the core deletes a picture's file).
    func remove(_ id: UUID) {
        if postIts.contains(where: { $0.id == id }) {
            shown(BoardSay.removePostIt(id), as: "postItRemoved")
        } else if media.contains(where: { $0.id == id }) {
            ImageMarks.forget(id)
            imageMarks[id] = nil
            slideMarks = slideMarks.filter { !$0.key.hasPrefix(id.uuidString) }
            shown(BoardSay.removeImage(id), as: "imageRemoved")
        } else if fileTrees.contains(where: { $0.id == id }) {
            shown(BoardSay.removeFileTree(id), as: "fileTreeRemoved")
        } else if chats.contains(where: { $0.id == id }) {
            shown(BoardSay.removeChat(id), as: "chatRemoved")
        }
    }

    /// Saves a change to the board's drawings: `before` is how the items it touched were, `after` how they are
    /// now; one in `before` missing from `after` is removed. Shown at once, as the core doesn't echo it here.
    func commitSketches(before: [SketchItem], after: [SketchItem]) {
        let kept = Set(after.map(\.id))
        let removed = before.map(\.id).filter { !kept.contains($0) }
        if !removed.isEmpty { shown(BoardSay.removeSketches(removed), as: "sketchesRemoved") }
        let old = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for item in after where old[item.id] != item { shown(BoardSay.setSketch(item), as: "sketch") }
    }

    /// The core answers every board, this one too, with the lines it keeps (none across organizations).
    func drawLine(from a: UUID, to b: UUID) {
        guard a != b, !lines.contains(where: { $0.joins(a, b) }) else { return }
        send(BoardSay.connect(Line(id: UUID(), a: a, b: b)))
    }

    func removeLine(_ id: UUID) { send(BoardSay.disconnect(id)) }

    /// Puts `tie` where it says, holding exactly `held` (none: it goes). Shown at once; the core
    /// answers with the order each line passes its ties in. `place` is where an element is.
    func setTie(_ tie: CableTie, lines held: Set<UUID>, place: (UUID) -> CGPoint?) {
        send(BoardSay.setTie(tie, lines: Array(held)))
        var lines = lines
        lines.setTie(tie, lines: held, place: place)
        if let echoed = try? JSONEncoder().encode(["connections": ["_0": lines]]) { serviced(echoed) }
    }

    private func changeCard(_ id: UUID, _ change: (inout [String: Any]) -> Void) {
        guard var raw = rawCard(id) else { return }
        change(&raw)
        shown(BoardSay.updateCard(raw), as: "cardUpdated")
    }

    /// shortcut: reads HostLink's private `rawCards` by reflection, as this file can't see it;
    /// read it directly once HostLink exposes it (`private(set)`).
    func rawCard(_ id: UUID) -> [String: Any]? {
        let stored = Mirror(reflecting: self).children.first { $0.label == "_rawCards" || $0.label == "rawCards" }?.value
        return (stored as? [UUID: [String: Any]])?[id]
    }

    /// Sends a request and applies it here as the core's event: the core doesn't echo it to the sender.
    private func shown(_ request: Data, as event: String) {
        send(request)
        guard let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any], let body = object.values.first,
              let echoed = try? JSONSerialization.data(withJSONObject: [event: body]) else { return }
        serviced(echoed)
    }
}
