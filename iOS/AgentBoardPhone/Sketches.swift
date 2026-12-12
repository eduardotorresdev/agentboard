import SwiftUI
import UIKit

/// A freehand stroke, shape, arrow, label or frame drawn on the board, under the cards.
/// Mirrors `SketchItem` (Sources/Orchestration/Sketch.swift); unknown keys are dropped.
struct SketchItem: Codable, Identifiable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case pen, highlighter, rect, ellipse, diamond, triangle, star, line, arrow, text, frame
    }

    let id: UUID
    let worktree: String
    var kind: Kind
    /// A stroke's polyline; a shape, line, arrow or frame's two corners; a label's top left corner.
    var points: [CGPoint]
    /// A palette name: ink, muted, accent, deep, you.
    var color: String
    /// The line width in board points; a label's font size.
    var width: Double
    var text: String
    var z: Double
    var organization: UUID?
    var rotation: Double?
    var fill: String?
    var dash: String?
    var start: UUID?
    var end: UUID?
    var group: UUID?
    var locked: Bool?

    var isBox: Bool { [.rect, .ellipse, .diamond, .triangle, .star, .frame].contains(kind) }

    var bounds: CGRect {
        guard let first = points.first else { return .null }
        return points.dropFirst().reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
    }
}

/// Draws sketches into a Core Graphics context in board points, y down: the Mac's
/// SketchRenderer (Sources/AgentBoard/Board/SketchRenderer.swift) with UIKit text.
enum SketchRenderer {
    /// Where an element (a card, or another sketch item) is now, for the arrows attached to it.
    typealias Frames = (UUID) -> CGRect?

    static func hex(_ color: String) -> UInt32 {
        switch color {
        case "muted": Theme.Hex.inkMuted
        case "accent": Theme.Hex.accentText
        case "deep": Theme.Hex.deep
        case "you": Theme.Hex.you
        default: Theme.Hex.ink
        }
    }

    private static func solid(_ color: String) -> (fill: UInt32, text: UInt32) {
        switch color {
        case "accent": (Theme.Hex.accent, Theme.Hex.white)
        case "you": (Theme.Hex.you, Theme.Hex.onYou)
        default: (hex(color), Theme.Hex.paper)
        }
    }

    static func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    static func fontSize(_ item: SketchItem) -> CGFloat { 10 + item.width * 4 }

    // MARK: Geometry

    static func ends(of item: SketchItem, frames: Frames) -> (CGPoint, CGPoint) {
        var a = item.points.first ?? .zero, b = item.points.last ?? a
        let start = item.start.flatMap(frames), end = item.end.flatMap(frames)
        if let start { a = CGPoint(x: start.midX, y: start.midY) }
        if let end { b = CGPoint(x: end.midX, y: end.midY) }
        let (rawA, rawB) = (a, b)
        if let start { a = edge(of: start, from: rawA, toward: rawB) }
        if let end { b = edge(of: end, from: rawB, toward: rawA) }
        return (a, b)
    }

    static func edge(of rect: CGRect, from center: CGPoint, toward target: CGPoint) -> CGPoint {
        let dx = target.x - center.x, dy = target.y - center.y
        guard dx != 0 || dy != 0 else { return center }
        let gap: CGFloat = 6
        let sx = dx == 0 ? CGFloat.infinity : (rect.width / 2 + gap) / abs(dx)
        let sy = dy == 0 ? CGFloat.infinity : (rect.height / 2 + gap) / abs(dy)
        let s = min(sx, sy, 1)
        return CGPoint(x: center.x + dx * s, y: center.y + dy * s)
    }

    static func frame(of item: SketchItem, frames: Frames) -> CGRect {
        switch item.kind {
        case .text:
            return CGRect(origin: item.points.first ?? .zero, size: textSize(item.text.isEmpty ? "M" : item.text, size: fontSize(item), width: nil))
        case .line, .arrow:
            let (a, b) = ends(of: item, frames: frames)
            return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        default:
            return item.bounds.standardized
        }
    }

    /// The upright box around the item as drawn, rotation and a frame's name included.
    static func outerFrame(of item: SketchItem, frames: Frames) -> CGRect {
        var box = frame(of: item, frames: frames)
        if item.kind == .frame { box = box.union(nameRect(of: item)) }
        guard let rotation = item.rotation, rotation != 0 else { return box }
        let corners = [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)]
        let center = CGPoint(x: box.midX, y: box.midY)
        return corners.map { rotate($0, around: center, by: rotation) }
            .reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    static func rotate(_ point: CGPoint, around center: CGPoint, by angle: Double) -> CGPoint {
        let c = cos(angle), s = sin(angle), dx = point.x - center.x, dy = point.y - center.y
        return CGPoint(x: center.x + dx * c - dy * s, y: center.y + dx * s + dy * c)
    }

    private static func polygon(_ kind: SketchItem.Kind, in box: CGRect) -> [CGPoint] {
        switch kind {
        case .diamond:
            return [CGPoint(x: box.midX, y: box.minY), CGPoint(x: box.maxX, y: box.midY), CGPoint(x: box.midX, y: box.maxY), CGPoint(x: box.minX, y: box.midY)]
        case .triangle:
            return [CGPoint(x: box.midX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)]
        default:  // star
            return (0..<10).map { index in
                let angle = -Double.pi / 2 + Double(index) * .pi / 5
                let radius = index.isMultiple(of: 2) ? 1.0 : 0.42
                return CGPoint(x: box.midX + box.width / 2 * radius * cos(angle), y: box.midY + box.height / 2 * radius * sin(angle))
            }
        }
    }

    static func path(of item: SketchItem, frames: Frames) -> CGPath {
        let path = CGMutablePath()
        let box = item.bounds.standardized
        switch item.kind {
        case .pen, .highlighter:
            smooth(item.points, into: path)
        case .rect, .frame:
            let corner = min(8, box.width / 2, box.height / 2)
            path.addRoundedRect(in: box, cornerWidth: corner, cornerHeight: corner)
        case .ellipse:
            path.addEllipse(in: box)
        case .diamond, .triangle, .star:
            path.addLines(between: polygon(item.kind, in: box))
            path.closeSubpath()
        case .line, .arrow:
            let (a, b) = ends(of: item, frames: frames)
            path.move(to: a)
            path.addLine(to: b)
            if item.kind == .arrow, a != b {
                let angle = atan2(b.y - a.y, b.x - a.x), length = max(12, item.width * 4)
                for side in [-1.0, 1.0] {
                    path.move(to: b)
                    path.addLine(to: CGPoint(x: b.x - length * cos(angle + side * 0.5), y: b.y - length * sin(angle + side * 0.5)))
                }
            }
        case .text:
            break
        }
        return path
    }

    private static func smooth(_ points: [CGPoint], into path: CGMutablePath) {
        guard let first = points.first else { return }
        path.move(to: first)
        guard points.count > 2 else {
            path.addLine(to: points.count == 1 ? CGPoint(x: first.x + 0.01, y: first.y) : points[1])
            return
        }
        for index in 1..<points.count - 1 {
            let mid = CGPoint(x: (points[index].x + points[index + 1].x) / 2, y: (points[index].y + points[index + 1].y) / 2)
            path.addQuadCurve(to: mid, control: points[index])
        }
        path.addLine(to: points[points.count - 1])
    }

    /// The path as hand-drawn: every stretch wobbles a little, the same way each time.
    private static func wobbly(_ path: CGPath, seed: Int, amplitude: CGFloat) -> CGPath {
        var lines: [[CGPoint]] = []
        var current = CGPoint.zero
        path.applyWithBlock { element in
            let e = element.pointee
            func add(_ point: CGPoint) {
                let steps = max(1, Int(hypot(point.x - current.x, point.y - current.y) / 14))
                for step in 1...steps {
                    let t = CGFloat(step) / CGFloat(steps)
                    lines[lines.count - 1].append(CGPoint(x: current.x + (point.x - current.x) * t, y: current.y + (point.y - current.y) * t))
                }
                current = point
            }
            func curve(_ at: (CGFloat) -> CGPoint) {
                for step in 1...8 { lines[lines.count - 1].append(at(CGFloat(step) / 8)) }
            }
            switch e.type {
            case .moveToPoint:
                current = e.points[0]
                lines.append([current])
            case .addLineToPoint:
                add(e.points[0])
            case .addQuadCurveToPoint:
                let (p0, c, p1) = (current, e.points[0], e.points[1])
                curve { t in CGPoint(x: (1 - t) * (1 - t) * p0.x + 2 * (1 - t) * t * c.x + t * t * p1.x,
                                     y: (1 - t) * (1 - t) * p0.y + 2 * (1 - t) * t * c.y + t * t * p1.y) }
                current = p1
            case .addCurveToPoint:
                let (p0, c0, c1, p1) = (current, e.points[0], e.points[1], e.points[2])
                curve { t in
                    let u = 1 - t
                    return CGPoint(x: u * u * u * p0.x + 3 * u * u * t * c0.x + 3 * u * t * t * c1.x + t * t * t * p1.x,
                                   y: u * u * u * p0.y + 3 * u * u * t * c0.y + 3 * u * t * t * c1.y + t * t * t * p1.y)
                }
                current = p1
            case .closeSubpath:
                if let first = lines.last?.first { add(first) }
            @unknown default:
                break
            }
        }
        let out = CGMutablePath()
        var index = Double(seed % 997)
        for line in lines {
            let shaken = line.map { point -> CGPoint in
                index += 1
                return CGPoint(x: point.x + amplitude * sin(index * 1.7), y: point.y + amplitude * cos(index * 2.3))
            }
            smooth(shaken, into: out)
        }
        return out
    }

    // MARK: Text

    static func font(size: CGFloat) -> UIFont {
        _ = Theme.Font.hand(size: size)  // registers the faces
        return UIFont(name: "BoardHand-Regular", size: size) ?? .systemFont(ofSize: size)
    }

    static func textSize(_ text: String, size: CGFloat, width: CGFloat?) -> CGSize {
        let rect = attributed(text, size: size, color: Theme.Hex.ink, centered: width != nil)
            .boundingRect(with: CGSize(width: width ?? 100_000, height: 100_000), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        return CGSize(width: ceil(rect.width) + 2, height: ceil(rect.height))
    }

    static func attributed(_ text: String, size: CGFloat, color: UInt32, centered: Bool) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = centered ? .center : .left
        return NSAttributedString(string: text, attributes: [
            .font: font(size: size), .foregroundColor: UIColor(cgColor: rgb(color)), .paragraphStyle: paragraph,
        ])
    }

    static func nameRect(of item: SketchItem) -> CGRect {
        let box = item.bounds.standardized
        let size = textSize(item.text.isEmpty ? " " : item.text, size: 14, width: nil)
        return CGRect(x: box.minX, y: box.minY - size.height - 4, width: max(size.width, 40), height: size.height)
    }

    // MARK: Drawing

    /// Draws `items`, frames first, then by `z`.
    static func draw(_ items: [SketchItem], in ctx: CGContext, frames: Frames) {
        let ordered = items.sorted { ($0.kind == .frame ? 0 : 1, $0.z) < ($1.kind == .frame ? 0 : 1, $1.z) }
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }
        for item in ordered {
            ctx.saveGState()
            draw(item, in: ctx, frames: frames)
            ctx.restoreGState()
        }
    }

    private static func draw(_ item: SketchItem, in ctx: CGContext, frames: Frames) {
        let box = frame(of: item, frames: frames)
        if let rotation = item.rotation, rotation != 0 {
            ctx.translateBy(x: box.midX, y: box.midY)
            ctx.rotate(by: rotation)
            ctx.translateBy(x: -box.midX, y: -box.midY)
        }
        let color = hex(item.color)
        if item.kind == .frame {
            ctx.addPath(path(of: item, frames: frames))
            ctx.setFillColor(rgb(Theme.Hex.paper, 0.55))
            ctx.fillPath()
            attributed(item.text.isEmpty ? "Frame" : item.text, size: 14, color: Theme.Hex.inkMuted, centered: false).draw(in: nameRect(of: item))
            return
        }
        if item.kind == .text {
            attributed(item.text, size: fontSize(item), color: color, centered: false).draw(in: box.insetBy(dx: -2, dy: 0))
            return
        }
        var line = path(of: item, frames: frames)
        if item.dash == "draw" { line = wobbly(line, seed: item.id.uuidString.utf8.reduce(0) { $0 + Int($1) }, amplitude: max(1, item.width * 0.5)) }
        if item.isBox, let fill = item.fill {
            ctx.addPath(line)
            ctx.setFillColor(fill == "solid" ? rgb(solid(item.color).fill) : rgb(color, 0.22))
            ctx.fillPath()
        }
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let width = item.kind == .highlighter ? item.width * 5 : item.width
        ctx.setLineWidth(width)
        ctx.setStrokeColor(rgb(color, item.kind == .highlighter ? 0.4 : 1))
        switch item.dash {
        case "dashed": ctx.setLineDash(phase: 0, lengths: [width * 3, width * 2.5])
        case "dotted": ctx.setLineDash(phase: 0, lengths: [0, width * 2.2])
        default: break
        }
        ctx.addPath(line)
        ctx.strokePath()
        ctx.setLineDash(phase: 0, lengths: [])
        guard !item.text.isEmpty else { return }
        let size = fontSize(item)
        if item.isBox {
            let textColor = item.fill == "solid" ? solid(item.color).text : color
            let width = max(box.width - 16, 20)
            let measured = textSize(item.text, size: size, width: width)
            attributed(item.text, size: size, color: textColor, centered: true)
                .draw(with: CGRect(x: box.midX - width / 2, y: box.midY - measured.height / 2, width: width, height: measured.height),
                      options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        } else if item.kind == .arrow || item.kind == .line {
            let (a, b) = ends(of: item, frames: frames)
            let measured = textSize(item.text, size: size, width: nil)
            let rect = CGRect(x: (a.x + b.x) / 2 - measured.width / 2, y: (a.y + b.y) / 2 - measured.height / 2, width: measured.width, height: measured.height)
            ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: -6, dy: -2), cornerWidth: 6, cornerHeight: 6, transform: nil))
            ctx.setFillColor(rgb(Theme.Hex.canvas))
            ctx.fillPath()
            attributed(item.text, size: size, color: color, centered: false).draw(in: rect)
        }
    }
}

/// The board's sketches as one layer in board points, under the cards.
struct SketchLayer: View {
    let items: [SketchItem]
    let frames: SketchRenderer.Frames

    var body: some View {
        let extent = items.reduce(CGRect.null) { $0.union(SketchRenderer.outerFrame(of: $1, frames: frames)) }.insetBy(dx: -16, dy: -16)
        if !items.isEmpty, !extent.isNull {
            Canvas { context, _ in
                context.withCGContext { ctx in
                    ctx.translateBy(x: -extent.minX, y: -extent.minY)
                    SketchRenderer.draw(items, in: ctx, frames: frames)
                }
            }
            .frame(width: extent.width, height: extent.height)
            .position(x: extent.midX, y: extent.midY)
            .allowsHitTesting(false)
        }
    }
}
