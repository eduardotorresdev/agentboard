import Connections
import Foundation

/// An organizational group: images and videos kept in one column or one row, snapped to the
/// group's grid, on a light panel of a palette color. Only pictures join one, each at most one.
/// The core lays the members out, so agents and every board see the same places.
public struct ImageGroup: Identifiable, Hashable, Codable, Sendable {
    public enum Direction: String, Codable, Sendable, CaseIterable {
        /// One column: every card as wide as the group's `extent`.
        case vertical
        /// One row: every picture as tall as the group's `extent`.
        case horizontal
    }

    public let id: UUID
    /// How agents address it; unique among the groups.
    public var name: String
    public var direction: Direction
    /// One of `colors`.
    public var color: String
    /// The first member's top left corner; nil until the core places the group around its members.
    public var origin: CGPoint?
    /// The grid's cell: the cards' width in a column, the pictures' height in a row. Nil until
    /// the core takes it from the first member (again after the direction changes).
    public var extent: CGFloat?
    /// The images and videos, in the order they are laid out.
    public var members: [UUID]

    public init(id: UUID = UUID(), name: String = "", direction: Direction, color: String = ImageGroup.colors[0],
                origin: CGPoint? = nil, extent: CGFloat? = nil, members: [UUID]) {
        self.id = id
        self.name = name
        self.direction = direction
        self.color = color
        self.origin = origin
        self.extent = extent
        self.members = members
    }

    /// The palette a group's panel is picked from (the board has the colors, see `Theme.Hex.group`).
    public static let colors = ["blue", "amber", "rose", "violet", "gray"]
    /// The space between two members.
    public static let gap: CGFloat = 16
    /// The panel around the members.
    public static let padding: CGFloat = 16

    /// Where each member goes, given the pictures' pixel sizes in member order.
    public func frames(for pixelSizes: [CGSize]) -> [CGRect] {
        var point = origin ?? .zero
        let extent = extent ?? ImageRecord.minimumWidth
        return pixelSizes.map { pixels in
            let width = direction == .vertical ? extent : (extent * pixels.width / max(pixels.height, 1)).rounded()
            let frame = CGRect(origin: point, size: ImageRecord.cardSize(width: width, for: pixels))
            if direction == .vertical { point.y = frame.maxY + Self.gap } else { point.x = frame.maxX + Self.gap }
            return frame
        }
    }
}
