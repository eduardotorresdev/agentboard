import CoreGraphics
import Foundation
import TerminalCore

/// A terminal's scroll position, in rows above the live bottom (0 shows live output): a drag
/// moves it, a release coasts like a UIScrollView and a spring settles it onto a whole row.
struct TerminalScroll {
    var offset: CGFloat = 0
    /// Rows per second.
    var velocity: CGFloat = 0
    /// Where `offset` may go: 0 up to the history for scrollback, unbounded for wheel reports.
    var bounds: ClosedRange<CGFloat> = 0...0
    /// The whole row the spring is settling onto, once coasting slowed down.
    private(set) var target: CGFloat?

    /// UIScrollView.DecelerationRate.normal: velocity kept per millisecond.
    static let deceleration: CGFloat = 0.998
    /// Below this the coast hands over to the spring (rows per second).
    static let settleSpeed: CGFloat = 4
    /// The settling spring: a critically damped 0.3 s response, as SwiftUI's `.smooth`.
    static let stiffness = pow(2 * CGFloat.pi / 0.3, 2)
    static let damping = 2 * sqrt(stiffness)

    var isMoving: Bool { velocity != 0 || target != nil }

    /// A finger moved by `points` (down is positive: older output) over rows `rowHeight` tall.
    mutating func drag(by points: CGFloat, rowHeight: CGFloat) {
        guard rowHeight > 0 else { return }
        offset = clamped(offset + points / rowHeight)
        velocity = 0
        target = nil
    }

    /// The finger lifted, moving at `pointsPerSecond`.
    mutating func release(pointsPerSecond: CGFloat, rowHeight: CGFloat) {
        velocity = rowHeight > 0 ? pointsPerSecond / rowHeight : 0
        target = nil
        if abs(velocity) < Self.settleSpeed { settle() }
    }

    mutating func stop() {
        velocity = 0
        target = nil
    }

    /// Advances `dt` seconds.
    mutating func step(_ dt: CGFloat) {
        let dt = min(max(dt, 0), 1.0 / 30)
        if let target {
            velocity += (-Self.stiffness * (offset - target) - Self.damping * velocity) * dt
            offset = clamped(offset + velocity * dt)
            if abs(offset - target) < 0.002, abs(velocity) < 0.05 {
                offset = target
                stop()
            }
            return
        }
        guard velocity != 0 else { return }
        velocity *= pow(Self.deceleration, dt * 1000)
        let next = offset + velocity * dt
        offset = clamped(next)
        if offset != next { velocity = 0 }
        if abs(velocity) < Self.settleSpeed { settle() }
    }

    private mutating func settle() {
        let row = clamped(offset.rounded())
        if row == offset, velocity == 0 { return stop() }
        target = row
    }

    private func clamped(_ value: CGFloat) -> CGFloat { min(max(value, bounds.lowerBound), bounds.upperBound) }
}

extension Terminal {
    /// The wheel reports for `rows` notches (positive scrolls up, to older output) at a cell, as
    /// the Mac sends for its scroll wheel; empty when the program's tracking takes no wheel.
    func wheelReports(_ rows: Int, column: Int, row: Int) -> [UInt8] {
        let event = MouseEvent(kind: rows > 0 ? .scrollUp : .scrollDown, column: column, row: row)
        guard rows != 0, let report = encodeMouse(event) else { return [] }
        return Array([[UInt8]](repeating: report, count: abs(rows)).joined())
    }

    /// Whether a drag scrolls the program (wheel reports) rather than the scrollback.
    var takesWheel: Bool { encodeMouse(MouseEvent(kind: .scrollUp, column: 0, row: 0)) != nil }

    /// Draws into `view` (as tall as the rows it shows) the main screen's history from line
    /// `top`, where line 0 is the oldest in the scrollback and `scrollback.count` the screen's
    /// first row. Lines before the oldest stay blank.
    func render(from top: Int, into view: Terminal) {
        var out = "\u{1b}[0m\u{1b}[H\u{1b}[2J"
        let history = scrollback.count
        for y in 0..<view.rows {
            let index = top + y
            guard index >= 0, index < history + rows else { continue }
            let cells = index < history ? scrollback.line(index, cols: cols)?.cells ?? [] : (0..<cols).map { cell(column: $0, row: index - history) }
            guard let used = cells.lastIndex(where: { $0 != .blank() }) else { continue }
            out += "\u{1b}[\(y + 1);1H"
            var style: (UInt32, UInt32, UInt32)?
            for cell in cells[...used] where cell.width != .tail {
                let now = (cell.content >> 24, cell.fg, cell.bg)
                if style.map({ $0 != now }) ?? true { out += Self.sgr(cell); style = now }
                out += text(of: cell) ?? " "
            }
        }
        view.feed(out + "\u{1b}[0m")
    }

    /// The SGR sequence that sets the pen to `cell`'s colors and attributes.
    static func sgr(_ cell: Cell) -> String {
        var codes = ["0"]
        let attributes = cell.attributes
        let flags: [(CellAttributes, String)] = [(.bold, "1"), (.dim, "2"), (.italic, "3"), (.underline, "4"), (.blink, "5"),
                                                 (.inverse, "7"), (.invisible, "8"), (.strikethrough, "9"),
                                                 (.doubleUnderline, "4:2"), (.curlyUnderline, "4:3"), (.overline, "53")]
        for (flag, code) in flags where attributes.contains(flag) { codes.append(code) }
        func color(_ value: TerminalColor, _ base: Int) -> String? {
            switch value.kind {
            case .default: nil
            case .palette(let index): "\(base);5;\(index)"
            case .rgb(let r, let g, let b): "\(base);2;\(r);\(g);\(b)"
            }
        }
        if let fg = color(cell.foreground, 38) { codes.append(fg) }
        if let bg = color(cell.background, 48) { codes.append(bg) }
        return "\u{1b}[\(codes.joined(separator: ";"))m"
    }
}

/// The columns and rows a terminal view holds at 1:1, as the Mac sizes a card's session.
enum TerminalGrid {
    /// Below these an agent's screen stops being usable: a smaller view shows it scaled down.
    static let minimum = (cols: 20, rows: 5)

    /// For `size` points at `scale` pixels per point, with cells `cell` pixels; nil for an empty view.
    static func fit(_ size: CGSize, scale: CGFloat, cell: (width: Int, height: Int)) -> (cols: Int, rows: Int)? {
        guard size.width > 0, size.height > 0, scale > 0, cell.width > 0, cell.height > 0 else { return nil }
        return (max(minimum.cols, Int(size.width * scale) / cell.width), max(minimum.rows, Int(size.height * scale) / cell.height))
    }
}
