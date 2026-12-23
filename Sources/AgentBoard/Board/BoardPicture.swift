import AppKit
import Connections
import Orchestration
import UniformTypeIdentifiers

/// `board_screenshot`: a picture of a board, drawn offscreen from what the core lists, so it works
/// for any board, shown or not. A schematic, not the live cards: terminals, pages and simulators
/// only draw while on screen. Each card is its frame with its name and kind, a picture shows its
/// pixels, a post-it its text; lines join connected elements and the sketches sit under the cards.
enum BoardPicture {
    struct Element {
        let id: UUID
        let name: String
        let kind: String
        let frame: CGRect
    }

    static let defaultMaxWidth: CGFloat = 1600
    /// The tallest picture, whatever the width: a long board shrinks instead.
    static let maximumHeight: CGFloat = 4000
    /// Around what is framed, in board points.
    static let margin: CGFloat = 40

    /// The board in `area` (board points) at `scale` pixels per point.
    static func image(of elements: [Element], links: [(a: UUID, b: UUID, ties: [CGPoint])], sketches: [SketchItem], text: [UUID: String] = [:],
                      pictures: (UUID) -> CGImage? = { _ in nil }, area: CGRect, scale: CGFloat) -> CGImage? {
        let width = Int((area.width * scale).rounded()), height = Int((area.height * scale).rounded())
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(BoardPalette.rgb(Theme.Hex.canvas))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Board points, y down.
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -area.minX, y: -area.minY)

        let frames = Dictionary(elements.map { ($0.id, $0.frame) }, uniquingKeysWith: { a, _ in a })
        var sketchFrames = frames
        for item in sketches { sketchFrames[item.id] = SketchRenderer.outerFrame(of: item) { _ in nil } }
        SketchRenderer.draw(sketches, in: ctx, frames: { sketchFrames[$0] })

        ctx.setStrokeColor(BoardPalette.rgb(Theme.Hex.faint))
        ctx.setLineWidth(2)
        for (a, b, ties) in links {
            guard let a = frames[a], let b = frames[b] else { continue }
            ctx.move(to: CGPoint(x: a.midX, y: a.midY))
            for point in ties + [CGPoint(x: b.midX, y: b.midY)] { ctx.addLine(to: point) }
        }
        ctx.strokePath()
        ctx.setFillColor(BoardPalette.rgb(Theme.Hex.inkMuted))
        for point in links.flatMap(\.ties) { ctx.fillEllipse(in: CGRect(x: point.x - 6, y: point.y - 6, width: 12, height: 12)) }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        defer { NSGraphicsContext.restoreGraphicsState() }
        for element in elements { draw(element, text: text[element.id], picture: pictures(element.id), in: ctx) }
        return ctx.makeImage()
    }

    private static func draw(_ element: Element, text: String?, picture: CGImage?, in ctx: CGContext) {
        let frame = element.frame
        let shape = CGPath(roundedRect: frame, cornerWidth: CardMetrics.radius, cornerHeight: CardMetrics.radius, transform: nil)
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.addPath(shape)
        ctx.clip()
        ctx.setFillColor(BoardPalette.card)
        ctx.fill(frame)
        if let picture {
            // Aspect fill, upright in a y-down context.
            let size = CGSize(width: picture.width, height: picture.height)
            let fit = max(frame.width / size.width, frame.height / size.height)
            let drawn = CGRect(x: frame.midX - size.width * fit / 2, y: frame.midY - size.height * fit / 2, width: size.width * fit, height: size.height * fit)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: drawn.minY + drawn.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(picture, in: drawn)
            ctx.restoreGState()
            return
        }
        ctx.setFillColor(BoardPalette.rgb(Theme.Hex.paperDeep))
        ctx.fill(CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: CardMetrics.titleHeight))
        let title = NSMutableAttributedString(string: element.name, attributes: [.font: CardFrame.titleFont, .foregroundColor: NSColor(cgColor: BoardPalette.rgb(Theme.Hex.ink)) ?? .white])
        title.append(NSAttributedString(string: "  \(word(element.kind))", attributes: [.font: CardFrame.detailFont, .foregroundColor: NSColor(cgColor: BoardPalette.rgb(Theme.Hex.inkMuted)) ?? .gray]))
        let line = CGRect(x: frame.minX + CardMetrics.inset, y: frame.minY + (CardMetrics.titleHeight - 17) / 2, width: frame.width - CardMetrics.inset * 2, height: 17)
        title.draw(with: line, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        if let text, !text.isEmpty {
            let body = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: Theme.Font.bodySize), .foregroundColor: NSColor(cgColor: BoardPalette.rgb(Theme.Hex.ink)) ?? .white])
            body.draw(with: CardMetrics.content(of: frame).insetBy(dx: 0, dy: 4), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    /// A kind as the summary and the cards say it.
    static func word(_ kind: String) -> String {
        switch kind {
        case "postit": "post-it"
        case "filetree": "file tree"
        case "eventchannel": "event channel"
        default: kind
        }
    }

    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

extension AgentStore {
    /// Runs `board_screenshot` for the core, which sends the caller's board: `elements` (id, name,
    /// kind, x, y, width, height), `links` (pairs of ids), `linkTies` (per link, the cable ties it passes), `worktree` and `organization` (whose
    /// sketches), and the caller's `rect` and `maxWidth`, or `focus`: the ids of the elements to frame.
    func boardPicture(_ arguments: [String: Any]) -> ToolResult {
        func number(_ value: Any?) -> CGFloat? { (value as? NSNumber).map { CGFloat($0.doubleValue) }.flatMap { $0.isFinite ? $0 : nil } }
        let elements = (arguments["elements"] as? [[String: Any]] ?? []).compactMap { item -> BoardPicture.Element? in
            guard let id = (item["id"] as? String).flatMap(UUID.init(uuidString:)),
                  let x = number(item["x"]), let y = number(item["y"]), let width = number(item["width"]), let height = number(item["height"]) else { return nil }
            return BoardPicture.Element(id: id, name: item["name"] as? String ?? "", kind: item["kind"] as? String ?? "", frame: CGRect(x: x, y: y, width: width, height: height))
        }
        let ties = arguments["linkTies"] as? [[[Any]]] ?? []
        let links = (arguments["links"] as? [[String]] ?? []).enumerated().compactMap { index, pair -> (a: UUID, b: UUID, ties: [CGPoint])? in
            guard pair.count == 2, let a = UUID(uuidString: pair[0]), let b = UUID(uuidString: pair[1]) else { return nil }
            let stops = ties.indices.contains(index) ? ties[index] : []
            return (a, b, stops.compactMap { stop in
                guard stop.count == 2, let x = number(stop[0]), let y = number(stop[1]) else { return nil }
                return CGPoint(x: x, y: y)
            })
        }
        let worktree = arguments["worktree"] as? String
        let organization = (arguments["organization"] as? String).flatMap(UUID.init(uuidString:)) ?? organizationID
        let drawn = sketches.filter { $0.worktree == worktree && $0.organizationID == organization }.sorted { $0.z < $1.z }

        var area: CGRect
        if let rect = arguments["rect"] {
            let box = rect as? [String: Any] ?? [:]
            guard let x = number(box["x"]), let y = number(box["y"]), let width = number(box["width"]), let height = number(box["height"]),
                  width >= 1, height >= 1, max(abs(x), abs(y), width, height) <= 1_000_000 else {
                return .error("`rect` is x, y, width and height in board points, as element_layout gives them.")
            }
            area = CGRect(x: x, y: y, width: width, height: height)
        } else if let focus = (arguments["focus"] as? [String]).map({ Set($0.compactMap(UUID.init(uuidString:))) }) {
            area = elements.filter { focus.contains($0.id) }.reduce(CGRect.null) { $0.union($1.frame) }
            guard !area.isNull else { return .error("Those elements have no place on the board.") }
            area = area.insetBy(dx: -BoardPicture.margin, dy: -BoardPicture.margin)
        } else {
            area = drawn.reduce(elements.reduce(CGRect.null) { $0.union($1.frame) }) { $0.union(SketchRenderer.outerFrame(of: $1) { _ in nil }) }
            guard !area.isNull else { return .text("Your board is empty: no cards and no sketches.") }
            area = area.insetBy(dx: -BoardPicture.margin, dy: -BoardPicture.margin)
        }
        var maxWidth = BoardPicture.defaultMaxWidth
        if let given = arguments["maxWidth"] {
            guard let value = number(given), (200...4000).contains(value) else { return .error("`maxWidth` is a number of pixels from 200 to 4000.") }
            maxWidth = value
        }
        let scale = min(2, maxWidth / area.width, BoardPicture.maximumHeight / area.height)
        let text = Dictionary(postIts.map { ($0.id, $0.text) }, uniquingKeysWith: { a, _ in a })
        let files = Dictionary(images.filter { !$0.isVideo }.map { ($0.id, $0.file) }, uniquingKeysWith: { a, _ in a })
        let folder = dataFolder
        // shortcut: decodes pictures on the main actor, one call at a time; move off it if boards with many large pictures stall the UI.
        let pictures: (UUID) -> CGImage? = { id in
            guard let file = files[id] else { return nil }
            if let cached = ImageCardLayer.cache[file] { return cached }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: 1024]
            return CGImageSourceCreateWithURL(ImageFiles.url(of: file, in: folder) as CFURL, nil).flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
        }
        guard let image = BoardPicture.image(of: elements, links: links, sketches: drawn, text: text, pictures: pictures, area: area, scale: scale),
              let png = BoardPicture.png(image) else { return .error("The board couldn't be drawn.") }

        var counts: [String: Int] = [:]
        for element in elements { counts[BoardPicture.word(element.kind), default: 0] += 1 }
        var parts = counts.keys.sorted().map { "\(counts[$0]!) \($0)\(counts[$0]! == 1 ? "" : "s")" }
        if !links.isEmpty { parts.append("\(links.count) line\(links.count == 1 ? "" : "s")") }
        if !drawn.isEmpty { parts.append("\(drawn.count) sketch item\(drawn.count == 1 ? "" : "s")") }
        let summary = """
            Your board: \(parts.isEmpty ? "nothing" : parts.joined(separator: ", ")). The picture shows x \(Int(area.minX)), y \(Int(area.minY)), \
            \(Int(area.width))×\(Int(area.height)) board points at \(image.width)×\(image.height) pixels. Cards are drawn as their frames with \
            name and kind, not their live content; pictures show their pixels, post-its their text. element_layout gives exact ids and positions.
            """
        return ToolResult([.text(summary), .image(png, mimeType: "image/png")])
    }
}
