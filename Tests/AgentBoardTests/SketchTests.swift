import Foundation
import Orchestration
import Testing
@testable import AgentBoard

/// A filled box, hit inside and turned, and an arrow attached to it that stops at its edge.
@MainActor @Test func sketchRendererHitsAttachesAndDrawsOffscreen() {
    let box = SketchItem(worktree: "/w", kind: .rect, points: [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 50)], fill: "solid")
    let arrow = SketchItem(worktree: "/w", kind: .arrow, points: [CGPoint(x: 300, y: 25), CGPoint(x: 200, y: 25)], end: box.id)
    let frames: SketchRenderer.Frames = { $0 == box.id ? box.bounds : nil }
    #expect(SketchRenderer.hits(box, at: CGPoint(x: 50, y: 25), tolerance: 2, frames: frames))
    #expect(!SketchRenderer.hits(box, at: CGPoint(x: 150, y: 25), tolerance: 2, frames: frames))
    var turned = box
    turned.rotation = .pi / 2
    #expect(SketchRenderer.hits(turned, at: CGPoint(x: 50, y: 70), tolerance: 2, frames: frames))
    #expect(!SketchRenderer.hits(box, at: CGPoint(x: 50, y: 70), tolerance: 2, frames: frames))

    let (_, end) = SketchRenderer.ends(of: arrow, frames: frames)
    #expect(abs(end.x - 106) < 0.01 && abs(end.y - 25) < 0.01)

    let image = SketchRenderer.image(of: [box, arrow], frames: frames, scale: 1)
    #expect(image?.width == 316 && image?.height == 66)
}

/// Changes to a board's sketches undo and redo in order.
@MainActor @Test func sketchChangesUndoAndRedo() {
    let agents = AgentStore(database: FileManager.default.temporaryDirectory.appendingPathComponent("absketch-\(UUID().uuidString).sqlite"),
                            connect: { .failure(.noCore) })
    let item = SketchItem(worktree: "/w", kind: .rect, points: [.zero, CGPoint(x: 10, y: 10)], organization: agents.organizationID)
    let moved = item.moved(by: CGPoint(x: 5, y: 0))
    agents.commitSketches(in: "/w", before: [], after: [item])
    agents.commitSketches(in: "/w", before: [item], after: [moved])
    #expect(agents.sketches(in: "/w") == [moved])
    agents.undoSketch(in: "/w")
    #expect(agents.sketches(in: "/w") == [item])
    agents.undoSketch(in: "/w")
    #expect(agents.sketches(in: "/w").isEmpty)
    agents.redoSketch(in: "/w")
    #expect(agents.sketches(in: "/w") == [item])
}
