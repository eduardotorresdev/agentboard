import AgentRuntime
import SwiftUI

// Drawing on the board: the tools, what a touch does with each, and the geometry under it.
// Mirrors the Mac's SketchCanvas (Sources/AgentBoard/Board/SketchCanvas.swift) for the tools the
// phone has; the views only forward touches here, so this is all testable without a screen.

/// What one finger does on the board while drawing is on.
enum SketchTool: CaseIterable, Identifiable {
    case select, pen, highlighter, rect, ellipse, arrow, text

    var id: Self { self }

    var title: String {
        switch self {
        case .select: "Select"
        case .pen: "Pen"
        case .highlighter: "Highlighter"
        case .rect: "Rectangle"
        case .ellipse: "Ellipse"
        case .arrow: "Arrow"
        case .text: "Text"
        }
    }

    var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .pen: "pencil.tip"
        case .highlighter: "highlighter"
        case .rect: "rectangle"
        case .ellipse: "circle"
        case .arrow: "arrow.up.right"
        case .text: "textformat"
        }
    }

    /// One line on what a finger does with it.
    var hint: String {
        switch self {
        case .select: "Tap a drawing to pick it, drag to move it."
        case .pen: "Draws freehand with one finger."
        case .highlighter: "Marks over things in a wide, soft stroke."
        case .rect: "Drag from one corner to the opposite one."
        case .ellipse: "Drag across the box the ellipse fills."
        case .arrow: "Drag from one thing to another; the ends stay on them."
        case .text: "Tap where the label goes."
        }
    }

    var kind: SketchItem.Kind? {
        switch self {
        case .select, .text: nil
        case .pen: .pen
        case .highlighter: .highlighter
        case .rect: .rect
        case .ellipse: .ellipse
        case .arrow: .arrow
        }
    }
}

extension SketchItem {
    var isStroke: Bool { kind == .pen || kind == .highlighter }

    /// Moved by `delta` board points.
    func moved(by delta: CGPoint) -> SketchItem {
        var copy = self
        copy.points = points.map { CGPoint(x: $0.x + delta.x, y: $0.y + delta.y) }
        return copy
    }
}

extension SketchRenderer {
    /// Line widths of the sizes S, M, L and XL, as the Mac's.
    static let sizes: [Double] = [2, 3.5, 5, 8]
    /// The palette names the core and every board know.
    static let palette = ["ink", "muted", "accent", "deep", "you"]

    static func bounding(_ points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .null }
        return points.reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    /// `point` turned back by the item's rotation, to test it against the item as drawn upright.
    static func local(_ point: CGPoint, of item: SketchItem, frames: Frames) -> CGPoint {
        guard let rotation = item.rotation, rotation != 0 else { return point }
        let box = frame(of: item, frames: frames)
        return rotate(point, around: CGPoint(x: box.midX, y: box.midY), by: -rotation)
    }

    /// Whether `point` is on the item, within `tolerance` board points, as the Mac's `hits`.
    static func hits(_ item: SketchItem, at point: CGPoint, tolerance: CGFloat, frames: Frames) -> Bool {
        let local = local(point, of: item, frames: frames)
        switch item.kind {
        case .text:
            return frame(of: item, frames: frames).insetBy(dx: -tolerance, dy: -tolerance).contains(local)
        case .frame:
            let box = item.bounds.standardized
            return nameRect(of: item).contains(local)
                || (box.insetBy(dx: -tolerance, dy: -tolerance).contains(local) && !box.insetBy(dx: tolerance, dy: tolerance).contains(local))
        default:
            let shape = path(of: item, frames: frames)
            if item.isBox, item.fill != nil || !item.text.isEmpty, shape.contains(local) { return true }
            let width = (item.kind == .highlighter ? item.width * 5 : item.width) + tolerance * 2
            return shape.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1).contains(local)
        }
    }
}

/// The geometry of drawing, apart from any view.
enum SketchGeometry {
    /// Fewer points on the same line (Ramer-Douglas-Peucker): the pen sends hundreds of touches,
    /// the core and every board only need the ones that bend it.
    static func simplified(_ points: [CGPoint], epsilon: CGFloat) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var stack = [(0, points.count - 1)]
        while let (first, last) = stack.popLast() {
            var farthest = 0.0, index = first
            for i in (first + 1)..<last {
                let distance = distance(points[i], toSegment: points[first], points[last])
                if distance > farthest { (farthest, index) = (distance, i) }
            }
            if farthest > epsilon {
                keep[index] = true
                stack.append((first, index))
                stack.append((index, last))
            }
        }
        return zip(points, keep).filter(\.1).map(\.0)
    }

    static func distance(_ p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let length = dx * dx + dy * dy
        guard length > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = min(1, max(0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / length))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// What an arrow end at `point` attaches to: a shape drawn on the board, else the topmost element
    /// (card, post-it, picture...) under it. Lines, arrows and strokes never take an end.
    static func target(at point: CGPoint, excluding id: UUID, items: [SketchItem], elements: [(id: UUID, frame: CGRect)]) -> UUID? {
        let shape = items.reversed().first { item in
            item.id != id && item.kind != .line && item.kind != .arrow && !item.isStroke
                && SketchRenderer.outerFrame(of: item) { _ in nil }.contains(point)
        }
        return shape?.id ?? elements.last { $0.frame.contains(point) }?.id
    }

    /// An arrow whose ends follow something that isn't moving with it lets go: the end stays where it is.
    static func detached(_ item: SketchItem, keeping: Set<UUID>, frames: SketchRenderer.Frames) -> SketchItem {
        guard item.kind == .line || item.kind == .arrow else { return item }
        var item = item
        let (a, b) = SketchRenderer.ends(of: item, frames: frames)
        if let start = item.start, !keeping.contains(start) {
            item.start = nil
            item.points[0] = a
        }
        if let end = item.end, !keeping.contains(end) {
            item.end = nil
            item.points[item.points.count - 1] = b
        }
        return item
    }

    /// A drag that ended where it began: a rectangle or ellipse a usual size around it; an arrow nothing.
    static func finished(_ item: SketchItem, zoom: CGFloat) -> SketchItem? {
        guard !item.isStroke, item.points.count == 2 else { return item }
        let (a, b) = (item.points[0], item.points[1])
        let tiny = abs(a.x - b.x) < 4 / zoom && abs(a.y - b.y) < 4 / zoom
        var item = item
        if tiny {
            if item.kind == .arrow { return nil }
            item.points = [CGPoint(x: a.x - 60, y: a.y - 60), CGPoint(x: a.x + 60, y: a.y + 60)]
        } else if item.isBox {
            let box = SketchRenderer.bounding(item.points)
            item.points = [box.origin, CGPoint(x: box.maxX, y: box.maxY)]
        }
        return item
    }
}

/// What the board needs to hand the session with each touch.
struct SketchContext {
    /// The stored items, bottom to top, of this worktree and organization.
    var items: [SketchItem]
    var frames: SketchRenderer.Frames
    /// The cards and other elements an arrow can attach to, bottom to top.
    var elements: [(id: UUID, frame: CGRect)]
    /// Board points per screen point inverted: the board's scale.
    var zoom: CGFloat
}

/// One finger's work on the board: a drawing begun, dragged and ended, or a drawing picked and moved.
@MainActor @Observable final class SketchSession {
    /// The tool in hand; nil while drawing is off and the board's own touches rule.
    var tool: SketchTool?
    var color = "ink"
    var worktree = ""
    var organization: UUID?
    private(set) var selection: Set<UUID> = []
    /// What shows instead of the stored items while a touch is down, by id.
    private(set) var live: [UUID: SketchItem] = [:]
    /// Saves a finished change: how the touched items were, and how they are now (gone when missing).
    @ObservationIgnored var commit: (_ before: [SketchItem], _ after: [SketchItem]) -> Void = { _, _ in }
    /// A label to write: a new one at the touch, or the tapped one.
    @ObservationIgnored var askText: (SketchItem) -> Void = { _ in }

    private enum Gesture {
        case draw
        case move(start: CGPoint, before: [SketchItem], moving: Set<UUID>)
        /// A label waiting for the finger to lift where it went down: it asks then, if the finger stayed.
        case label(SketchItem, at: CGPoint)
    }
    private var gesture: Gesture?
    private var drafting: UUID?

    /// The stored items with the ones a touch is changing, and the one it is drawing, in their place.
    func shown(_ items: [SketchItem]) -> [SketchItem] {
        guard !live.isEmpty else { return items }
        let known = Set(items.map(\.id))
        return items.map { live[$0.id] ?? $0 } + live.values.filter { !known.contains($0.id) }
    }

    func select(_ ids: Set<UUID>) { selection = ids }

    func began(at point: CGPoint, _ context: SketchContext) {
        cancel()
        guard let tool else { return }
        let ordered = context.items.reversed()
        let tolerance = 8 / context.zoom
        let top = ordered.first { $0.locked != true && SketchRenderer.hits($0, at: point, tolerance: tolerance, frames: context.frames) }
        switch tool {
        case .select:
            guard let top else { return selection = [] }
            let members = top.group.map { group in context.items.filter { $0.group == group }.map(\.id) } ?? [top.id]
            if !selection.contains(top.id) { selection = Set(members) }
            let picked = selection
            var moving = picked
            // A frame carries what lies in it, as on the Mac.
            for frame in context.items where picked.contains(frame.id) && frame.kind == .frame && frame.locked != true {
                let box = SketchRenderer.bounding(frame.points)
                for item in context.items where !moving.contains(item.id) && item.locked != true {
                    let outer = SketchRenderer.outerFrame(of: item) { _ in nil }
                    if box.contains(CGPoint(x: outer.midX, y: outer.midY)) { moving.insert(item.id) }
                }
            }
            gesture = .move(start: point, before: context.items.filter { moving.contains($0.id) && $0.locked != true }, moving: moving)
        case .text:
            selection = []
            if let top, top.kind == .text { return gesture = .label(top, at: point) }
            var item = new(.text, at: point, context)
            item.points = [CGPoint(x: point.x, y: point.y - SketchRenderer.fontSize(item) * 0.6)]
            gesture = .label(item, at: point)
        case .pen, .highlighter, .rect, .ellipse, .arrow:
            selection = []
            guard let kind = tool.kind else { return }
            var item = new(kind, at: point, context)
            if kind == .arrow { item.start = SketchGeometry.target(at: point, excluding: item.id, items: context.items, elements: context.elements) }
            live[item.id] = item
            drafting = item.id
            gesture = .draw
        }
    }

    func dragged(to point: CGPoint, _ context: SketchContext) {
        switch gesture {
        case .draw:
            guard let id = drafting, var item = live[id] else { return }
            if item.isStroke {
                if let last = item.points.last, hypot(point.x - last.x, point.y - last.y) >= 1.5 / context.zoom { item.points.append(point) }
            } else {
                item.points[1] = point
                if item.kind == .arrow { item.end = SketchGeometry.target(at: point, excluding: id, items: context.items, elements: context.elements) }
            }
            live[id] = item
        case .move(let start, let before, let moving):
            let delta = CGPoint(x: point.x - start.x, y: point.y - start.y)
            for item in before {
                live[item.id] = SketchGeometry.detached(item, keeping: moving, frames: context.frames).moved(by: delta)
            }
        case .label(_, let start):
            // A finger that travels is not placing a label.
            if hypot(point.x - start.x, point.y - start.y) > 8 / context.zoom { gesture = nil }
        case nil:
            break
        }
    }

    func ended(at point: CGPoint, _ context: SketchContext) {
        dragged(to: point, context)
        defer { cancel() }
        switch gesture {
        case .draw:
            guard let id = drafting, var item = live[id] else { return }
            if item.isStroke { item.points = SketchGeometry.simplified(item.points, epsilon: 0.5 / context.zoom) }
            guard let done = SketchGeometry.finished(item, zoom: context.zoom) else { return }
            saved([], [done])
        case .move(_, let before, _):
            let after = before.map { live[$0.id] ?? $0 }
            // A tap only picks it.
            guard after != before else { return }
            saved(before, after)
        case .label(let item, _):
            askText(item)
        case nil:
            break
        }
    }

    // MARK: Undo and redo

    /// What was changed, newest last: how the touched items were and how they became. Undo sends the reverse change.
    private var undos: [(before: [SketchItem], after: [SketchItem])] = []
    private var redos: [(before: [SketchItem], after: [SketchItem])] = []
    var canUndo: Bool { !undos.isEmpty }
    var canRedo: Bool { !redos.isEmpty }

    /// Saves a change and remembers it, so it can be undone; a new change ends what was undone.
    func saved(_ before: [SketchItem], _ after: [SketchItem]) {
        commit(before, after)
        undos.append((before, after))
        if undos.count > 50 { undos.removeFirst() }
        redos = []
    }

    /// Takes back the last change: what it made goes, what it moved or removed comes back as it was.
    func undo() {
        guard let change = undos.popLast() else { return }
        cancel()
        selection = []
        commit(change.after, change.before)
        redos.append(change)
    }

    func redo() {
        guard let change = redos.popLast() else { return }
        cancel()
        selection = []
        commit(change.before, change.after)
        undos.append(change)
    }

    /// Lets go of what the touch was doing without saving it.
    func cancel() {
        gesture = nil
        drafting = nil
        live = [:]
    }

    /// The color for what is drawn next; what is picked takes it too, unless locked.
    func setColor(_ name: String, _ context: SketchContext) {
        color = name
        let before = context.items.filter { selection.contains($0.id) && $0.locked != true && $0.color != name }
        guard !before.isEmpty else { return }
        saved(before, before.map { var item = $0; item.color = name; return item })
    }

    func deleteSelection(_ context: SketchContext) {
        let gone = context.items.filter { selection.contains($0.id) && $0.locked != true }
        selection = []
        guard !gone.isEmpty else { return }
        saved(gone, [])
    }

    /// A new item of `kind` in the color in hand, on top.
    func new(_ kind: SketchItem.Kind, at point: CGPoint, _ context: SketchContext) -> SketchItem {
        let top = context.items.map(\.z).max() ?? 0
        return SketchItem(id: UUID(), worktree: worktree, kind: kind, points: kind == .pen || kind == .highlighter ? [point] : [point, point],
                          color: color, width: SketchRenderer.sizes[1], text: "", z: top + 1, organization: organization == OrganizationHome.defaultID ? nil : organization)
    }
}
