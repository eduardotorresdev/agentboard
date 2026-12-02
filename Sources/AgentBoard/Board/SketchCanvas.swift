import AppKit
import Orchestration

/// What a press on the board draws or does.
enum SketchTool: String, CaseIterable {
    case select, hand, pen, highlighter, eraser, laser, arrow, line, text, geo, frame

    /// Tools that draw a new item from a press and a drag.
    var draws: Bool { [.pen, .highlighter, .arrow, .line, .geo, .frame].contains(self) }
}

/// How the next item is drawn, and how the selected ones look.
struct SketchStyle: Equatable {
    var color = "ink"
    var fill: String?
    var dash: String?
    /// An index into `SketchRenderer.sizes`: S, M, L, XL.
    var size = 1
    var geo: SketchItem.Kind = .rect

    init() {}

    init(_ item: SketchItem) {
        color = item.color
        fill = item.fill
        dash = item.dash
        size = SketchRenderer.sizes.indices.min { abs(SketchRenderer.sizes[$0] - item.width) < abs(SketchRenderer.sizes[$1] - item.width) } ?? 1
        geo = item.isBox && item.kind != .frame ? item.kind : .rect
    }

    /// `item` in this style, as far as its kind takes it.
    func applied(to item: SketchItem) -> SketchItem {
        var item = item
        item.color = color
        item.width = SketchRenderer.sizes[min(max(size, 0), SketchRenderer.sizes.count - 1)]
        if item.isBox, item.kind != .frame {
            item.fill = fill
            item.kind = geo
        }
        if item.kind != .text, item.kind != .frame { item.dash = dash }
        return item
    }
}

/// A layer whose drawing is handed to it, with y down.
final class SketchLayer: CALayer {
    var paint: ((CGContext) -> Void)?

    override init() {
        super.init()
        anchorPoint = .zero
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func action(forKey event: String) -> CAAction? { nil }

    override func draw(in ctx: CGContext) {
        if !contentsAreFlipped() {
            ctx.translateBy(x: 0, y: bounds.height)
            ctx.scaleBy(x: 1, y: -1)
        }
        paint?(ctx)
    }
}

/// The board's sketching: draws its items under the cards, and turns presses, drags and keys
/// into new, moved, resized, rotated, restyled or removed items. Changes are kept here while a
/// gesture lasts and saved to the store, undoably, when it ends.
@MainActor
final class SketchCanvas: NSObject, NSTextFieldDelegate {
    /// Under the cards: what was drawn.
    let ink = SketchLayer()
    /// Over the cards: the item being drawn, the selection's handles, snapping guides and the laser.
    let chrome = SketchLayer()

    private let store: AgentStore
    weak var view: NSView?
    weak var controller: BoardController?
    var worktree = "" {
        didSet { if worktree != oldValue { cancel(); selection = [] } }
    }
    /// Where a card is, by id, for the arrows attached to it.
    var cardFrame: (UUID) -> CGRect? = { _ in nil }
    /// The card under a board point.
    var cardAt: (CGPoint) -> UUID? = { _ in nil }
    /// Every card on the board, to snap to.
    var cardFrames: () -> [CGRect] = { [] }

    private(set) var zoom: CGFloat = 1
    private(set) var pan: CGPoint = .zero

    private(set) var selection: Set<UUID> = [] {
        didSet {
            guard selection != oldValue else { return }
            controller?.sketchSelection = selection.count
            if let first = items.first(where: { selection.contains($0.id) }) { controller?.sketchStyle = SketchStyle(first) }
            redrawChrome()
        }
    }

    private enum Gesture {
        case draw
        case move(start: CGPoint, before: [SketchItem], moving: Set<UUID>)
        case resize(corner: CGPoint, fixed: CGPoint, box: CGRect, rotation: Double, before: [SketchItem])
        case rotate(center: CGPoint, start: Double, before: [SketchItem])
        case endpoint(index: Int, before: SketchItem)
        case erase
        case laser
    }

    private var gesture: Gesture?
    /// Items as the gesture has them so far, over the store's.
    private var live: [UUID: SketchItem] = [:]
    private var draft: SketchItem?
    private var erasing: Set<UUID> = []
    private var guides: [(CGPoint, CGPoint)] = []
    private var laser: [(point: CGPoint, time: CFTimeInterval)] = []
    private var laserLink: CADisplayLink?
    private var marqueeBase: Set<UUID> = []
    private var editor: NSTextField?
    private var editing: (item: SketchItem, isNew: Bool)?
    private var inkSignature: Int?
    private var chromeShown = false
    /// How far each paste and duplicate lands from what it copies.
    private var pasteOffset: CGFloat = 0

    static let pasteboardType = NSPasteboard.PasteboardType("agentboard.sketch")

    init(store: AgentStore) {
        self.store = store
        super.init()
    }

    private var tool: SketchTool { controller?.sketchTool ?? .select }
    private var style: SketchStyle { controller?.sketchStyle ?? SketchStyle() }
    private var tolerance: CGFloat { 5 / zoom }

    /// The board's items with the gesture's changes, bottom to top.
    var items: [SketchItem] {
        var list = store.sketches(in: worktree).map { live[$0.id] ?? $0 }
        let known = Set(list.map(\.id))
        list += live.values.filter { !known.contains($0.id) }
        return list
    }

    private func item(_ id: UUID) -> SketchItem? { items.first { $0.id == id } }

    /// Where the elements arrows attach to are: cards, and items other than lines.
    private func frames(_ items: [SketchItem]) -> [UUID: CGRect] {
        var frames: [UUID: CGRect] = [:]
        for item in items where item.kind != .line && item.kind != .arrow {
            frames[item.id] = SketchRenderer.outerFrame(of: item) { _ in nil }
        }
        for item in items {
            for id in [item.start, item.end].compactMap({ $0 }) where frames[id] == nil { frames[id] = cardFrame(id) }
        }
        return frames
    }

    private func resolver(_ items: [SketchItem]) -> SketchRenderer.Frames {
        let frames = frames(items)
        return { frames[$0] }
    }

    // MARK: Layers

    /// Follows the board's camera and redraws what changed; called from the board's `syncLayers`.
    func update(bounds: CGRect, scale: CGFloat, zoom: CGFloat, pan: CGPoint) {
        self.zoom = zoom
        self.pan = pan
        for layer in [ink, chrome] where layer.frame != bounds || layer.contentsScale != scale {
            layer.frame = bounds
            layer.contentsScale = scale
            inkSignature = nil
        }
        let items = items
        let frames = frames(items)
        var hasher = Hasher()
        hasher.combine(items)
        hasher.combine(zoom)
        hasher.combine(pan.x)
        hasher.combine(pan.y)
        hasher.combine(erasing)
        hasher.combine(editing?.item.id)
        for item in items { for id in [item.start, item.end].compactMap({ $0 }) { hasher.combine(frames[id]?.origin.x); hasher.combine(frames[id]?.origin.y); hasher.combine(frames[id]?.size.width); hasher.combine(frames[id]?.size.height) } }
        let signature = hasher.finalize()
        if signature != inkSignature {
            inkSignature = signature
            let (hiding, faded) = (editing?.item.id, erasing)
            ink.paint = { ctx in
                ctx.translateBy(x: pan.x, y: pan.y)
                ctx.scaleBy(x: zoom, y: zoom)
                SketchRenderer.draw(items, in: ctx, frames: { frames[$0] }, hiding: hiding, faded: faded)
            }
            ink.setNeedsDisplay()
            redrawChrome()
        }
        placeEditor()
    }

    private func redrawInk() {
        inkSignature = nil
        view.map { update(bounds: $0.bounds, scale: $0.window?.backingScaleFactor ?? 2, zoom: zoom, pan: pan) }
    }

    /// Draws the selection's outline and handles, the item being drawn, guides and the laser.
    private func redrawChrome() {
        let items = items
        let frames = frames(items)
        let resolve: SketchRenderer.Frames = { frames[$0] }
        let selected = items.filter { selection.contains($0.id) }
        let outline = selectionOutline(selected, frames: resolve)
        let handles = handles(selected, frames: resolve)
        let (draft, guides, zoom, pan) = (draft, guides, zoom, pan)
        let now = CACurrentMediaTime()
        let laser = laser.map { (point: $0.point, alpha: Self.fade(now - $0.time)) }
        let shown = draft != nil || !selected.isEmpty || !guides.isEmpty || !laser.isEmpty
        guard shown || chromeShown else { return }
        chromeShown = shown
        chrome.paint = { ctx in
            func screen(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * zoom + pan.x, y: p.y * zoom + pan.y) }
            if let draft {
                ctx.saveGState()
                ctx.translateBy(x: pan.x, y: pan.y)
                ctx.scaleBy(x: zoom, y: zoom)
                SketchRenderer.draw([draft], in: ctx, frames: resolve)
                ctx.restoreGState()
            }
            ctx.setStrokeColor(BoardPalette.rgb(Theme.Hex.accentText))
            ctx.setLineWidth(1)
            for polygon in outline {
                ctx.addLines(between: polygon.map(screen))
                ctx.closePath()
            }
            ctx.strokePath()
            for (a, b) in guides {
                ctx.move(to: screen(a))
                ctx.addLine(to: screen(b))
            }
            ctx.strokePath()
            for handle in handles {
                let p = screen(handle.point)
                let rect = CGRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9)
                ctx.setFillColor(BoardPalette.rgb(handle.round ? Theme.Hex.accent : Theme.Hex.ink))
                if handle.round { ctx.fillEllipse(in: rect) } else { ctx.fill(rect) }
            }
            for index in laser.indices.dropFirst() {
                ctx.setStrokeColor(BoardPalette.rgb(Theme.Hex.accentText, laser[index].alpha))
                ctx.setLineWidth(4)
                ctx.setLineCap(.round)
                ctx.move(to: screen(laser[index - 1].point))
                ctx.addLine(to: screen(laser[index].point))
                ctx.strokePath()
            }
        }
        chrome.setNeedsDisplay()
    }

    /// The laser's trail fades like a spring settling: (1 + ωt)·e^(−ωt).
    private static func fade(_ age: CFTimeInterval) -> CGFloat {
        let t = max(0, age) * 6
        return CGFloat((1 + t) * exp(-t))
    }

    // MARK: Selection geometry

    /// The box around the selection, and its turn when it is one item.
    private func selectionBox(_ selected: [SketchItem], frames: SketchRenderer.Frames) -> (box: CGRect, rotation: Double)? {
        guard let first = selected.first else { return nil }
        if selected.count == 1 { return (SketchRenderer.frame(of: first, frames: frames), first.rotation ?? 0) }
        return (selected.reduce(CGRect.null) { $0.union(SketchRenderer.outerFrame(of: $1, frames: frames)) }, 0)
    }

    private func selectionOutline(_ selected: [SketchItem], frames: SketchRenderer.Frames) -> [[CGPoint]] {
        guard let (box, rotation) = selectionBox(selected, frames: frames) else { return [] }
        if selected.count == 1, let line = selected.first, line.kind == .line || line.kind == .arrow { return [] }
        return [Self.corners(of: box).map { SketchRenderer.rotate($0, around: CGPoint(x: box.midX, y: box.midY), by: rotation) }]
    }

    private static func corners(of box: CGRect) -> [CGPoint] {
        [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)]
    }

    private enum Handle: Equatable {
        case corner(Int)
        case rotate
        case end(Int)
    }

    /// The handles the selection shows, in board points; none when any of it is locked.
    private func handles(_ selected: [SketchItem], frames: SketchRenderer.Frames) -> [(kind: Handle, point: CGPoint, round: Bool)] {
        guard !selected.isEmpty, !selected.contains(where: { $0.locked == true }), gesture == nil || isResizing,
              let (box, rotation) = selectionBox(selected, frames: frames) else { return [] }
        if selected.count == 1, let line = selected.first, line.kind == .line || line.kind == .arrow {
            let (a, b) = SketchRenderer.ends(of: line, frames: frames)
            return [(.end(0), a, true), (.end(1), b, true)]
        }
        let center = CGPoint(x: box.midX, y: box.midY)
        var handles = Self.corners(of: box).enumerated().map { (kind: Handle.corner($0.offset), point: SketchRenderer.rotate($0.element, around: center, by: rotation), round: false) }
        if !(selected.count == 1 && selected[0].kind == .frame) {
            handles.append((.rotate, SketchRenderer.rotate(CGPoint(x: box.midX, y: box.minY - 22 / zoom), around: center, by: rotation), true))
        }
        return handles
    }

    private var isResizing: Bool { if case .resize = gesture { true } else { false } }

    private func handle(at point: CGPoint) -> Handle? {
        let items = items
        let frames = resolver(items)
        let selected = items.filter { selection.contains($0.id) }
        return handles(selected, frames: frames).first { hypot($0.point.x - point.x, $0.point.y - point.y) <= 8 / zoom }?.kind
    }

    /// The topmost item under a point: anything above the frames, then the frames.
    func hit(at point: CGPoint, includeLocked: Bool = false) -> SketchItem? {
        let items = items
        let frames = resolver(items)
        let ordered = items.filter { $0.kind != .frame }.reversed() + items.filter { $0.kind == .frame }.reversed()
        return ordered.first { (includeLocked || $0.locked != true) && SketchRenderer.hits($0, at: point, tolerance: tolerance, frames: frames) }
    }

    /// The items selected with `item`: its whole group.
    private func members(of item: SketchItem) -> Set<UUID> {
        guard let group = item.group else { return [item.id] }
        return Set(items.filter { $0.group == group }.map(\.id))
    }

    /// The element an arrow end attaches to at a point: an item other than a line, or a card.
    private func element(at point: CGPoint, excluding id: UUID) -> UUID? {
        let items = items
        let shape = items.reversed().first { item in
            item.id != id && item.kind != .line && item.kind != .arrow && !item.isStroke
                && SketchRenderer.outerFrame(of: item) { _ in nil }.contains(point)
        }
        return shape?.id ?? cardAt(point)
    }

    // MARK: Pointer

    var cursor: NSCursor? {
        switch tool {
        case .select: nil
        case .hand: .openHand
        case .text: .iBeam
        default: .crosshair
        }
    }

    /// A press at a board point. Returns whether the sketch took it; `overCard` is whether a card
    /// is under it, which keeps plain clicks with the select tool for the card.
    func mouseDown(at point: CGPoint, event: NSEvent, overCard: Bool) -> Bool {
        finishEditing()
        let shift = event.modifierFlags.contains(.shift)
        switch tool {
        case .hand:
            return false
        case .select:
            if let handle = handle(at: point) {
                beginHandle(handle, at: point)
                return true
            }
            if let selected = hitSelection(at: point), !shift {
                if event.clickCount == 2 { beginEditing(selected, isNew: false) } else { beginMove(at: point) }
                return true
            }
            if overCard {
                selection = []
                return false
            }
            guard let item = hit(at: point) else {
                if !shift { selection = [] }
                return false
            }
            if event.clickCount == 2 {
                beginEditing(item, isNew: false)
                return true
            }
            let group = members(of: item)
            if shift {
                selection = selection.isSuperset(of: group) ? selection.subtracting(group) : selection.union(group)
                return true
            }
            if !selection.contains(item.id) { selection = group }
            beginMove(at: point)
            return true
        case .eraser:
            gesture = .erase
            erase(at: point)
            return true
        case .laser:
            gesture = .laser
            addLaser(point)
            return true
        case .text:
            if let item = hit(at: point), item.kind == .text {
                beginEditing(item, isNew: false)
            } else {
                var item = style.applied(to: SketchItem(worktree: worktree, kind: .text, points: [point], z: nextZ, organization: organization))
                item.points = [CGPoint(x: point.x, y: point.y - SketchRenderer.fontSize(item) * 0.6)]
                beginEditing(item, isNew: true)
            }
            return true
        case .pen, .highlighter, .arrow, .line, .geo, .frame:
            let kind: SketchItem.Kind = switch tool {
            case .pen: .pen
            case .highlighter: .highlighter
            case .arrow: .arrow
            case .line: .line
            case .frame: .frame
            default: style.geo
            }
            var item = style.applied(to: SketchItem(worktree: worktree, kind: kind, points: kind == .pen || kind == .highlighter ? [point] : [point, point],
                                                    z: kind == .frame ? lowestZ - 1 : nextZ, organization: organization))
            item.kind = kind
            if kind == .arrow || kind == .line { item.start = element(at: point, excluding: item.id) }
            selection = []
            draft = item
            gesture = .draw
            redrawChrome()
            return true
        }
    }

    /// The selected item under a point, or a point inside the selection's box.
    private func hitSelection(at point: CGPoint) -> SketchItem? {
        guard !selection.isEmpty else { return nil }
        let items = items
        let frames = resolver(items)
        let selected = items.filter { selection.contains($0.id) }
        if let item = selected.reversed().first(where: { SketchRenderer.hits($0, at: point, tolerance: tolerance, frames: frames) }) { return item }
        guard let (box, rotation) = selectionBox(selected, frames: frames), selected.count > 1 || selected.first.map({ $0.kind != .line && $0.kind != .arrow }) == true
        else { return nil }
        let local = SketchRenderer.rotate(point, around: CGPoint(x: box.midX, y: box.midY), by: -rotation)
        return box.contains(local) ? selected.first : nil
    }

    private var organization: UUID? { store.organizationID }
    private var nextZ: Double { (store.sketches(in: worktree).map(\.z).max() ?? 0) + 1 }
    private var lowestZ: Double { store.sketches(in: worktree).map(\.z).min() ?? 0 }

    private func beginMove(at point: CGPoint) {
        let items = items
        let selected = items.filter { selection.contains($0.id) && $0.locked != true }
        guard !selected.isEmpty else { return }
        // A frame carries what lies in it.
        var moving = Set(selected.map(\.id))
        for frame in selected where frame.kind == .frame {
            let box = frame.bounds.standardized
            for item in items where !moving.contains(item.id) && item.locked != true {
                let outer = SketchRenderer.outerFrame(of: item) { _ in nil }
                if box.contains(CGPoint(x: outer.midX, y: outer.midY)) { moving.insert(item.id) }
            }
        }
        gesture = .move(start: point, before: items.filter { moving.contains($0.id) }, moving: moving)
    }

    private func beginHandle(_ handle: Handle, at point: CGPoint) {
        let items = items
        let frames = resolver(items)
        let selected = items.filter { selection.contains($0.id) }
        guard let (box, rotation) = selectionBox(selected, frames: frames) else { return }
        switch handle {
        case .corner(let index):
            let corners = Self.corners(of: box)
            gesture = .resize(corner: corners[index], fixed: corners[(index + 2) % 4], box: box, rotation: rotation,
                              before: selected.map { detached($0, keeping: [], frames: frames) })
        case .rotate:
            let center = CGPoint(x: box.midX, y: box.midY)
            gesture = .rotate(center: center, start: atan2(point.y - center.y, point.x - center.x), before: selected)
        case .end(let index):
            if let line = selected.first { gesture = .endpoint(index: index, before: line) }
        }
    }

    /// A line or arrow with the ends attached to anything outside `keeping` let go, where they are now.
    private func detached(_ item: SketchItem, keeping: Set<UUID>, frames: SketchRenderer.Frames) -> SketchItem {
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

    func mouseDragged(to point: CGPoint, event: NSEvent) -> Bool {
        guard let gesture else { return false }
        let shift = event.modifierFlags.contains(.shift)
        switch gesture {
        case .draw:
            guard var item = draft else { return true }
            if item.isStroke {
                if let last = item.points.last, hypot(point.x - last.x, point.y - last.y) >= 1.5 / zoom { item.points.append(point) }
            } else {
                var end = point
                let start = item.points[0]
                if shift, item.kind == .line || item.kind == .arrow {
                    // Shift keeps a line to steps of 45°.
                    let angle = (atan2(end.y - start.y, end.x - start.x) / (.pi / 4)).rounded() * (.pi / 4)
                    let length = hypot(end.x - start.x, end.y - start.y)
                    end = CGPoint(x: start.x + length * cos(angle), y: start.y + length * sin(angle))
                } else if shift {
                    // Shift draws a square or a circle.
                    let side = max(abs(end.x - start.x), abs(end.y - start.y))
                    end = CGPoint(x: start.x + (end.x < start.x ? -side : side), y: start.y + (end.y < start.y ? -side : side))
                }
                item.points[1] = end
                if item.kind == .line || item.kind == .arrow { item.end = element(at: end, excluding: item.id) }
            }
            draft = item
        case .move(let start, let before, let moving):
            var delta = CGPoint(x: point.x - start.x, y: point.y - start.y)
            let frames = resolver(items)
            let box = before.filter { selection.contains($0.id) }.reduce(CGRect.null) { $0.union(SketchRenderer.outerFrame(of: $1, frames: frames)) }
            if !event.modifierFlags.contains(.command), !box.isNull {
                let snap = snapped(box.offsetBy(dx: delta.x, dy: delta.y), excluding: moving)
                delta.x += snap.offset.x
                delta.y += snap.offset.y
                guides = snap.guides
            } else {
                guides = []
            }
            for item in before { live[item.id] = detached(item, keeping: moving, frames: frames).moved(by: delta) }
        case .resize(let corner, let fixed, let box, let rotation, let before):
            let center = CGPoint(x: box.midX, y: box.midY)
            let local = SketchRenderer.rotate(point, around: center, by: -rotation)
            var sx = corner.x == fixed.x ? 1 : (local.x - fixed.x) / (corner.x - fixed.x)
            var sy = corner.y == fixed.y ? 1 : (local.y - fixed.y) / (corner.y - fixed.y)
            if shift || before.contains(where: { $0.kind == .text }) {
                let s = max(abs(sx), abs(sy))
                sx = sx < 0 ? -s : s
                sy = sy < 0 ? -s : s
            }
            let map = { (p: CGPoint) in CGPoint(x: fixed.x + (p.x - fixed.x) * sx, y: fixed.y + (p.y - fixed.y) * sy) }
            // A turned item keeps its fixed corner where it was on the board.
            let newBox = SketchRenderer.bounding(Self.corners(of: box).map(map))
            let before0 = SketchRenderer.rotate(fixed, around: center, by: rotation)
            let after0 = SketchRenderer.rotate(fixed, around: CGPoint(x: newBox.midX, y: newBox.midY), by: rotation)
            let shiftBy = CGPoint(x: before0.x - after0.x, y: before0.y - after0.y)
            for item in before {
                var resized = item
                if item.kind == .text {
                    resized.width = min(max(item.width * Double(abs(sx)), 0.5), 60)
                    let origin = map(item.points[0])
                    let size = SketchRenderer.frame(of: item) { _ in nil }.size
                    resized.points = [CGPoint(x: sx < 0 ? origin.x - size.width * abs(sx) : origin.x, y: sy < 0 ? origin.y - size.height * abs(sy) : origin.y)]
                } else {
                    resized.points = item.points.map(map)
                }
                live[item.id] = resized.moved(by: shiftBy)
            }
        case .rotate(let center, let start, let before):
            var delta = atan2(point.y - center.y, point.x - center.x) - start
            if shift { delta = (delta / (.pi / 12)).rounded() * (.pi / 12) }
            let frames = resolver(items)
            for item in before {
                if item.isStroke || item.kind == .line || item.kind == .arrow {
                    var turned = detached(item, keeping: [], frames: frames)
                    turned.points = turned.points.map { SketchRenderer.rotate($0, around: center, by: delta) }
                    live[item.id] = turned
                } else {
                    let box = SketchRenderer.frame(of: item, frames: frames)
                    let old = CGPoint(x: box.midX, y: box.midY)
                    let new = SketchRenderer.rotate(old, around: center, by: delta)
                    var turned = item.moved(by: CGPoint(x: new.x - old.x, y: new.y - old.y))
                    let angle = remainder((item.rotation ?? 0) + delta, 2 * .pi)
                    turned.rotation = abs(angle) < 0.0001 ? nil : angle
                    live[item.id] = turned
                }
            }
        case .endpoint(let index, let before):
            var item = live[before.id] ?? before
            let target = element(at: point, excluding: item.id)
            if index == 0 {
                item.points[0] = point
                item.start = target
            } else {
                item.points[item.points.count - 1] = point
                item.end = target
            }
            live[item.id] = item
        case .erase:
            erase(at: point)
        case .laser:
            addLaser(point)
            return true
        }
        redrawInk()
        redrawChrome()
        return true
    }

    func mouseUp(at point: CGPoint) -> Bool {
        guard let gesture else { return false }
        self.gesture = nil
        guides = []
        switch gesture {
        case .draw:
            guard var item = draft else { break }
            draft = nil
            if !item.isStroke {
                let (a, b) = (item.points[0], item.points[1])
                let tiny = abs(a.x - b.x) < 4 / zoom && abs(a.y - b.y) < 4 / zoom
                if tiny, item.kind == .line || item.kind == .arrow { break }
                if tiny {
                    // A click places a shape of a usual size.
                    let size = item.kind == .frame ? CGSize(width: 480, height: 320) : CGSize(width: 120, height: 120)
                    item.points = [CGPoint(x: a.x - size.width / 2, y: a.y - size.height / 2), CGPoint(x: a.x + size.width / 2, y: a.y + size.height / 2)]
                } else if item.isBox {
                    let box = SketchRenderer.bounding(item.points)
                    item.points = [box.origin, CGPoint(x: box.maxX, y: box.maxY)]
                }
            }
            commit([], [item])
            if !item.isStroke {
                selection = [item.id]
                controller?.sketchTool = .select
            }
        case .move(_, let before, _), .resize(_, _, _, _, let before), .rotate(_, _, let before):
            let after = before.map { live[$0.id] ?? $0 }
            live = [:]
            commit(before, after)
        case .endpoint(_, let before):
            let after = live[before.id] ?? before
            live = [:]
            commit([before], [after])
        case .erase:
            let gone = items.filter { erasing.contains($0.id) }
            erasing = []
            commit(gone, [])
        case .laser:
            break
        }
        redrawInk()
        redrawChrome()
        return true
    }

    /// Ends what the pointer was doing without saving it.
    func cancel() {
        finishEditing()
        gesture = nil
        draft = nil
        live = [:]
        erasing = []
        guides = []
        redrawInk()
        redrawChrome()
    }

    private func erase(at point: CGPoint) {
        guard let item = hit(at: point) else { return }
        erasing.formUnion(members(of: item))
        redrawInk()
    }

    private func addLaser(_ point: CGPoint) {
        laser.append((point, CACurrentMediaTime()))
        guard laserLink == nil, let view else { return redrawChrome() }
        let link = view.displayLink(target: self, selector: #selector(stepLaser))
        link.add(to: .main, forMode: .common)
        laserLink = link
    }

    @objc private func stepLaser() {
        let now = CACurrentMediaTime()
        laser.removeAll { Self.fade(now - $0.time) < 0.02 }
        if laser.isEmpty, case .laser = gesture {} else if laser.isEmpty {
            laserLink?.invalidate()
            laserLink = nil
        }
        redrawChrome()
    }

    /// Box selection from the board's marquee: items it touches, frames it holds, and `base`.
    func beginMarquee(adding: Bool) {
        marqueeBase = adding ? selection : []
        selection = marqueeBase
    }

    func marquee(_ rect: CGRect) {
        let items = items
        let frames = resolver(items)
        var picked = marqueeBase
        for item in items where item.locked != true {
            let outer = SketchRenderer.outerFrame(of: item, frames: frames)
            if item.kind == .frame ? rect.contains(outer) : rect.intersects(outer) { picked.formUnion(members(of: item)) }
        }
        selection = picked
    }

    /// Lines up a moving box with the edges and centers of the items and cards around it.
    private func snapped(_ box: CGRect, excluding: Set<UUID>) -> (offset: CGPoint, guides: [(CGPoint, CGPoint)]) {
        let items = items
        let frames = resolver(items)
        let targets = items.filter { !excluding.contains($0.id) }.map { SketchRenderer.outerFrame(of: $0, frames: frames) } + cardFrames()
        let limit = 6 / zoom
        var best: (x: (CGFloat, CGRect)?, y: (CGFloat, CGRect)?) = (nil, nil)
        for target in targets {
            for a in [box.minX, box.midX, box.maxX] {
                for b in [target.minX, target.midX, target.maxX] where abs(b - a) <= limit && abs(b - a) < abs(best.x?.0 ?? .infinity) {
                    best.x = (b - a, target)
                }
            }
            for a in [box.minY, box.midY, box.maxY] {
                for b in [target.minY, target.midY, target.maxY] where abs(b - a) <= limit && abs(b - a) < abs(best.y?.0 ?? .infinity) {
                    best.y = (b - a, target)
                }
            }
        }
        let offset = CGPoint(x: best.x?.0 ?? 0, y: best.y?.0 ?? 0)
        let moved = box.offsetBy(dx: offset.x, dy: offset.y)
        var guides: [(CGPoint, CGPoint)] = []
        if let (_, target) = best.x {
            let x = [moved.minX, moved.midX, moved.maxX].min { min(abs($0 - target.minX), abs($0 - target.midX), abs($0 - target.maxX)) < min(abs($1 - target.minX), abs($1 - target.midX), abs($1 - target.maxX)) } ?? moved.minX
            guides.append((CGPoint(x: x, y: min(moved.minY, target.minY)), CGPoint(x: x, y: max(moved.maxY, target.maxY))))
        }
        if let (_, target) = best.y {
            let y = [moved.minY, moved.midY, moved.maxY].min { min(abs($0 - target.minY), abs($0 - target.midY), abs($0 - target.maxY)) < min(abs($1 - target.minY), abs($1 - target.midY), abs($1 - target.maxY)) } ?? moved.minY
            guides.append((CGPoint(x: min(moved.minX, target.minX), y: y), CGPoint(x: max(moved.maxX, target.maxX), y: y)))
        }
        return (offset, guides)
    }

    // MARK: Changes

    private func commit(_ before: [SketchItem], _ after: [SketchItem]) {
        store.commitSketches(in: worktree, before: before, after: after)
        redrawInk()
    }

    private var selected: [SketchItem] { items.filter { selection.contains($0.id) } }
    private var unlockedSelection: [SketchItem] { selected.filter { $0.locked != true } }

    /// Applies a style change to the selection.
    func restyle(_ change: (inout SketchStyle) -> Void) {
        let before = unlockedSelection
        let after = before.map { item in
            var style = SketchStyle(item)
            change(&style)
            return style.applied(to: item)
        }
        commit(before, after)
    }

    func deleteSelection() {
        commit(unlockedSelection, [])
        selection = selection.intersection(Set(items.map(\.id)))
    }

    func selectAll() {
        selection = Set(items.map(\.id))
    }

    /// Copies of `items` placed `offset` away, with new ids, groups and attachments among themselves.
    private func copies(of items: [SketchItem], offset: CGFloat) -> [SketchItem] {
        var ids: [UUID: UUID] = [:]
        for item in items { ids[item.id] = UUID() }
        var groups: [UUID: UUID] = [:]
        for group in Set(items.compactMap(\.group)) { groups[group] = UUID() }
        let top = nextZ
        return items.sorted { $0.z < $1.z }.enumerated().map { index, item in
            SketchItem(id: ids[item.id]!, worktree: worktree, kind: item.kind, points: item.points.map { CGPoint(x: $0.x + offset, y: $0.y + offset) },
                       color: item.color, width: item.width, text: item.text, z: top + Double(index), organization: organization, rotation: item.rotation,
                       fill: item.fill, dash: item.dash, start: item.start.flatMap { ids[$0] }, end: item.end.flatMap { ids[$0] },
                       group: item.group.flatMap { groups[$0] }, locked: nil)
        }
    }

    func duplicate() {
        let frames = resolver(items)
        let originals = selected.map { detached($0, keeping: selection, frames: frames) }
        guard !originals.isEmpty else { return }
        let made = copies(of: originals, offset: 24)
        commit([], made)
        selection = Set(made.map(\.id))
    }

    func copy() -> Bool {
        let frames = resolver(items)
        let originals = selected.map { detached($0, keeping: selection, frames: frames) }
        guard !originals.isEmpty, let data = try? JSONEncoder().encode(originals) else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.declareTypes([Self.pasteboardType], owner: nil)
        pasteboard.setData(data, forType: Self.pasteboardType)
        pasteOffset = 0
        return true
    }

    /// Pastes copied items; false when the clipboard has none.
    func paste() -> Bool {
        guard let data = NSPasteboard.general.data(forType: Self.pasteboardType),
              let originals = try? JSONDecoder().decode([SketchItem].self, from: data), !originals.isEmpty else { return false }
        pasteOffset += 24
        let made = copies(of: originals.filter(\.isValid), offset: pasteOffset)
        commit([], made)
        selection = Set(made.map(\.id))
        return true
    }

    func undo() {
        cancel()
        store.undoSketch(in: worktree)
        selection = selection.intersection(Set(items.map(\.id)))
        redrawInk()
    }

    func redo() {
        cancel()
        store.redoSketch(in: worktree)
        redrawInk()
    }

    /// Puts the selection in a group of its own, or takes it out of its groups.
    func group(_ on: Bool) {
        let before = unlockedSelection
        guard on ? before.count > 1 : before.contains(where: { $0.group != nil }) else { return }
        let group = UUID()
        commit(before, before.map { var item = $0; item.group = on ? group : nil; return item })
    }

    /// Locks the selection, or unlocks it when all of it is locked.
    func toggleLock() {
        let before = selected
        let lock = before.contains { $0.locked != true }
        commit(before, before.map { var item = $0; item.locked = lock ? true : nil; return item })
        redrawChrome()
    }

    /// Brings the selection above everything else, or sends it below.
    func reorder(toFront: Bool) {
        let before = unlockedSelection.sorted { $0.z < $1.z }
        guard !before.isEmpty else { return }
        let base = toFront ? nextZ : lowestZ - Double(before.count)
        commit(before, before.enumerated().map { var item = $1; item.z = base + Double($0); return item })
    }

    // MARK: Keys

    /// A key pressed on the board with nothing focused; returns whether the sketch used it.
    func keyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch event.keyCode {
        case 51, 117:  // Delete, Forward Delete
            guard !selection.isEmpty else { return false }
            deleteSelection()
            return true
        case 53:  // Escape
            if gesture != nil || editing != nil {
                cancel()
            } else if !selection.isEmpty {
                selection = []
            } else if tool != .select {
                controller?.sketchTool = .select
            } else {
                return false
            }
            return true
        default:
            break
        }
        guard flags.subtracting(.shift).isEmpty, let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        let shift = flags.contains(.shift)
        let tools: [String: SketchTool] = ["v": .select, "h": .hand, "p": .pen, "d": shift ? .highlighter : .pen, "e": .eraser, "k": .laser,
                                           "a": .arrow, "l": .line, "t": .text, "r": .geo, "o": .geo, "f": .frame]
        if let picked = tools[key] {
            if key == "r" { controller?.sketchStyle.geo = .rect }
            if key == "o" { controller?.sketchStyle.geo = .ellipse }
            controller?.sketchTool = picked
            return true
        }
        switch key {
        case "]": reorder(toFront: true)
        case "[": reorder(toFront: false)
        default: return false
        }
        return true
    }

    /// A key with Command; returns whether the sketch used it.
    func keyEquivalent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch (flags, key) {
        case ([.command], "z"): undo()
        case ([.command, .shift], "z"): redo()
        case ([.command], "a"): selectAll()
        case ([.command], "d") where !selection.isEmpty: duplicate()
        case ([.command], "c") where !selection.isEmpty: return copy()
        case ([.command], "x") where !selection.isEmpty:
            guard copy() else { return false }
            deleteSelection()
        case ([.command], "v"): return paste()
        case ([.command], "g") where !selection.isEmpty: group(true)
        case ([.command, .shift], "g") where !selection.isEmpty: group(false)
        case ([.command, .shift], "l") where !selection.isEmpty: toggleLock()
        default: return false
        }
        return true
    }

    // MARK: Text

    /// Writes on an item: a label's text, a shape's or arrow's label, a frame's name.
    private func beginEditing(_ item: SketchItem, isNew: Bool) {
        guard item.locked != true, !item.isStroke, let view else { return }
        finishEditing()
        let field = NSTextField(string: item.text)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.delegate = self
        field.textColor = NSColor(cgColor: BoardPalette.rgb(SketchRenderer.hex(item.color))) ?? .white
        field.placeholderString = item.kind == .frame ? L("Frame") : nil
        editing = (item, isNew)
        if isNew { live[item.id] = item }
        editor = field
        view.addSubview(field)
        placeEditor()
        view.window?.makeFirstResponder(field)
        selection = isNew ? [] : [item.id]
        redrawInk()
    }

    /// Keeps the text field on its item as the camera moves and the text grows.
    private func placeEditor() {
        guard let field = editor, let (stored, _) = editing else { return }
        var item = live[stored.id] ?? item(stored.id) ?? stored
        item.text = field.stringValue
        let frames = resolver(items)
        let size = item.kind == .frame ? 14 : SketchRenderer.fontSize(item)
        let box: CGRect
        switch item.kind {
        case .text:
            let measured = SketchRenderer.textSize(item.text.isEmpty ? "M" : item.text, size: size, width: nil)
            box = CGRect(origin: item.points[0], size: CGSize(width: measured.width + size, height: measured.height))
        case .frame:
            box = SketchRenderer.nameRect(of: item).insetBy(dx: 0, dy: 0)
        case .line, .arrow:
            let (a, b) = SketchRenderer.ends(of: item, frames: frames)
            let measured = SketchRenderer.textSize(item.text.isEmpty ? "M" : item.text, size: size, width: nil)
            box = CGRect(x: (a.x + b.x) / 2 - measured.width / 2 - size, y: (a.y + b.y) / 2 - measured.height / 2, width: measured.width + size * 2, height: measured.height)
        default:
            let frame = SketchRenderer.frame(of: item, frames: frames)
            let width = max(frame.width - 16, 20)
            let measured = SketchRenderer.textSize(item.text.isEmpty ? "M" : item.text, size: size, width: width)
            box = CGRect(x: frame.midX - width / 2, y: frame.midY - measured.height / 2, width: width, height: measured.height)
        }
        field.font = Theme.Font.hand(size: size * zoom)
        field.alignment = item.isBox && item.kind != .frame ? .center : .left
        field.frame = CGRect(x: box.minX * zoom + pan.x, y: box.minY * zoom + pan.y, width: box.width * zoom + 4, height: box.height * zoom + 4)
    }

    func controlTextDidChange(_ obj: Notification) { placeEditor() }

    func controlTextDidEndEditing(_ obj: Notification) { finishEditing() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            view?.window?.makeFirstResponder(view)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            finishEditing(commit: false)
            return true
        default:
            return false
        }
    }

    /// Saves the text being written; an emptied label goes away.
    func finishEditing(commit save: Bool = true) {
        guard let (stored, isNew) = editing, let field = editor else { return }
        editing = nil
        editor = nil
        field.delegate = nil
        field.removeFromSuperview()
        live[stored.id] = nil
        let old = isNew ? nil : (item(stored.id) ?? stored)
        var item = old ?? stored
        if save { item.text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
        if view?.window?.firstResponder == nil || view?.window?.firstResponder === field.currentEditor() { view?.window?.makeFirstResponder(view) }
        if item.kind == .text, item.text.isEmpty {
            if let old { commit([old], []) }
        } else if save {
            commit(old.map { [$0] } ?? [], [item])
            if isNew { selection = [item.id] }
        }
        if isNew, item.kind == .text { controller?.sketchTool = .select }
        redrawInk()
    }
}
