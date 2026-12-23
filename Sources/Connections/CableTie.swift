import CoreGraphics
import Foundation

/// A cable tie: a point of the board that gathers lines, which all pass through it. Each line
/// carries the ties it passes, so a tie lasts as long as a line it holds. Whole board points.
public struct CableTie: Identifiable, Hashable, Sendable, Codable {
    public let id: UUID
    public var x: Int
    public var y: Int

    public init(id: UUID = UUID(), at point: CGPoint) {
        self.id = id
        x = Int(point.x.rounded())
        y = Int(point.y.rounded())
    }

    public var point: CGPoint { CGPoint(x: x, y: y) }
}

extension Connection {
    /// The sides it leaves its cards by, given each card's handles in `Side` order: those it was
    /// drawn between; for a line made without them, the closest to each other, or to its ties.
    public func sides(_ a: [CGPoint], _ b: [CGPoint]) -> (Side, Side) {
        func gap(_ p: CGPoint, _ q: CGPoint) -> CGFloat { hypot(q.x - p.x, q.y - p.y) }
        func length(_ sides: (Side, Side)) -> CGFloat {
            let (p, q) = (a[sides.0.rawValue], b[sides.1.rawValue])
            guard let first = ties?.first, let last = ties?.last else { return gap(p, q) }
            return gap(p, first.point) + gap(last.point, q)
        }
        let pairs = (aSide.map { [$0] } ?? Side.allCases).flatMap { x in (bSide.map { [$0] } ?? Side.allCases).map { (x, $0) } }
        return pairs.min { length($0) < length($1) } ?? (.right, .left)
    }
}

extension [Connection] {
    /// Puts `tie` where it says, holding exactly `lines`; with none it is gone. The core decides
    /// (`ConnectionGraph::set_tie`); a board shows the same while the user drags. `place` is where
    /// an element is, when it is known.
    public mutating func setTie(_ tie: CableTie, lines: Set<UUID>, place: (UUID) -> CGPoint?) {
        for index in indices where lines.contains(self[index].id) || self[index].ties?.contains(where: { $0.id == tie.id }) == true {
            var ties = (self[index].ties ?? []).filter { $0.id != tie.id }
            if lines.contains(self[index].id) {
                let stops = [place(self[index].a)] + ties.map(\.point) + [place(self[index].b)]
                func leg(_ from: CGPoint?, _ to: CGPoint?) -> CGFloat {
                    guard let from, let to else { return 0 }
                    return hypot(to.x - from.x, to.y - from.y)
                }
                func detour(_ at: Int) -> CGFloat { leg(stops[at], tie.point) + leg(tie.point, stops[at + 1]) - leg(stops[at], stops[at + 1]) }
                ties.insert(tie, at: (0...ties.count).min { detour($0) < detour($1) } ?? 0)
            }
            self[index].ties = ties.isEmpty ? nil : ties
        }
    }

    /// The lines `tie` holds.
    public func held(by tie: UUID) -> Set<UUID> {
        Set(filter { $0.ties?.contains { $0.id == tie } == true }.map(\.id))
    }

    /// The ties that go along when the elements in `moves` move, each by the mean of what its
    /// lines' ends move: those whose lines all run between moved elements.
    public func ties(carriedBy moves: [UUID: CGVector]) -> [(tie: CableTie, by: CGVector)] {
        var seen: Set<UUID> = []
        return flatMap { $0.ties ?? [] }.filter { seen.insert($0.id).inserted }.compactMap { tie in
            let held = held(by: tie.id)
            let ends = filter { held.contains($0.id) }.flatMap { [moves[$0.a], moves[$0.b]] }
            let moved = ends.compactMap { $0 }
            guard moved.count == ends.count else { return nil }
            return (tie, CGVector(dx: moved.map(\.dx).reduce(0, +) / CGFloat(moved.count), dy: moved.map(\.dy).reduce(0, +) / CGFloat(moved.count)))
        }
    }
}

/// Where lines run: through their ties, side by side in each.
public struct CableLayout {
    /// A tie as drawn: a band across `count` lines that run along `direction`.
    public struct Band: Equatable, Sendable {
        public let tie: CableTie
        public let direction: CGVector
        public let count: Int

        /// How wide the lines it holds are together.
        public var span: CGFloat { CGFloat(count - 1) * CableLayout.spacing }
    }

    /// Between two lines in a tie.
    public static let spacing: CGFloat = 3

    /// Per line: the anchor it leaves its first card by, one for each tie, pointing along the
    /// line, and the one it leaves its second card by.
    public private(set) var anchors: [UUID: [RopeAnchor]] = [:]
    public private(set) var bands: [Band] = []

    /// `ends` are the handles a line is tied to; a line without them isn't laid out.
    public init(_ lines: [Connection], ends: (Connection) -> (RopeAnchor, RopeAnchor)?) {
        let placed = lines.compactMap { line in ends(line).map { (line: line, ends: $0) } }
        /// Which way `line` runs at its tie `index`: from the stop before to the one after.
        func course(_ line: Connection, _ ends: (RopeAnchor, RopeAnchor), _ index: Int) -> CGVector {
            let stops = [ends.0.point] + (line.ties ?? []).map(\.point) + [ends.1.point]
            return Self.unit(CGVector(dx: stops[index + 2].x - stops[index].x, dy: stops[index + 2].y - stops[index].y))
        }
        // Each tie faces the way its lines run on average, whichever end they were drawn from.
        var ties: [UUID: (tie: CableTie, sum: CGVector, lines: [UUID])] = [:]
        var order: [UUID] = []
        for (line, ends) in placed {
            for (index, tie) in (line.ties ?? []).enumerated() {
                var known = ties[tie.id] ?? { order.append(tie.id); return (tie, .zero, []) }()
                let course = course(line, ends, index)
                let sign: CGFloat = Self.dot(course, known.sum) < 0 ? -1 : 1
                known.sum = CGVector(dx: known.sum.dx + course.dx * sign, dy: known.sum.dy + course.dy * sign)
                known.lines.append(line.id)
                ties[tie.id] = known
            }
        }
        for (line, ends) in placed {
            anchors[line.id] = [ends.0] + (line.ties ?? []).enumerated().compactMap { index, tie in
                guard let known = ties[tie.id], let lane = known.lines.firstIndex(of: line.id) else { return nil }
                let facing = Self.unit(known.sum)
                let across = (CGFloat(lane) - CGFloat(known.lines.count - 1) / 2) * Self.spacing
                let sign: CGFloat = Self.dot(course(line, ends, index), facing) < 0 ? -1 : 1
                return RopeAnchor(point: CGPoint(x: tie.point.x - facing.dy * across, y: tie.point.y + facing.dx * across),
                                  direction: CGVector(dx: facing.dx * sign, dy: facing.dy * sign))
            } + [ends.1]
        }
        bands = order.compactMap { ties[$0] }.map { Band(tie: $0.tie, direction: Self.unit($0.sum), count: $0.lines.count) }
    }

    /// The tie under `point`, the last drawn first.
    public func band(at point: CGPoint, reach: CGFloat) -> Band? {
        bands.last { hypot($0.tie.point.x - point.x, $0.tie.point.y - point.y) <= max(reach, $0.span / 2 + 6) }
    }

    private static func dot(_ a: CGVector, _ b: CGVector) -> CGFloat { a.dx * b.dx + a.dy * b.dy }

    private static func unit(_ vector: CGVector) -> CGVector {
        let size = hypot(vector.dx, vector.dy)
        return size > 0.001 ? CGVector(dx: vector.dx / size, dy: vector.dy / size) : CGVector(dx: 1, dy: 0)
    }
}

/// A line as it hangs: a rope from each stop to the next, a card's handle or a tie.
public struct Cable: Sendable {
    private var ropes: [Rope]

    public init(_ rope: Rope) { ropes = [rope] }

    /// Laid out along `anchors` (see `CableLayout.anchors`), about to swing into place.
    public init(through anchors: [RopeAnchor]) {
        ropes = Self.legs(anchors).map { Rope(from: $0, to: $1) }
    }

    /// Already at rest along `anchors`.
    public static func resting(through anchors: [RopeAnchor]) -> Cable {
        var cable = Cable(through: [])
        cable.ropes = legs(anchors).map { .resting(from: $0, to: $1) }
        return cable
    }

    /// Moves its stops to `anchors`; with a tie more or less it hangs anew.
    public mutating func tie(_ anchors: [RopeAnchor]) {
        let legs = Self.legs(anchors)
        guard legs.count == ropes.count else { return self = Cable(through: anchors) }
        for (index, leg) in legs.enumerated() { ropes[index].tie(leg.0, leg.1) }
    }

    public var isSettled: Bool { ropes.allSatisfy(\.isSettled) }

    public mutating func advance(by seconds: CGFloat) {
        for index in ropes.indices { ropes[index].advance(by: seconds) }
    }

    /// The whole line; a stop two ropes share is there once.
    public var points: [CGPoint] {
        ropes.enumerated().flatMap { index, rope in index == 0 ? rope.points : Array(rope.points.dropFirst()) }
    }

    public var route: Route { Route(points: points) }

    /// The middle of its longest stretch, clear of the ties.
    public var middle: CGPoint {
        ropes.map(\.route).max { $0.length < $1.length }?.point(at: 0.5) ?? .zero
    }

    private static func legs(_ anchors: [RopeAnchor]) -> [(RopeAnchor, RopeAnchor)] {
        zip(anchors, anchors.dropFirst()).enumerated().map { index, pair in
            // A tie's anchor points along the line, but a rope leaves its far end backwards.
            let isTie = index + 2 < anchors.count
            let back = CGVector(dx: -pair.1.direction.dx, dy: -pair.1.direction.dy)
            return (pair.0, isTie ? RopeAnchor(point: pair.1.point, direction: back) : pair.1)
        }
    }
}

/// Lines, or a tie with its lines, held by the pointer. Grabbing a line pulls it into a new tie with
/// every line it is dragged across; a tie takes the lines it is let go on. Near another tie they join it.
public struct TieDrag {
    public let tie: CableTie
    /// What the tie holds if let go now.
    public private(set) var lines: Set<UUID>
    private let start: CGPoint
    public var point: CGPoint { didSet { gather(from: oldValue) } }
    /// The lines as they hung when grabbed: the drag itself pulls them out of place.
    private let routes: [UUID: Route]
    private let reach: CGFloat
    /// The lines of a tie that was already there, nil for a new one.
    private let held: Set<UUID>?

    /// What is at `point`: a tie, or every line there, a whole bundle where they run side by side.
    /// Holding one of the `selected` lines holds them all.
    public init?(at point: CGPoint, layout: CableLayout, among lines: [Connection], selected: Set<UUID> = [], routes: [UUID: Route], reach: CGFloat) {
        start = point
        self.point = point
        self.reach = reach
        let ids = Set(lines.map(\.id))
        self.routes = routes.filter { ids.contains($0.key) }
        if let band = layout.band(at: point, reach: reach) {
            tie = band.tie
            let held = lines.held(by: band.tie.id)
            self.lines = held
            self.held = held
            return
        }
        let near = lines.compactMap { line in routes[line.id].map { (id: line.id, distance: $0.distance(to: point)) } }.sorted { $0.distance < $1.distance }
        var grabbed: Set<UUID> = [], edge = reach
        for line in near where line.distance <= edge {
            grabbed.insert(line.id)
            edge = max(edge, line.distance + CableLayout.spacing + 0.5)
        }
        guard !grabbed.isEmpty else { return nil }
        tie = CableTie(at: point)
        self.lines = grabbed.isDisjoint(with: selected) ? grabbed : grabbed.union(selected.intersection(ids))
        held = nil
    }

    private mutating func gather(from last: CGPoint) {
        // A tie is drawn wider than a press reaches: a line under it must be in it.
        let reach = reach * 2
        if let held {
            let at = moved.point
            lines = held.union(routes.filter { $0.value.distance(to: at) <= reach }.keys)
            return
        }
        let length = hypot(point.x - last.x, point.y - last.y), steps = max(1, Int((length / max(reach, 1)).rounded(.up)))
        for (id, route) in routes where !lines.contains(id) && route.distance(to: point) <= length + reach {
            let crossed = (1...steps).contains { step in
                let t = CGFloat(step) / CGFloat(steps)
                return route.distance(to: CGPoint(x: last.x + (point.x - last.x) * t, y: last.y + (point.y - last.y) * t)) <= reach
            }
            if crossed { lines.insert(id) }
        }
    }

    private var moved: CableTie {
        CableTie(id: tie.id, at: CGPoint(x: tie.point.x + point.x - start.x, y: tie.point.y + point.y - start.y))
    }

    /// How far it was dragged.
    public var distance: CGFloat { hypot(point.x - start.x, point.y - start.y) }

    /// What letting go now does to `lines`, each tie with all it then holds. `snap` is how near
    /// another tie takes it in.
    public func changes(in lines: [Connection], snap: CGFloat) -> [(tie: CableTie, lines: Set<UUID>)] {
        let moved = moved
        func gap(_ other: CableTie) -> CGFloat { hypot(other.point.x - moved.point.x, other.point.y - moved.point.y) }
        let near = lines.flatMap { $0.ties ?? [] }.filter { $0.id != tie.id && gap($0) <= snap }.min { gap($0) < gap($1) }
        guard let near else { return [(moved, self.lines)] }
        return [(tie, []), (near, lines.held(by: near.id).union(self.lines))]
    }
}
