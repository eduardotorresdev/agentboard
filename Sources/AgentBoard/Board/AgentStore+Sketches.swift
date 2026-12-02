import Foundation
import Orchestration

/// The changes the user made to a board's sketches, to undo and redo.
struct SketchHistory {
    struct Step {
        let worktree: String
        /// The items the change touched as they were, and as it left them (removed ones missing).
        let before: [SketchItem]
        let after: [SketchItem]
    }

    var undo: [Step] = []
    var redo: [Step] = []
}

/// What the user drew on the boards. The core keeps it; the board shows it under the cards.
extension AgentStore {
    /// The board's items, bottom to top.
    func sketches(in worktree: String) -> [SketchItem] {
        sketches.filter { $0.worktree == worktree && $0.organizationID == organizationID }.sorted { $0.z < $1.z }
    }

    /// Saves a change: `before` is how the items it touched were when it began, `after` how they
    /// are now; an item in `before` missing from `after` is removed.
    func commitSketches(in worktree: String, before: [SketchItem], after: [SketchItem], undoable: Bool = true) {
        guard Set(before) != Set(after) else { return }
        apply(before: before, after: after)
        guard undoable else { return }
        sketchHistory.undo.append(SketchHistory.Step(worktree: worktree, before: before, after: after))
        if sketchHistory.undo.count > 200 { sketchHistory.undo.removeFirst() }
        sketchHistory.redo.removeAll { $0.worktree == worktree }
    }

    func undoSketch(in worktree: String) {
        guard let index = sketchHistory.undo.lastIndex(where: { $0.worktree == worktree }) else { return }
        let step = sketchHistory.undo.remove(at: index)
        apply(before: step.after, after: step.before)
        sketchHistory.redo.append(step)
    }

    func redoSketch(in worktree: String) {
        guard let index = sketchHistory.redo.lastIndex(where: { $0.worktree == worktree }) else { return }
        let step = sketchHistory.redo.remove(at: index)
        apply(before: step.before, after: step.after)
        sketchHistory.undo.append(step)
    }

    private func apply(before: [SketchItem], after: [SketchItem]) {
        let kept = Set(after.map(\.id))
        let removed = before.map(\.id).filter { !kept.contains($0) }
        if !removed.isEmpty {
            sketches.removeAll { removed.contains($0.id) }
            send(.removeSketches(removed))
        }
        let old = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for item in after where old[item.id] != item {
            if let index = sketches.firstIndex(where: { $0.id == item.id }) { sketches[index] = item } else { sketches.append(item) }
            send(.setSketch(item))
        }
    }
}
