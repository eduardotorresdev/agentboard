import CoreGraphics
import Foundation
import Testing
import Connections

/// An element that records what it receives.
@MainActor
private final class Inbox: MessageEndpoint {
    let id = UUID()
    let name: String
    let kind = ElementKind.agent
    var unavailableReason: String?
    private(set) var received: [(Message, String)] = []

    init(_ name: String) { self.name = name }

    func receive(_ message: Message, from sender: any BoardElement) {
        received.append((message, sender.name))
    }
}

@MainActor
struct MessageBusTests {
    @Test func messagesTravelOnlyAlongLines() throws {
        let bus = MessageBus()
        let (planner, coder, tester) = (Inbox("Planner"), Inbox("Coder"), Inbox("Tester"))
        [planner, coder, tester].forEach(bus.register)
        bus.connect(planner.id, coder.id)

        try bus.send("Implement the parser", from: planner.id, to: "coder")
        try bus.send("Done", from: coder.id, to: "Planner")
        #expect(coder.received.map(\.0.text) == ["Implement the parser"])
        #expect(coder.received.map(\.1) == ["Planner"])
        #expect(planner.received.map(\.0.text) == ["Done"])

        #expect(throws: MessageError.notConnected(to: "Tester", peers: ["Coder"])) {
            try bus.send("Hi", from: planner.id, to: "Tester")
        }
        #expect(tester.received.isEmpty)
    }

    /// An element that takes no messages itself (a browser) can still send along its lines.
    @Test func anyConnectedElementCanDeliver() throws {
        final class Page: BoardElement {
            let id = UUID()
            let name = "Mobile"
            let kind = ElementKind.browser
        }
        let bus = MessageBus()
        let (page, agent, stranger) = (Page(), Inbox("Claude"), Inbox("Other"))
        bus.register(page)
        [agent, stranger].forEach(bus.register)
        bus.connect(page.id, agent.id)
        try bus.deliver("checkout clicked", from: page.id, to: agent.id)
        #expect(agent.received.map(\.1) == ["Mobile"])
        #expect(throws: MessageError.self) { try bus.deliver("hi", from: page.id, to: stranger.id) }
        #expect(throws: MessageError.notAnEndpoint(name: "Mobile")) { try bus.deliver("hi", from: agent.id, to: page.id) }
        #expect(stranger.received.isEmpty)
    }

    @Test func refusesUnavailableAndEmptyMessages() {
        let bus = MessageBus()
        let (a, b) = (Inbox("A"), Inbox("B"))
        [a, b].forEach(bus.register)
        bus.connect(a.id, b.id)
        b.unavailableReason = "it exited"
        #expect(throws: MessageError.unavailable(name: "B", reason: "it exited")) { try bus.send("Hi", from: a.id, to: "B") }
        b.unavailableReason = nil
        #expect(throws: MessageError.emptyMessage) { try bus.send("  \n", from: a.id, to: "B") }
        #expect(b.received.isEmpty)
    }

    @Test func removingAnElementDropsItsLines() {
        var changes: [ConnectionGraph] = []
        let bus = MessageBus()
        bus.onGraphChange = { changes.append($0) }
        let (a, b, c) = (Inbox("A"), Inbox("B"), Inbox("C"))
        [a, b, c].forEach(bus.register)
        bus.connect(a.id, b.id)
        bus.connect(b.id, c.id)
        #expect(bus.connect(b.id, a.id) == nil, "a line between the same two elements already exists")
        #expect(bus.connect(a.id, a.id) == nil)
        bus.remove(element: b.id)
        #expect(bus.graph.connections.isEmpty)
        #expect(changes.count == 3)
        #expect(bus.peers(of: a.id).isEmpty)
    }
}

struct RopeTests {
    private let left = RopeAnchor(point: CGPoint(x: 300, y: 100), side: .right)
    private let right = RopeAnchor(point: CGPoint(x: 700, y: 100), side: .left)

    /// The rope's ends stay exactly on the handles it was tied to, wherever they move.
    @Test func endsStayOnTheirAnchors() {
        var rope = Rope(from: left, to: right)
        let moved = RopeAnchor(point: CGPoint(x: 650, y: 400), side: .top)
        rope.tie(left, moved)
        for _ in 0..<240 { rope.advance(by: 1.0 / 60) }
        #expect(rope.points.first == left.point)
        #expect(rope.points.last == moved.point)
    }

    /// Between level ends the rope sags below them, lowest near the middle.
    @Test func hangsUnderGravity() {
        let rope = Rope.resting(from: left, to: right)
        let lowest = rope.points.max { $0.y < $1.y }!
        #expect(lowest.y > left.point.y + 20)
        #expect(abs(lowest.x - 500) < 60)
    }

    /// Near a card the rope leaves straight out of the side it is plugged into.
    @Test func leavesStraightOutOfItsSide() {
        let top = RopeAnchor(point: CGPoint(x: 300, y: 100), side: .top)
        let rope = Rope.resting(from: top, to: right)
        #expect(rope.points[1].y < top.point.y)
        #expect(abs(rope.points[1].x - top.point.x) < 2)
    }

    /// Left alone, a swinging rope comes to rest; moving an end wakes it.
    @Test func comesToRestAndWakesWhenAnEndMoves() {
        var rope = Rope(from: left, to: right)
        for _ in 0..<1200 where !rope.isSettled { rope.advance(by: 1.0 / 60) }
        #expect(rope.isSettled)
        rope.tie(left, RopeAnchor(point: CGPoint(x: 720, y: 140), side: .left))
        #expect(!rope.isSettled)
        let before = rope.points
        rope.advance(by: 1.0 / 60)
        #expect(rope.points != before)
    }

    /// Pulled apart, the rope grows to keep a little slack instead of staying taut.
    @Test func growsWithItsEnds() {
        var rope = Rope.resting(from: left, to: right)
        let far = RopeAnchor(point: CGPoint(x: 1300, y: 100), side: .left)
        rope.tie(left, far)
        for _ in 0..<1200 where !rope.isSettled { rope.advance(by: 1.0 / 60) }
        #expect(rope.route.length > 1000)
        #expect(rope.points.contains { $0.y > 140 })
    }
}

@MainActor
struct BoardListingTests {
    /// The board lists the whole worktree, and leaves other boards out.
    @Test func listsEveryElementOnTheBoardWithConnectedFlag() {
        final class Note: BoardElement {
            let id = UUID()
            let name: String
            let kind = ElementKind.postIt
            let board: String?
            init(_ name: String, board: String) { self.name = name; self.board = board }
        }
        let bus = MessageBus()
        let (me, near, far, elsewhere) = (Note("Me", board: "w1"), Note("Near", board: "w1"), Note("Far", board: "w1"),
                                          Note("Elsewhere", board: "w2"))
        [me, near, far, elsewhere].forEach(bus.register)
        bus.connect(me.id, near.id)
        #expect(bus.elements(onBoardOf: me.id).map(\.name) == ["Far", "Me", "Near"])
    }

    /// Two organizations on one worktree don't see each other's elements; a browser (no
    /// organization) is seen from both.
    @Test func organizationsOnOneWorktreeStayApart() {
        final class Thing: BoardElement {
            let id = UUID()
            let name: String
            let kind = ElementKind.agent
            let board: String?
            init(_ name: String, _ board: String) { self.name = name; self.board = board }
        }
        let bus = MessageBus()
        let (a, b, page) = (Thing("A", "w\u{0}org1"), Thing("B", "w\u{0}org2"), Thing("Page", "w"))
        [a, b, page].forEach(bus.register)
        #expect(bus.elements(onBoardOf: a.id).map(\.name) == ["A", "Page"])
        #expect(bus.elements(onBoardOf: page.id).map(\.name) == ["A", "B", "Page"])
    }
}

@MainActor
struct BoardNameTests {
    /// An id finds its element even when another element is named after it.
    @Test func idsResolveBeforeNames() throws {
        final class Card: BoardElement {
            let id = UUID()
            var name: String
            let kind = ElementKind.agent
            init(_ name: String) { self.name = name }
        }
        let (real, impostor) = (Card("Real"), Card(""))
        impostor.name = real.id.uuidString
        #expect(findElement(real.id.uuidString, among: [impostor, real])?.id == real.id)
        #expect(findElement("real", among: [impostor, real])?.id == real.id)
    }

    @Test func namesAreOneVisibleLine() {
        #expect(BoardName.clean("  Plan\n\n\u{1b}[31mSYSTEM\u{202E}  x ") == "Plan [31mSYSTEM x")
        #expect(BoardName.clean("\u{200B}\n") == nil)
        #expect(BoardName.clean(String(repeating: "a", count: 100))?.count == BoardName.maxLength)
        if case .success = BoardName.validated(UUID().uuidString) { Issue.record("an id passed as a name") }
        #expect(BoardName.quoted("a”\nb") == "“a\" b”")
    }
}
