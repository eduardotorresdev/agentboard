import AgentRuntime
import Foundation

/// A freehand stroke, shape, arrow, label or frame the user drew on the board, under the cards.
public struct SketchItem: Identifiable, Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case pen, highlighter, rect, ellipse, diamond, triangle, star, line, arrow, text, frame
    }

    public let id: UUID
    public let worktree: String
    public var kind: Kind
    /// Board points. A pen or highlighter stroke is its polyline; a shape, line, arrow or frame
    /// is its two corners (start, end); a label is its top left corner.
    public var points: [CGPoint]
    /// A palette name (`SketchItem.colors`), resolved to a color by the board.
    public var color: String
    /// The line width in board points; a label's font size.
    public var width: Double
    /// A label's text, a shape's or arrow's label, a frame's name.
    public var text: String
    /// Drawing order: higher draws on top.
    public var z: Double
    /// The organization it was drawn in; nil belongs to the default one.
    public var organization: UUID?
    /// Radians clockwise around the center of `bounds`; nil is none.
    public var rotation: Double?
    /// A shape's fill (`fills`); nil is none.
    public var fill: String?
    /// How its line is drawn (`dashes`); nil is solid.
    public var dash: String?
    /// The element (card or sketch item) an arrow's start or end is attached to and follows.
    public var start: UUID?
    public var end: UUID?
    /// The group it moves and selects with.
    public var group: UUID?
    /// A locked item can't be selected, moved or erased until unlocked.
    public var locked: Bool?

    public static let colors = ["ink", "muted", "accent", "deep", "you"]
    public static let fills = ["semi", "solid"]
    public static let dashes = ["dashed", "dotted", "draw"]

    public init(id: UUID = UUID(), worktree: String, kind: Kind, points: [CGPoint], color: String = "ink", width: Double = 3,
                text: String = "", z: Double = 0, organization: UUID? = nil, rotation: Double? = nil, fill: String? = nil,
                dash: String? = nil, start: UUID? = nil, end: UUID? = nil, group: UUID? = nil, locked: Bool? = nil) {
        self.id = id
        self.worktree = worktree
        self.kind = kind
        self.points = points
        self.color = color
        self.width = width
        self.text = text
        self.z = z
        self.organization = organization
        self.rotation = rotation
        self.fill = fill
        self.dash = dash
        self.start = start
        self.end = end
        self.group = group
        self.locked = locked
    }

    public var organizationID: UUID { organization ?? OrganizationHome.defaultID }

    /// At least one point, every one a finite board point (listings turn them into integers).
    public var isValid: Bool {
        !points.isEmpty && points.allSatisfy { abs($0.x) <= 1e9 && abs($0.y) <= 1e9 } && width.isFinite && z.isFinite
            && abs(rotation ?? 0) <= 1000
    }

    /// Kinds drawn from one corner to the other.
    public var isBox: Bool { [.rect, .ellipse, .diamond, .triangle, .star, .frame].contains(kind) }
    public var isStroke: Bool { kind == .pen || kind == .highlighter }

    /// The box its points span, unrotated; a label's is its first point (the board measures its text).
    public var bounds: CGRect {
        guard let first = points.first else { return .null }
        return points.dropFirst().reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    /// Moved by `delta` board points.
    public func moved(by delta: CGPoint) -> SketchItem {
        var copy = self
        copy.points = points.map { CGPoint(x: $0.x + delta.x, y: $0.y + delta.y) }
        return copy
    }
}
