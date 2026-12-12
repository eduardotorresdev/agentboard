import AgentRuntime
import XCTest
@testable import AgentBoardPhone

/// Drawing on the board: the geometry under the tools, what a touch does with each, and the requests it sends.
@MainActor final class SketchDrawingTests: XCTestCase {
    private func item(_ kind: SketchItem.Kind, _ points: [CGPoint], id: UUID = UUID(), width: Double = 3, fill: String? = nil) -> SketchItem {
        SketchItem(id: id, worktree: "/w", kind: kind, points: points, color: "ink", width: width, text: "", z: 0, fill: fill)
    }

    private func context(_ items: [SketchItem] = [], elements: [(id: UUID, frame: CGRect)] = [], zoom: CGFloat = 1) -> SketchContext {
        SketchContext(items: items, frames: { id in elements.first { $0.id == id }?.frame }, elements: elements, zoom: zoom)
    }

    private func session(_ tool: SketchTool) -> (SketchSession, Box) {
        let box = Box()
        let session = SketchSession()
        session.tool = tool
        session.worktree = "/w"
        session.commit = { box.commits.append(($0, $1)) }
        session.askText = { box.asked.append($0) }
        return (session, box)
    }

    private final class Box {
        var commits: [(before: [SketchItem], after: [SketchItem])] = []
        var asked: [SketchItem] = []
    }

    // MARK: Geometry

    func testSimplifyingAPenStrokeKeepsItsBends() {
        let line = (0...100).map { CGPoint(x: Double($0), y: 0.1 * sin(Double($0))) }
        XCTAssertEqual(SketchGeometry.simplified(line, epsilon: 0.5).count, 2, "a straight run is its two ends")
        let corner = (0...10).map { CGPoint(x: Double($0), y: 0) } + (1...10).map { CGPoint(x: 10, y: Double($0)) }
        XCTAssertEqual(SketchGeometry.simplified(corner, epsilon: 0.5), [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 10, y: 10)])
        XCTAssertEqual(SketchGeometry.simplified([CGPoint(x: 1, y: 1)], epsilon: 1), [CGPoint(x: 1, y: 1)])
        XCTAssertEqual(SketchGeometry.simplified(line, epsilon: 0.5).first, line.first)
        XCTAssertEqual(SketchGeometry.simplified(line, epsilon: 0.5).last, line.last)
    }

    func testEveryKindIsHitWhereItIsDrawn() {
        let frames: SketchRenderer.Frames = { _ in nil }
        let pen = item(.pen, [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0)])
        XCTAssertTrue(SketchRenderer.hits(pen, at: CGPoint(x: 50, y: 2), tolerance: 4, frames: frames))
        XCTAssertFalse(SketchRenderer.hits(pen, at: CGPoint(x: 50, y: 30), tolerance: 4, frames: frames))
        let rect = item(.rect, [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 100)])
        XCTAssertTrue(SketchRenderer.hits(rect, at: CGPoint(x: 0, y: 50), tolerance: 4, frames: frames), "its outline")
        XCTAssertFalse(SketchRenderer.hits(rect, at: CGPoint(x: 50, y: 50), tolerance: 4, frames: frames), "not its empty inside")
        XCTAssertTrue(SketchRenderer.hits(item(.rect, rect.points, fill: "semi"), at: CGPoint(x: 50, y: 50), tolerance: 4, frames: frames), "a filled one anywhere")
        let ellipse = item(.ellipse, [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 100)])
        XCTAssertTrue(SketchRenderer.hits(ellipse, at: CGPoint(x: 50, y: 0), tolerance: 4, frames: frames))
        XCTAssertFalse(SketchRenderer.hits(ellipse, at: CGPoint(x: 2, y: 2), tolerance: 1, frames: frames), "the corner is outside the ellipse")
        let arrow = item(.arrow, [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 100)])
        XCTAssertTrue(SketchRenderer.hits(arrow, at: CGPoint(x: 50, y: 52), tolerance: 4, frames: frames))
        var text = item(.text, [CGPoint(x: 10, y: 10)])
        text.text = "Hello"
        XCTAssertTrue(SketchRenderer.hits(text, at: CGPoint(x: 14, y: 14), tolerance: 4, frames: frames))
        XCTAssertFalse(SketchRenderer.hits(text, at: CGPoint(x: 400, y: 400), tolerance: 4, frames: frames))
    }

    func testFramesAndBounds() {
        let rect = item(.rect, [CGPoint(x: 100, y: 80), CGPoint(x: 0, y: 0)])
        XCTAssertEqual(SketchRenderer.frame(of: rect) { _ in nil }, CGRect(x: 0, y: 0, width: 100, height: 80), "corners in any order")
        XCTAssertEqual(SketchRenderer.bounding([CGPoint(x: 1, y: 5), CGPoint(x: -3, y: 2)]), CGRect(x: -3, y: 2, width: 4, height: 3))
        XCTAssertTrue(SketchRenderer.bounding([]).isNull)
    }

    func testMovingByADelta() {
        let moved = item(.pen, [CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4)]).moved(by: CGPoint(x: 10, y: -2))
        XCTAssertEqual(moved.points, [CGPoint(x: 11, y: 0), CGPoint(x: 13, y: 2)])
    }

    func testAnArrowEndAttachesToWhatIsUnderItAndFollowsIt() {
        let card = UUID(), shape = item(.rect, [CGPoint(x: 0, y: 0), CGPoint(x: 50, y: 50)])
        let elements = [(id: card, frame: CGRect(x: 200, y: 0, width: 100, height: 100))]
        XCTAssertEqual(SketchGeometry.target(at: CGPoint(x: 220, y: 20), excluding: UUID(), items: [shape], elements: elements), card)
        XCTAssertEqual(SketchGeometry.target(at: CGPoint(x: 20, y: 20), excluding: UUID(), items: [shape], elements: elements), shape.id, "a drawn shape first")
        XCTAssertNil(SketchGeometry.target(at: CGPoint(x: 20, y: 20), excluding: shape.id, items: [shape], elements: []), "never itself")
        XCTAssertNil(SketchGeometry.target(at: CGPoint(x: 120, y: 20), excluding: UUID(), items: [], elements: elements))
        var arrow = item(.arrow, [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 0)])
        arrow.end = card
        let (_, end) = SketchRenderer.ends(of: arrow) { id in id == card ? elements[0].frame : nil }
        XCTAssertLessThan(end.x, 250, "stops at the edge of the card it points at")
        XCTAssertGreaterThan(end.x, 190)
    }

    func testAnArrowLetsGoOfWhatDoesNotMoveWithIt() {
        let card = UUID(), frame = CGRect(x: 200, y: 0, width: 100, height: 100)
        var arrow = item(.arrow, [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 0)])
        arrow.end = card
        let frames: SketchRenderer.Frames = { $0 == card ? frame : nil }
        let free = SketchGeometry.detached(arrow, keeping: [], frames: frames)
        XCTAssertNil(free.end)
        XCTAssertEqual(free.points.last, SketchRenderer.ends(of: arrow, frames: frames).1)
        XCTAssertEqual(SketchGeometry.detached(arrow, keeping: [card], frames: frames).end, card)
    }

    // MARK: What a touch does

    func testPenDrawsOneItemWithFewPointsOnTop() throws {
        let (pen, box) = session(.pen)
        pen.color = "accent"
        let below = item(.rect, [CGPoint(x: 500, y: 500), CGPoint(x: 600, y: 600)])
        let ctx = context([below])
        pen.began(at: CGPoint(x: 0, y: 0), ctx)
        for x in 1...200 { pen.dragged(to: CGPoint(x: Double(x), y: 0), ctx) }
        XCTAssertEqual(pen.shown([below]).count, 2, "the draft shows while drawing")
        XCTAssertTrue(box.commits.isEmpty)
        pen.ended(at: CGPoint(x: 200, y: 0), ctx)
        let made = try XCTUnwrap(box.commits.first?.after.first)
        XCTAssertTrue(box.commits[0].before.isEmpty)
        XCTAssertEqual(made.kind, .pen)
        XCTAssertEqual(made.color, "accent")
        XCTAssertEqual(made.worktree, "/w")
        XCTAssertGreaterThan(made.z, below.z)
        XCTAssertLessThanOrEqual(made.points.count, 3, "a straight stroke keeps its ends")
        XCTAssertEqual(pen.shown([below]).count, 1, "nothing left over")
    }

    func testRectangleDragsFromCornerToCornerAndAClickMakesAUsualOne() throws {
        let (rect, box) = session(.rect)
        rect.began(at: CGPoint(x: 100, y: 100), context())
        rect.ended(at: CGPoint(x: 20, y: 40), context())
        XCTAssertEqual(box.commits[0].after[0].points, [CGPoint(x: 20, y: 40), CGPoint(x: 100, y: 100)], "the corners, upper left first")
        rect.began(at: CGPoint(x: 300, y: 300), context())
        rect.ended(at: CGPoint(x: 300, y: 300), context())
        XCTAssertEqual(SketchRenderer.bounding(box.commits[1].after[0].points).size, CGSize(width: 120, height: 120))
    }

    func testAnArrowStartsAndEndsOnWhatItTouchesAndAnEmptyTapDrawsNone() throws {
        let a = UUID(), b = UUID()
        let elements = [(id: a, frame: CGRect(x: 0, y: 0, width: 100, height: 100)), (id: b, frame: CGRect(x: 300, y: 0, width: 100, height: 100))]
        let (arrow, box) = session(.arrow)
        arrow.began(at: CGPoint(x: 50, y: 50), context(elements: elements))
        arrow.ended(at: CGPoint(x: 350, y: 50), context(elements: elements))
        let made = try XCTUnwrap(box.commits.first?.after.first)
        XCTAssertEqual(made.start, a)
        XCTAssertEqual(made.end, b)
        arrow.began(at: CGPoint(x: 700, y: 700), context())
        arrow.ended(at: CGPoint(x: 701, y: 700), context())
        XCTAssertEqual(box.commits.count, 1)
    }

    func testTextAsksForALabelAtTheTouchAndTheTappedLabelIsEdited() {
        let (text, box) = session(.text)
        text.began(at: CGPoint(x: 40, y: 60), context())
        XCTAssertTrue(box.asked.isEmpty, "not while the finger is down")
        text.ended(at: CGPoint(x: 40, y: 60), context())
        XCTAssertEqual(box.asked.count, 1)
        XCTAssertEqual(box.asked[0].kind, .text)
        XCTAssertLessThan(box.asked[0].points[0].y, 60, "the line sits at the touch")
        XCTAssertTrue(box.commits.isEmpty, "nothing saved until it has words")
        var label = item(.text, [CGPoint(x: 40, y: 40)])
        label.text = "Hello"
        text.began(at: CGPoint(x: 44, y: 48), context([label]))
        text.ended(at: CGPoint(x: 44, y: 48), context([label]))
        XCTAssertEqual(box.asked.last?.id, label.id)
    }

    func testALabelIsNotAskedWhenTheFingerTravelsOrALaterFingerJoins() {
        let (text, box) = session(.text)
        text.began(at: .zero, context())
        text.dragged(to: CGPoint(x: 60, y: 0), context())
        text.ended(at: CGPoint(x: 60, y: 0), context())
        text.began(at: .zero, context())
        text.cancel()
        text.ended(at: .zero, context())
        XCTAssertTrue(box.asked.isEmpty)
    }

    func testAFrameCarriesWhatLiesInItAndNothingElse() {
        let (select, box) = session(.select)
        let frame = item(.frame, [CGPoint(x: 0, y: 0), CGPoint(x: 300, y: 300)])
        let inside = item(.rect, [CGPoint(x: 100, y: 100), CGPoint(x: 150, y: 150)], fill: "solid")
        let straddling = item(.rect, [CGPoint(x: 280, y: 100), CGPoint(x: 600, y: 150)], fill: "solid")
        var pinned = item(.rect, [CGPoint(x: 10, y: 10), CGPoint(x: 40, y: 40)], fill: "solid")
        pinned.locked = true
        select.select([frame.id])
        let ctx = context([frame, inside, straddling, pinned])
        select.began(at: CGPoint(x: 0, y: 150), ctx)
        select.ended(at: CGPoint(x: 10, y: 150), ctx)
        XCTAssertEqual(Set(box.commits[0].after.map(\.id)), [frame.id, inside.id], "the one whose center lies in it, not the one hanging out or locked")
    }

    func testAFrameInsideTheFramePickedMovesButNotWhatLiesInIt() {
        let (select, box) = session(.select)
        let outer = item(.frame, [CGPoint(x: 0, y: 0), CGPoint(x: 400, y: 400)])
        let inner = item(.frame, [CGPoint(x: 250, y: 100), CGPoint(x: 450, y: 200)])
        let content = item(.rect, [CGPoint(x: 420, y: 120), CGPoint(x: 440, y: 140)], fill: "solid")
        select.select([outer.id])
        let ctx = context([outer, inner, content])
        select.began(at: CGPoint(x: 0, y: 200), ctx)
        select.ended(at: CGPoint(x: 10, y: 200), ctx)
        XCTAssertEqual(Set(box.commits[0].after.map(\.id)), [outer.id, inner.id], "B moves with A; what lies only in B stays, as on the Mac")
    }

    func testUndoTakesBackTheLastChangeAndRedoBringsItBack() throws {
        let (pen, box) = session(.pen)
        pen.began(at: .zero, context())
        pen.ended(at: CGPoint(x: 50, y: 0), context())
        let made = try XCTUnwrap(box.commits[0].after.first)
        XCTAssertTrue(pen.canUndo)
        XCTAssertFalse(pen.canRedo)
        pen.undo()
        XCTAssertEqual(box.commits[1].before, [made], "what was made goes")
        XCTAssertEqual(box.commits[1].after, [])
        XCTAssertTrue(pen.canRedo)
        pen.redo()
        XCTAssertEqual(box.commits[2].before, [])
        XCTAssertEqual(box.commits[2].after, [made], "and comes back as it was")
        pen.undo()
        pen.began(at: .zero, context())
        pen.ended(at: CGPoint(x: 0, y: 50), context())
        XCTAssertFalse(pen.canRedo, "a new change ends what was undone")
        pen.undo()
        pen.undo()
        let count = box.commits.count
        pen.undo()
        XCTAssertEqual(box.commits.count, count, "nothing left to undo")
    }

    func testUndoKeepsTheLastFiftyChanges() {
        let (select, box) = session(.select)
        for _ in 0..<55 { select.saved([], [item(.pen, [.zero])]) }
        let before = box.commits.count
        for _ in 0..<60 { select.undo() }
        XCTAssertEqual(box.commits.count - before, 50)
        XCTAssertFalse(select.canUndo)
    }

    func testUndoRestoresMovedAndDeletedItems() {
        let (select, box) = session(.select)
        let rect = item(.rect, [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 100)], fill: "solid")
        let ctx = context([rect])
        select.began(at: CGPoint(x: 50, y: 50), ctx)
        select.dragged(to: CGPoint(x: 80, y: 50), ctx)
        select.ended(at: CGPoint(x: 80, y: 50), ctx)
        select.undo()
        XCTAssertEqual(box.commits.last?.before, [rect.moved(by: CGPoint(x: 30, y: 0))])
        XCTAssertEqual(box.commits.last?.after, [rect], "back where it was")
        select.select([rect.id])
        select.deleteSelection(ctx)
        select.undo()
        XCTAssertEqual(box.commits.last?.before, [], "a deleted drawing comes back")
        XCTAssertEqual(box.commits.last?.after, [rect])
    }

    func testUndoReachesTheLinkAsTheRequestsTheCoreTakes() {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        let session = SketchSession()
        session.tool = .rect
        session.worktree = "/w"
        session.commit = { link.commitSketches(before: $0, after: $1) }
        session.began(at: .zero, context())
        session.ended(at: CGPoint(x: 80, y: 80), context())
        XCTAssertEqual(link.sketches.count, 1)
        session.undo()
        XCTAssertTrue(link.sketches.isEmpty)
        session.redo()
        XCTAssertEqual(link.sketches.count, 1)
    }

    func testPickingAColorRestylesWhatIsPickedAndSkipsTheLocked() {
        let (select, box) = session(.select)
        let a = item(.rect, [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 10)]), b = item(.pen, [CGPoint(x: 0, y: 0)])
        var locked = item(.pen, [CGPoint(x: 5, y: 5)])
        locked.locked = true
        select.select([a.id, locked.id])
        select.setColor("accent", context([a, b, locked]))
        XCTAssertEqual(select.color, "accent")
        XCTAssertEqual(box.commits.count, 1)
        XCTAssertEqual(box.commits[0].before, [a])
        XCTAssertEqual(box.commits[0].after.map(\.color), ["accent"])
        select.setColor("accent", context(box.commits[0].after + [b, locked]))
        XCTAssertEqual(box.commits.count, 1, "nothing to change")
    }

    func testSelectPicksMovesAndDeletes() throws {
        let (select, box) = session(.select)
        let first = item(.rect, [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 100)], fill: "solid")
        let other = item(.rect, [CGPoint(x: 400, y: 0), CGPoint(x: 500, y: 100)], fill: "solid")
        let ctx = context([first, other])
        select.began(at: CGPoint(x: 50, y: 50), ctx)
        select.ended(at: CGPoint(x: 50, y: 50), ctx)
        XCTAssertEqual(select.selection, [first.id])
        XCTAssertTrue(box.commits.isEmpty, "a tap only picks")
        select.began(at: CGPoint(x: 50, y: 50), ctx)
        select.dragged(to: CGPoint(x: 80, y: 70), ctx)
        XCTAssertEqual(select.shown([first, other]).first { $0.id == first.id }?.points.first, CGPoint(x: 30, y: 20), "it follows the finger")
        select.ended(at: CGPoint(x: 80, y: 70), ctx)
        XCTAssertEqual(box.commits.count, 1)
        XCTAssertEqual(box.commits[0].before, [first])
        XCTAssertEqual(box.commits[0].after, [first.moved(by: CGPoint(x: 30, y: 20))])
        select.deleteSelection(ctx)
        XCTAssertEqual(box.commits.last?.before, [first])
        XCTAssertEqual(box.commits.last?.after, [])
        XCTAssertTrue(select.selection.isEmpty)
        select.began(at: CGPoint(x: 700, y: 700), ctx)
        XCTAssertTrue(select.selection.isEmpty, "a tap on nothing lets go")
    }

    func testLockedDrawingsAreNotPickedAndAGroupMovesTogether() {
        let (select, box) = session(.select)
        var locked = item(.rect, [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 100)], fill: "solid")
        locked.locked = true
        select.began(at: CGPoint(x: 50, y: 50), context([locked]))
        XCTAssertTrue(select.selection.isEmpty)
        let group = UUID()
        var a = item(.rect, [CGPoint(x: 0, y: 0), CGPoint(x: 50, y: 50)], fill: "solid"), b = item(.rect, [CGPoint(x: 200, y: 0), CGPoint(x: 250, y: 50)], fill: "solid")
        (a.group, b.group) = (group, group)
        let ctx = context([a, b])
        select.began(at: CGPoint(x: 10, y: 10), ctx)
        select.ended(at: CGPoint(x: 20, y: 10), ctx)
        XCTAssertEqual(select.selection, [a.id, b.id])
        XCTAssertEqual(Set(box.commits[0].after.map(\.id)), [a.id, b.id])
    }

    func testASecondFingerDropsTheStrokeInProgress() {
        let (pen, box) = session(.pen)
        pen.began(at: .zero, context())
        pen.dragged(to: CGPoint(x: 30, y: 30), context())
        pen.cancel()
        XCTAssertTrue(pen.shown([]).isEmpty)
        XCTAssertTrue(box.commits.isEmpty)
    }

    // MARK: Wire

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("core/fixtures/orchestration/\(name).json"))
    }

    func testSetSketchIsWhatTheCoreWrites() throws {
        let expected = try JSONSerialization.jsonObject(with: fixture("request_setSketch")) as? NSDictionary
        let body = try XCTUnwrap((expected?["setSketch"] as? NSDictionary)?["_0"])
        let decoded = try JSONDecoder().decode(SketchItem.self, from: JSONSerialization.data(withJSONObject: body))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: BoardSay.setSketch(decoded)) as? NSDictionary, expected, "every field, points as [x, y]")
    }

    func testASketchWithOnlyWhatTheCoreRequiresOmitsTheRest() throws {
        let plain = item(.pen, [CGPoint(x: 1.5, y: 2)])
        let sent = try JSONSerialization.jsonObject(with: BoardSay.setSketch(plain)) as? [String: [String: [String: Any]]]
        let body = try XCTUnwrap(sent?["setSketch"]?["_0"])
        XCTAssertEqual(Set(body.keys), ["id", "worktree", "kind", "points", "color", "width", "text", "z"])
        XCTAssertEqual(body["points"] as? [[Double]], [[1.5, 2]])
        XCTAssertEqual(body["kind"] as? String, "pen")
    }

    func testRemoveSketchesIsWhatTheCoreWrites() throws {
        let expected = try JSONSerialization.jsonObject(with: fixture("request_removeSketches")) as? NSDictionary
        let ids = try XCTUnwrap(((expected?["removeSketches"] as? NSDictionary)?["_0"] as? [String])?.compactMap(UUID.init))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: BoardSay.removeSketches(ids)) as? NSDictionary, expected)
    }

    func testCommittingShowsAtOnceAndRemovesWhatIsGone() {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        let drawn = item(.rect, [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 10)])
        link.commitSketches(before: [], after: [drawn])
        XCTAssertEqual(link.sketches, [drawn])
        let moved = drawn.moved(by: CGPoint(x: 5, y: 5))
        link.commitSketches(before: [drawn], after: [moved])
        XCTAssertEqual(link.sketches, [moved])
        link.commitSketches(before: [moved], after: [])
        XCTAssertTrue(link.sketches.isEmpty)
    }
}
