import Connections
import CoreGraphics
import Foundation
import Testing

struct CableTieTests {
    private let agent = UUID(), cards = (0..<3).map { _ in UUID() }
    private let handle = RopeAnchor(point: .zero, side: .right)

    /// Three lines from one agent to cards stacked on its right; the last one drawn from the card.
    private var lines: [Connection] {
        [Connection(a: agent, b: cards[0]), Connection(a: agent, b: cards[1]), Connection(a: cards[2], b: agent)]
    }

    private func place(_ id: UUID) -> CGPoint? {
        id == agent ? .zero : cards.firstIndex(of: id).map { CGPoint(x: 1000, y: CGFloat($0 - 1) * 400) }
    }

    private func layout(_ lines: [Connection]) -> CableLayout {
        func end(_ id: UUID) -> RopeAnchor { RopeAnchor(point: place(id)!, side: id == agent ? .right : .left) }
        return CableLayout(lines) { (end($0.a), end($0.b)) }
    }

    /// The order the core gives the ties (`a_line_passes_its_ties_on_the_way`).
    @Test func aLinePassesItsTiesOnTheWay() {
        var lines = lines
        let all = Set(lines.map(\.id))
        for x in [800, 200, 500] { lines.setTie(CableTie(at: CGPoint(x: x, y: 0)), lines: all, place: place) }
        #expect(lines.map { $0.ties?.map(\.x) } == [[200, 500, 800], [200, 500, 800], [800, 500, 200]])
        let first = lines[0].ties![0]
        lines.setTie(first, lines: [lines[1].id], place: place)
        #expect(lines.held(by: first.id) == [lines[1].id])
        lines.setTie(first, lines: [], place: place)
        #expect(lines.map { $0.ties?.count } == [2, 2, 2])
    }

    /// In a tie the lines run side by side, in the same order in every tie, each its own way.
    @Test func linesRunSideBySideThroughTheirTies() throws {
        var lines = lines
        for x in [300, 600] { lines.setTie(CableTie(at: CGPoint(x: x, y: 0)), lines: Set(lines.map(\.id)), place: place) }
        let layout = layout(lines)
        #expect(layout.bands.map(\.count) == [3, 3])
        #expect(layout.bands.allSatisfy { abs($0.direction.dx - 1) < 0.1 && $0.span == 6 })
        let anchors = lines.map { layout.anchors[$0.id]! }
        #expect(anchors.map(\.count) == [4, 4, 4])
        #expect(anchors[0][1].direction.dx > 0 && anchors[2][1].direction.dx < 0)
        for (first, second) in zip([anchors[0][1], anchors[1][1], anchors[2][2]], [anchors[0][2], anchors[1][2], anchors[2][1]]) {
            #expect(abs(first.point.y - second.point.y) < 1)
        }
        #expect(abs(hypot(anchors[0][1].point.x - anchors[1][1].point.x, anchors[0][1].point.y - anchors[1][1].point.y) - 3) < 0.001)
    }

    @Test func aCableHangsThroughItsStops() {
        let stops = [handle, RopeAnchor(point: CGPoint(x: 400, y: 100), direction: CGVector(dx: 1, dy: 0)), RopeAnchor(point: CGPoint(x: 1000, y: 0), side: .left)]
        var cable = Cable.resting(through: stops)
        #expect(cable.isSettled)
        #expect(cable.points.first == .zero && cable.points.last == stops[2].point)
        #expect(cable.points.filter { $0 == stops[1].point }.count == 1)
        // It crosses the tie straight: neither side of it doubles back.
        let at = cable.points.firstIndex(of: stops[1].point)!
        #expect(cable.points[at - 1].x < 400 && cable.points[at + 1].x > 400)
        #expect(cable.middle.x > 400)
        cable.tie([stops[0], stops[2]])
        #expect(!cable.isSettled && !cable.points.contains(stops[1].point))
    }

    /// Where lines run together the whole bundle comes along; apart, only the one at hand.
    @Test func grabbingLinesTakesTheBundle() throws {
        var lines = lines
        for x in [300, 600] { lines.setTie(CableTie(at: CGPoint(x: x, y: 0)), lines: Set(lines.map(\.id)), place: place) }
        let layout = layout(lines)
        let routes = layout.anchors.mapValues { Cable.resting(through: $0).route }
        func grab(_ point: CGPoint) -> TieDrag? { TieDrag(at: point, layout: layout, among: lines, routes: routes, reach: 2) }
        let between = try #require(routes[lines[1].id]?.points.min { abs($0.x - 450) < abs($1.x - 450) })
        #expect(grab(between)?.lines.count == 3)
        #expect(grab(CGPoint(x: 1000, y: 400))?.lines == [lines[2].id])
        #expect(grab(CGPoint(x: 450, y: -300)) == nil)
        let tie = try #require(grab(CGPoint(x: 300, y: 0)))
        #expect(tie.tie.x == 300 && tie.lines.count == 3)
    }

    @Test func lettingGoMovesATieOrJoinsAnother() throws {
        var lines = lines
        let (first, second) = (CableTie(at: CGPoint(x: 300, y: 0)), CableTie(at: CGPoint(x: 600, y: 0)))
        lines.setTie(first, lines: [lines[0].id], place: place)
        lines.setTie(second, lines: [lines[1].id], place: place)
        var drag = try #require(TieDrag(at: CGPoint(x: 302, y: 1), layout: layout(lines), among: lines, routes: [:], reach: 6))
        drag.point = CGPoint(x: 352, y: 41)
        var changes = drag.changes(in: lines, snap: 20)
        #expect(changes.count == 1 && changes[0].tie == CableTie(id: first.id, at: CGPoint(x: 350, y: 40)) && changes[0].lines == [lines[0].id])
        drag.point = CGPoint(x: 595, y: 5)
        changes = drag.changes(in: lines, snap: 20)
        for change in changes { lines.setTie(change.tie, lines: change.lines, place: place) }
        #expect(lines.map { $0.ties } == [[second], [second], nil])
    }

    @Test func pullingASelectedLinePullsTheSelection() throws {
        let lines = lines, ids = lines.map(\.id)
        let routes = Dictionary(uniqueKeysWithValues: zip(ids, [0, 200, 400]).map { id, y in
            (id, Route(points: [CGPoint(x: 0, y: y), CGPoint(x: 1000, y: y)]))
        })
        func grab(_ y: CGFloat) -> Set<UUID>? {
            TieDrag(at: CGPoint(x: 500, y: y), layout: layout(lines), among: lines, selected: [ids[0], ids[2], UUID()], routes: routes, reach: 6)?.lines
        }
        #expect(grab(0) == [ids[0], ids[2]])
        #expect(grab(200) == [ids[1]])
    }

    @Test func aBoxSelectsTheLinesItTouches() {
        let route = Route(points: [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 100)])
        #expect(route.crosses(CGRect(x: 40, y: 40, width: 5, height: 5)))
        #expect(route.crosses(CGRect(x: 120, y: 50, width: 10, height: 100)))
        #expect(!route.crosses(CGRect(x: 60, y: 10, width: 30, height: 30)))
        #expect(!route.crosses(CGRect(x: 210, y: 90, width: 20, height: 20)))
    }

    /// A line dragged across others takes them along, however fast; a tie takes only those it is let go on.
    @Test func draggingAcrossLinesGathersThem() throws {
        var lines = lines
        let routes = Dictionary(uniqueKeysWithValues: zip(lines.map(\.id), [0, 200, 400]).map { id, y in
            (id, Route(points: [CGPoint(x: 0, y: y), CGPoint(x: 1000, y: y)]))
        })
        var drag = try #require(TieDrag(at: CGPoint(x: 500, y: 0), layout: layout(lines), among: lines, routes: routes, reach: 6))
        #expect(drag.lines == [lines[0].id])
        drag.point = CGPoint(x: 500, y: 250)
        #expect(drag.lines == [lines[0].id, lines[1].id])
        drag.point = CGPoint(x: 500, y: 100)
        #expect(drag.lines.count == 2)
        let tie = drag.changes(in: lines, snap: 20)[0]
        lines.setTie(tie.tie, lines: [lines[0].id], place: place)
        var moving = try #require(TieDrag(at: tie.tie.point, layout: layout(lines), among: lines, routes: routes, reach: 6))
        moving.point = CGPoint(x: 500, y: 200)
        #expect(moving.lines == [lines[0].id, lines[1].id])
        moving.point = CGPoint(x: 500, y: 400)
        #expect(moving.lines == [lines[0].id, lines[2].id])
        moving.point = CGPoint(x: 500, y: 300)
        #expect(moving.lines == [lines[0].id])
    }

    @Test func tiesGoWithTheCardsTheirLinesJoin() {
        var lines = lines
        let tie = CableTie(at: CGPoint(x: 300, y: 0))
        lines.setTie(tie, lines: [lines[0].id, lines[1].id], place: place)
        let by = CGVector(dx: 10, dy: 20)
        #expect(lines.ties(carriedBy: [agent: by, cards[0]: by]).isEmpty)
        let carried = lines.ties(carriedBy: [agent: by, cards[0]: by, cards[1]: by])
        #expect(carried.count == 1 && carried[0].tie == tie && carried[0].by == by)
    }
}
