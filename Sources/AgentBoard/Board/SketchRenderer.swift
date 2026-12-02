import AppKit
import Orchestration

/// Draws what the user sketched on a board into any Core Graphics context whose coordinates are
/// board points with y down: the board's sketch layer, or an offscreen picture of the board.
enum SketchRenderer {
    /// Where an element (a card, or another sketch item) is now, for the arrows attached to it.
    typealias Frames = (UUID) -> CGRect?

    /// Line widths of the sizes S, M, L and XL.
    static let sizes: [Double] = [2, 3.5, 5, 8]

    static func hex(_ color: String) -> UInt32 {
        switch color {
        case "muted": Theme.Hex.inkMuted
        case "accent": Theme.Hex.accentText
        case "deep": Theme.Hex.deep
        case "you": Theme.Hex.you
        default: Theme.Hex.ink
        }
    }

    /// A solid fill in the item's color, and the text that reads on it.
    private static func solid(_ color: String) -> (fill: UInt32, text: UInt32) {
        switch color {
        case "accent": (Theme.Hex.accent, Theme.Hex.white)
        case "you": (Theme.Hex.you, Theme.Hex.onYou)
        default: (hex(color), Theme.Hex.paper)
        }
    }

    static func fontSize(_ item: SketchItem) -> CGFloat { 10 + item.width * 4 }

    // MARK: Geometry

    /// The ends of a line or arrow; an attached end sits on the edge of what it is attached to.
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

    /// Where the way from the rect's center toward `target` leaves the rect, a little outside it.
    static func edge(of rect: CGRect, from center: CGPoint, toward target: CGPoint) -> CGPoint {
        let dx = target.x - center.x, dy = target.y - center.y
        guard dx != 0 || dy != 0 else { return center }
        let gap: CGFloat = 6
        let sx = dx == 0 ? CGFloat.infinity : (rect.width / 2 + gap) / abs(dx)
        let sy = dy == 0 ? CGFloat.infinity : (rect.height / 2 + gap) / abs(dy)
        let s = min(sx, sy, 1)
        return CGPoint(x: center.x + dx * s, y: center.y + dy * s)
    }

    /// The item's box before rotation: a label's measured text, a line's two ends.
    static func frame(of item: SketchItem, frames: Frames) -> CGRect {
        switch item.kind {
        case .text:
            let origin = item.points.first ?? .zero
            return CGRect(origin: origin, size: textSize(item.text.isEmpty ? "M" : item.text, size: fontSize(item), width: nil))
        case .line, .arrow:
            let (a, b) = ends(of: item, frames: frames)
            return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        default:
            return item.bounds.standardized
        }
    }

    /// The upright box around the item as drawn, rotation included.
    static func outerFrame(of item: SketchItem, frames: Frames) -> CGRect {
        let box = frame(of: item, frames: frames)
        guard let rotation = item.rotation, rotation != 0 else { return box }
        let corners = [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)]
        return bounding(corners.map { rotate($0, around: CGPoint(x: box.midX, y: box.midY), by: rotation) })
    }

    static func bounding(_ points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .null }
        return points.reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    static func rotate(_ point: CGPoint, around center: CGPoint, by angle: Double) -> CGPoint {
        let c = cos(angle), s = sin(angle), dx = point.x - center.x, dy = point.y - center.y
        return CGPoint(x: center.x + dx * c - dy * s, y: center.y + dx * s + dy * c)
    }

    /// A board point in the item's unrotated space.
    static func local(_ point: CGPoint, of item: SketchItem, frames: Frames) -> CGPoint {
        guard let rotation = item.rotation, rotation != 0 else { return point }
        let box = frame(of: item, frames: frames)
        return rotate(point, around: CGPoint(x: box.midX, y: box.midY), by: -rotation)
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

    /// The item's line in its unrotated space; empty for a label.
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

    /// A freehand line through `points`, rounded through the midpoints between them.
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

    static func textSize(_ text: String, size: CGFloat, width: CGFloat?) -> CGSize {
        let rect = attributed(text, size: size, color: Theme.Hex.ink, centered: width != nil)
            .boundingRect(with: CGSize(width: width ?? 100_000, height: 100_000), options: [.usesLineFragmentOrigin, .usesFontLeading])
        return CGSize(width: ceil(rect.width) + 2, height: ceil(rect.height))
    }

    static func attributed(_ text: String, size: CGFloat, color: UInt32, centered: Bool) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = centered ? .center : .left
        return NSAttributedString(string: text, attributes: [
            .font: Theme.Font.hand(size: size), .foregroundColor: NSColor(cgColor: BoardPalette.rgb(color)) ?? .white, .paragraphStyle: paragraph,
        ])
    }

    /// A frame's name, above its top left corner.
    static func nameRect(of item: SketchItem) -> CGRect {
        let box = item.bounds.standardized
        let size = textSize(item.text.isEmpty ? " " : item.text, size: 14, width: nil)
        return CGRect(x: box.minX, y: box.minY - size.height - 4, width: max(size.width, 40), height: size.height)
    }

    // MARK: Drawing

    /// Draws `items` (frames first, then by `z`); `hiding` leaves out the text being edited.
    static func draw(_ items: [SketchItem], in ctx: CGContext, frames: Frames, hiding: UUID? = nil, faded: Set<UUID> = []) {
        let ordered = items.sorted { ($0.kind == .frame ? 0 : 1, $0.z) < ($1.kind == .frame ? 0 : 1, $1.z) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        defer { NSGraphicsContext.restoreGraphicsState() }
        for item in ordered {
            ctx.saveGState()
            if faded.contains(item.id) { ctx.setAlpha(0.3) }
            draw(item, in: ctx, frames: frames, showText: item.id != hiding)
            ctx.restoreGState()
        }
    }

    private static func draw(_ item: SketchItem, in ctx: CGContext, frames: Frames, showText: Bool) {
        let box = frame(of: item, frames: frames)
        if let rotation = item.rotation, rotation != 0 {
            ctx.translateBy(x: box.midX, y: box.midY)
            ctx.rotate(by: rotation)
            ctx.translateBy(x: -box.midX, y: -box.midY)
        }
        let color = hex(item.color)
        if item.kind == .frame {
            ctx.addPath(path(of: item, frames: frames))
            ctx.setFillColor(BoardPalette.rgb(Theme.Hex.paper, 0.55))
            ctx.fillPath()
            if showText {
                attributed(item.text.isEmpty ? L("Frame") : item.text, size: 14, color: Theme.Hex.inkMuted, centered: false).draw(in: nameRect(of: item))
            }
            return
        }
        if item.kind == .text {
            if showText { attributed(item.text, size: fontSize(item), color: color, centered: false).draw(in: box.insetBy(dx: -2, dy: 0)) }
            return
        }
        var line = path(of: item, frames: frames)
        if item.dash == "draw" { line = wobbly(line, seed: item.id.uuidString.utf8.reduce(0) { $0 + Int($1) }, amplitude: max(1, item.width * 0.5)) }
        if item.isBox, let fill = item.fill {
            ctx.addPath(line)
            ctx.setFillColor(fill == "solid" ? BoardPalette.rgb(solid(item.color).fill) : BoardPalette.rgb(color, 0.22))
            ctx.fillPath()
        }
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let width = item.kind == .highlighter ? item.width * 5 : item.width
        ctx.setLineWidth(width)
        ctx.setStrokeColor(BoardPalette.rgb(color, item.kind == .highlighter ? 0.4 : 1))
        switch item.dash {
        case "dashed": ctx.setLineDash(phase: 0, lengths: [width * 3, width * 2.5])
        case "dotted": ctx.setLineDash(phase: 0, lengths: [0, width * 2.2])
        default: break
        }
        ctx.addPath(line)
        ctx.strokePath()
        ctx.setLineDash(phase: 0, lengths: [])
        guard showText, !item.text.isEmpty else { return }
        let size = fontSize(item)
        if item.isBox {
            let textColor = item.fill == "solid" ? solid(item.color).text : color
            let width = max(box.width - 16, 20)
            let measured = textSize(item.text, size: size, width: width)
            attributed(item.text, size: size, color: textColor, centered: true)
                .draw(with: CGRect(x: box.midX - width / 2, y: box.midY - measured.height / 2, width: width, height: measured.height),
                      options: [.usesLineFragmentOrigin, .usesFontLeading])
        } else if item.kind == .arrow || item.kind == .line {
            let (a, b) = ends(of: item, frames: frames)
            let measured = textSize(item.text, size: size, width: nil)
            let rect = CGRect(x: (a.x + b.x) / 2 - measured.width / 2, y: (a.y + b.y) / 2 - measured.height / 2, width: measured.width, height: measured.height)
            ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: -6, dy: -2), cornerWidth: 6, cornerHeight: 6, transform: nil))
            ctx.setFillColor(BoardPalette.rgb(Theme.Hex.canvas))
            ctx.fillPath()
            attributed(item.text, size: size, color: color, centered: false).draw(in: rect)
        }
    }

    /// The items as a picture `scale` pixels per board point, framing `rect` (their extent by default).
    static func image(of items: [SketchItem], frames: Frames, rect: CGRect? = nil, scale: CGFloat = 2) -> CGImage? {
        let area = (rect ?? items.reduce(CGRect.null) { $0.union(outerFrame(of: $1, frames: frames)) }).insetBy(dx: -8, dy: -8)
        guard !area.isNull, area.width > 0, area.height > 0,
              let ctx = CGContext(data: nil, width: Int(area.width * scale), height: Int(area.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Board points, y down.
        ctx.translateBy(x: 0, y: area.height * scale)
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -area.minX, y: -area.minY)
        draw(items, in: ctx, frames: frames)
        return ctx.makeImage()
    }

    // MARK: Hit testing

    /// Whether `point` touches the item, within `tolerance` board points.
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
