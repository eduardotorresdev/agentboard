import ComposerKit
import AgentRuntime
import AppKit
import Connections
import Orchestration
import PencilKit
import SwiftUI

/// One annotation the user drew on a picture: an area and what should change there.
struct ImageMark: Identifiable, Equatable, Codable {
    var id = UUID()
    /// In the picture's own pixels, from its top left corner: what the agent gets.
    var area: CGRect
    var text = ""
    /// The marker's path, in the picture's pixels: only how it shows. Nil on marks from before the
    /// pen, which show as a back-and-forth over their area.
    var stroke: [CGPoint]?
    /// The nib it was painted with, in the picture's pixels; nil for the default one.
    var nib: CGFloat?

    /// The path the marker paints with a nib `nib` pixels wide.
    func path(nib: CGFloat) -> [CGPoint] {
        if let stroke { return stroke }
        let inner = area.insetBy(dx: min(nib / 2, area.width / 2), dy: min(nib / 2, area.height / 2))
        let rows = max(1, Int((inner.height / (nib * 0.75)).rounded(.up)))
        return (0...rows).flatMap { row -> [CGPoint] in
            let y = inner.minY + inner.height * CGFloat(row) / CGFloat(rows)
            return row % 2 == 0 ? [CGPoint(x: inner.minX, y: y), CGPoint(x: inner.maxX, y: y)] : [CGPoint(x: inner.maxX, y: y), CGPoint(x: inner.minX, y: y)]
        }
    }
}

/// The annotations on one image card, until they are sent to an agent.
// shortcut: kept in this Mac's preferences, so they don't follow the board to another machine and an image
// removed while the app is closed leaves its entry behind; move them into the image record if that matters.
@MainActor
@Observable
final class ImageMarks {
    /// The picture they were drawn on; a replaced picture starts over.
    var file: String
    var marks: [ImageMark] = [] { didSet { if kept != oldValue.filter({ !$0.text.isEmpty }) { save() } } }
    /// Points from the picture's left edge to the window's right edge: where a balloon still fits.
    var room = CGFloat.infinity
    @ObservationIgnored private let key: String?
    @ObservationIgnored private let defaults: UserDefaults
    /// The marker is on: dragging over the picture draws an area.
    var marking = false
    /// The mark whose balloon is open.
    var selected: UUID?
    var size = MarkerSize.medium
    /// The board's zoom, for a cursor as wide as the nib on screen.
    var zoom: CGFloat = 1
    /// The agent the user picked, over the recommended one.
    var agent: UUID?
    /// Agents connected to the image only by a one-off send: they don't count toward the recommendation.
    var oneOff: Set<UUID> = []
    /// What the footer says for a moment after sending.
    var sent: String?
    var failure: String?
    var sending = false

    private struct Saved: Codable {
        var file: String
        var marks: [ImageMark]
    }

    /// With `image`, the annotations outlive the app: read back here, written as they change.
    /// A gallery's picture under the top one keeps its own, by its place (`slide`, from 1).
    init(file: String, image: UUID? = nil, slide: Int = 0, defaults: UserDefaults = AppDefaults.shared) {
        self.file = file
        self.key = image.map { Self.key($0) + (slide > 0 ? ".\(slide)" : "") }
        self.defaults = defaults
        // A picture replaced since starts over.
        if let key, let saved = defaults.data(forKey: key).flatMap({ try? JSONDecoder().decode(Saved.self, from: $0) }), saved.file == file {
            marks = saved.marks
        }
    }

    private nonisolated static func key(_ image: UUID) -> String { "imageMarks." + image.uuidString }

    /// Only marks with a remark are worth keeping; none left (sent, deleted) clears the entry.
    private func save() {
        guard let key else { return }
        defaults.set(kept.isEmpty ? nil : try? JSONEncoder().encode(Saved(file: file, marks: kept)), forKey: key)
    }

    /// The image left the board.
    nonisolated static func forget(_ image: UUID, in defaults: UserDefaults = AppDefaults.shared) {
        defaults.removeObject(forKey: key(image))
        for slide in defaults.dictionaryRepresentation().keys where slide.hasPrefix(key(image) + ".") {
            defaults.removeObject(forKey: slide)
        }
    }

    /// Marks with a remark: the ones that count and get sent.
    var kept: [ImageMark] { marks.filter { !$0.text.isEmpty } }
    var footerOpen: Bool { !kept.isEmpty || sent != nil }
    /// The pointer is over the picture, or it is selected: the pen shows under it.
    var hovered = false
    /// The pen under the picture: on hover, and while marking or with marks to send.
    var footerShown: Bool { hovered || marking || footerOpen }
    /// Only the pen, before marking: a small button rather than the whole bar.
    var footerIdle: Bool { !marking && !footerOpen }

    /// Opens `id`'s balloon; a mark left without a remark goes.
    func select(_ id: UUID?) {
        marks.removeAll { $0.text.isEmpty && $0.id != id }
        selected = id
    }

    /// Esc: closes the open balloon, else puts the marker down. False when there was nothing to do.
    func escape() -> Bool {
        if selected != nil { select(nil) } else if marking { marking = false } else { return false }
        return true
    }

    // MARK: Who gets them

    /// The agent Send goes to unless the user picks another: one connected to the image (the one
    /// last sent to, when several), else the one last sent to, else the first on the board.
    nonisolated static func recommended(connected: [UUID], last: UUID?, all: [UUID], oneOff: Set<UUID> = []) -> UUID? {
        let connected = connected.filter { !oneOff.contains($0) }
        if let last, connected.contains(last) { return last }
        return connected.first ?? last.flatMap { all.contains($0) ? $0 : nil } ?? all.first
    }

    // MARK: What the agent gets

    nonisolated static func message(for marks: [ImageMark], on image: BoardMention, pixelSize: CGSize, marked file: String) -> String {
        let id = image.id.uuidString
        var text = "Annotations from the user on the image \(image.serialized): \(marks.count) \(marks.count == 1 ? "mark" : "marks") on a \(Int(pixelSize.width))×\(Int(pixelSize.height)) pixel picture.\n"
        text += "Each area is x, y, width, height in the picture's pixels, from the top left corner.\n"
        for (index, mark) in marks.enumerated() {
            let area = mark.area.integral
            let remark = mark.text.replacingOccurrences(of: "\n", with: "\n   ")
            text += "\n\(index + 1). Area \(Int(area.minX)), \(Int(area.minY)), \(Int(area.width)), \(Int(area.height))\n   \(remark)\n"
        }
        text += "\nSee the picture with the numbered marks drawn on it: image_read with image \"\(id)\" and marks \"\(file)\".\n"
        text += "See it without marks: image_read with image \"\(id)\"."
        return text
    }

    /// One picture of a gallery with marks to send: its place from 1, the marks and their marked copy.
    struct Slide {
        var number: Int
        var marks: [ImageMark]
        var pixelSize: CGSize
        var marked: String
    }

    /// The annotations on several pictures of a gallery of `pictures`, in one message.
    nonisolated static func message(for slides: [Slide], on image: BoardMention, pictures: Int) -> String {
        let id = image.id.uuidString
        let count = slides.reduce(0) { $0 + $1.marks.count }
        var text = "Annotations from the user on the gallery \(image.serialized): \(count) \(count == 1 ? "mark" : "marks") on \(slides.count) of its \(pictures) pictures.\n"
        text += "Each area is x, y, width, height in that picture's pixels, from the top left corner.\n"
        for slide in slides {
            text += "\nPicture \(slide.number), \(Int(slide.pixelSize.width))×\(Int(slide.pixelSize.height)) pixels:\n"
            for (index, mark) in slide.marks.enumerated() {
                let area = mark.area.integral
                let remark = mark.text.replacingOccurrences(of: "\n", with: "\n   ")
                text += "\(index + 1). Area \(Int(area.minX)), \(Int(area.minY)), \(Int(area.width)), \(Int(area.height))\n   \(remark)\n"
            }
            text += "With its numbered marks drawn on it: image_read with image \"\(id)\" and marks \"\(slide.marked)\".\n"
        }
        text += "\nSee a picture without marks: image_read with image \"\(id)\" and its number as picture."
        return text
    }

    /// The annotations on pictures an agent sent in a chat, answering it there; the marked copies
    /// go with the message as its files, in the order of `slides`.
    nonisolated static func chatMessage(for slides: [Slide], pictures: Int) -> String {
        let count = slides.reduce(0) { $0 + $1.marks.count }
        var text = "Annotations on the \(pictures == 1 ? "picture" : "pictures") you sent: \(count) \(count == 1 ? "mark" : "marks")"
        text += pictures == 1 ? ".\n" : " on \(slides.count) of the \(pictures) pictures.\n"
        text += "Each area is x, y, width, height in the picture's pixels, from the top left corner. "
        text += "The attached files are the marked pictures, with the numbered marks drawn on them, in this order.\n"
        for slide in slides {
            text += "\n" + (pictures == 1 ? "" : "Picture \(slide.number), ") + "\(Int(slide.pixelSize.width))×\(Int(slide.pixelSize.height)) pixels:\n"
            for (index, mark) in slide.marks.enumerated() {
                let area = mark.area.integral
                let remark = mark.text.replacingOccurrences(of: "\n", with: "\n   ")
                text += "\(index + 1). Area \(Int(area.minX)), \(Int(area.minY)), \(Int(area.width)), \(Int(area.height))\n   \(remark)\n"
            }
        }
        return text
    }

    /// `image` (the picture, maybe decoded smaller than `pixelSize`) with the numbered areas drawn on it, as PNG.
    nonisolated static func render(_ image: CGImage, marks: [ImageMark], pixelSize: CGSize) -> Data? {
        let width = image.width, height = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let scale = CGFloat(width) / max(pixelSize.width, 1)
        // Numbers stay readable on a picture of any size.
        let unit = max(CGFloat(max(width, height)) / 90, 10)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        for (index, mark) in marks.enumerated() {
            let area = CGRect(x: mark.area.minX * scale, y: CGFloat(height) - mark.area.maxY * scale,
                              width: mark.area.width * scale, height: mark.area.height * scale)
            context.setFillColor(BoardPalette.rgb(BoardPalette.accent, 0.22))
            context.fill(area)
            context.setStrokeColor(BoardPalette.rgb(BoardPalette.accent))
            context.setLineWidth(max(2, unit / 5))
            context.stroke(area)
            let label = NSAttributedString(string: "\(index + 1)", attributes: [.font: NSFont.boldSystemFont(ofSize: unit * 1.5), .foregroundColor: NSColor.white])
            let size = label.size()
            // The tab hangs below the area, or sits inside it at the picture's bottom edge.
            let tab = CGRect(x: area.minX, y: max(0, area.minY - size.height - unit * 0.4), width: size.width + unit, height: size.height + unit * 0.4)
            context.setFillColor(BoardPalette.rgb(BoardPalette.accent))
            context.fill(tab)
            label.draw(at: CGPoint(x: tab.minX + unit / 2, y: tab.minY + unit * 0.2))
        }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
    }
}

/// The marker's nib, picked in the footer.
enum MarkerSize: CaseIterable {
    case thin, medium, thick

    var factor: CGFloat {
        switch self {
        case .thin: 0.55
        case .medium: 1
        case .thick: 1.8
        }
    }

    /// The dot that stands for it in the footer.
    var dot: CGFloat {
        switch self {
        case .thin: 4
        case .medium: 7
        case .thick: 11
        }
    }

    var title: String {
        switch self {
        case .thin: L("Thin marker")
        case .medium: L("Medium marker")
        case .thick: L("Thick marker")
        }
    }
}

/// Where the annotation chrome sits over an image card, in the overlay's own points: the
/// picture at the origin, the footer under it, room for a balloon to the right and below.
struct ImageMarksLayout {
    static let footerHeight: CGFloat = 66
    /// The footer with only the marker, before there is anything to send.
    static let barHeight: CGFloat = 38
    /// Between the picture and the pen under it.
    static let footerGap: CGFloat = 8
    static let balloon = CGSize(width: 310, height: 146)
    static let gap: CGFloat = 10
    static let tab = CGSize(width: 24, height: 18)

    /// The picture's size on the card.
    let picture: CGSize
    let pixelSize: CGSize

    init(card: CGSize, pixelSize: CGSize) {
        picture = CGSize(width: card.width, height: max(0, card.height - ImageRecord.titleHeight))
        self.pixelSize = pixelSize
    }

    /// The overlay in the card's coordinates.
    var frame: CGRect {
        CGRect(x: 0, y: ImageRecord.titleHeight, width: picture.width + Self.gap + Self.balloon.width + 4,
               height: picture.height + Self.footerGap + Self.footerHeight + Self.balloon.height)
    }

    var scale: CGFloat { picture.width / max(pixelSize.width, 1) }
    /// The marker's nib, in overlay points: grows with the card, like the picture.
    var nib: CGFloat { max(8, picture.width * 0.025) }

    /// The area a marker path in overlay points covers, in picture pixels: the box around it and its nib.
    func area(ofStroke points: [CGPoint], nib: CGFloat? = nil) -> CGRect {
        guard let first = points.first else { return .zero }
        let box = points.reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
        let half = (nib ?? self.nib) / 2
        return area(of: box.insetBy(dx: -half, dy: -half))
    }

    /// The nib a mark was painted with, in overlay points.
    func nib(of mark: ImageMark) -> CGFloat { mark.nib.map { $0 * scale } ?? nib }
    /// Under the picture, in the card's frame: the marker alone, or with the marks and Send when `open`.
    @MainActor func footer(_ state: ImageMarks) -> CGRect {
        guard state.footerShown else { return .null }
        return CGRect(x: 0, y: picture.height + Self.footerGap, width: state.footerIdle ? Self.barHeight : picture.width,
                      height: state.footerOpen ? Self.footerHeight : Self.barHeight)
    }

    func rect(of mark: ImageMark) -> CGRect {
        CGRect(x: mark.area.minX * scale, y: mark.area.minY * scale, width: mark.area.width * scale, height: mark.area.height * scale)
    }

    /// The area in picture pixels of a rectangle drawn in overlay points, kept inside the picture.
    func area(of rect: CGRect) -> CGRect {
        let inside = rect.standardized.intersection(CGRect(origin: .zero, size: picture))
        guard !inside.isNull else { return .zero }
        return CGRect(x: inside.minX / scale, y: inside.minY / scale, width: inside.width / scale, height: inside.height / scale)
    }

    func tab(of mark: ImageMark) -> CGRect {
        let rect = rect(of: mark)
        return CGRect(origin: CGPoint(x: rect.minX, y: rect.maxY), size: Self.tab)
    }

    /// Beside the mark: to its right, or to its left when the window ends before `room` points.
    func balloon(of mark: ImageMark, room: CGFloat = .infinity) -> CGRect {
        let rect = rect(of: mark)
        let right = rect.maxX + Self.gap
        let x = right + Self.balloon.width <= room ? right : max(0, rect.minX - Self.gap - Self.balloon.width)
        return CGRect(origin: CGPoint(x: x, y: min(max(0, rect.minY), frame.height - Self.balloon.height)), size: Self.balloon)
    }

    /// The mark a click at `point` lands on: the one drawn last, on top.
    func mark(at point: CGPoint, in marks: [ImageMark]) -> ImageMark? {
        marks.last { rect(of: $0).contains(point) }
    }

    /// Whether the annotation chrome takes a click at `point`; elsewhere it goes to the board.
    @MainActor func catches(_ point: CGPoint, _ state: ImageMarks) -> Bool {
        if footer(state).contains(point) { return true }
        if state.marking, CGRect(origin: .zero, size: picture).contains(point) { return true }
        for mark in state.marks {
            if rect(of: mark).contains(point) || tab(of: mark).contains(point) { return true }
            if mark.id == state.selected, balloon(of: mark, room: state.room).contains(point) { return true }
        }
        return false
    }
}

/// Hosts the annotation chrome over an image card and lets every click outside it through to the board.
final class ImageMarksHost: ZoomedView {
    let state: ImageMarks
    var layout: ImageMarksLayout

    init(state: ImageMarks, layout: ImageMarksLayout, content: some View) {
        self.state = state
        self.layout = layout
        super.init(content: content)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return nil }
        let local = convert(point, from: superview)
        guard layout.catches(CGPoint(x: local.x / zoom, y: local.y / zoom), state) else { return nil }
        return super.hitTest(point)
    }
}

// MARK: The chrome

struct MarkButtonStyle: ButtonStyle {
    enum Kind { case plain, on, prominent }
    var kind = Kind.plain
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Font.label)
            .lineLimit(1)
            .foregroundStyle(kind == .prominent ? Theme.onAccent : kind == .on ? Theme.deep : Theme.ink)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.control)
                    .fill(kind == .prominent ? Theme.accent : kind == .on ? Theme.accentTint : Theme.surface)
                    .brightness(configuration.isPressed ? -0.06 : 0)
            )
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(.rect)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

/// The marker, the marks, the balloon of the selected one and the footer that sends them.
struct ImageMarksView: View {
    let store: AgentStore
    let state: ImageMarks
    let id: UUID
    let addAgent: (any AgentProvider) -> Void
    /// In the gallery: the picture's size on screen, its pixels and the room to its right for a
    /// balloon. The gallery has its own footer, so none shows here.
    var shown: CGSize?
    var pixels: CGSize?
    var space: CGFloat?
    /// The marker's path while it is being dragged, in overlay points.
    @State private var drawing: [CGPoint]?
    /// Where the pointer is over the picture while marking: the nib's outline shows there.
    @State private var hover: CGPoint?

    var body: some View {
        if let record = store.image(id) {
            let layout = shown.map { ImageMarksLayout(card: CGSize(width: $0.width, height: $0.height + ImageRecord.titleHeight), pixelSize: pixels ?? record.pixelSize) }
                ?? ImageMarksLayout(card: record.frame.size, pixelSize: record.pixelSize)
            ZStack(alignment: .topLeading) {
                surface(layout)
                ForEach(Array(state.marks.enumerated()), id: \.element.id) { index, mark in
                    markView(mark, number: index + 1, layout)
                }
                if let drawing { drawn(drawing, layout) }
                if shown == nil { footer(record, layout) }
                if let index = state.marks.firstIndex(where: { $0.id == state.selected }) {
                    let mark = state.marks[index]
                    let room = space ?? state.room
                    MarkBalloon(state: state, mark: mark, number: index + 1)
                        .frame(width: ImageMarksLayout.balloon.width, height: ImageMarksLayout.balloon.height)
                        .offset(x: layout.balloon(of: mark, room: room).minX, y: layout.balloon(of: mark, room: room).minY)
                        .id(mark.id)
                }
            }
            .frame(width: layout.frame.width, height: layout.frame.height, alignment: .topLeading)
            .coordinateSpace(name: "marks")
            .animation(.snappy, value: state.footerOpen)
            .animation(.snappy, value: state.footerShown)
            .animation(.snappy, value: state.selected)
        }
    }

    /// The board's zoom on a card; the gallery shows the picture at its own size.
    private var zoom: CGFloat { shown == nil ? state.zoom : 1 }

    private func toggleMarker() {
        state.marking.toggle()
        if !state.marking { state.select(nil) }
    }

    /// The picture while the marker is on: a crosshair, and a drag draws an area.
    @ViewBuilder private func surface(_ layout: ImageMarksLayout) -> some View {
        if state.marking {
            Color.clear
                .contentShape(.rect)
                .frame(width: layout.picture.width, height: layout.picture.height)
                .overlay(alignment: .topLeading) { nibHint(layout) }
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        hover = point
                        MarkerInk.cursor.set()
                    case .ended: hover = nil
                    }
                }
                // From the first point, so a drag may start on a mark and a click without one selects it.
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("marks"))
                    .onChanged { drag in
                        hover = drag.location
                        guard drawing != nil || hypot(drag.translation.width, drag.translation.height) >= 3 else { return }
                        if drawing == nil { state.select(nil) }
                        let raw = CGPoint(x: min(max(drag.location.x, 0), layout.picture.width), y: min(max(drag.location.y, 0), layout.picture.height))
                        let last = drawing?.last ?? drag.startLocation
                        // Streamlined: the ink trails the pointer a little, which steadies a shaky hand.
                        let point = CGPoint(x: last.x + (raw.x - last.x) * 0.5, y: last.y + (raw.y - last.y) * 0.5)
                        guard hypot(point.x - last.x, point.y - last.y) >= 1 else { return }
                        drawing = (drawing ?? [drag.startLocation]) + [point]
                    }
                    .onEnded { drag in
                        defer { drawing = nil }
                        guard var drawing else { return state.select(layout.mark(at: drag.startLocation, in: state.marks)?.id) }
                        // The ink catches up with the pointer where it lifts.
                        drawing.append(CGPoint(x: min(max(drag.location.x, 0), layout.picture.width), y: min(max(drag.location.y, 0), layout.picture.height)))
                        let nib = layout.nib * state.size.factor
                        let area = layout.area(ofStroke: drawing, nib: nib)
                        // A slip of the hand is no area.
                        guard max(area.width, area.height) * layout.scale >= nib + 8 else { return }
                        let mark = ImageMark(area: area, stroke: drawing.map { CGPoint(x: $0.x / layout.scale, y: $0.y / layout.scale) },
                                             nib: nib / layout.scale)
                        state.marks.append(mark)
                        state.select(mark.id)
                    })
        }
    }

    /// What the marker will cover where the pointer is: a circle as wide as the nib, at the pen's tip.
    @ViewBuilder private func nibHint(_ layout: ImageMarksLayout) -> some View {
        if let hover {
            let nib = layout.nib * state.size.factor
            Circle()
                .fill(Theme.accent.opacity(0.18))
                .strokeBorder(Theme.ink.opacity(0.85), lineWidth: 1.5 / max(zoom, 0.1))
                .frame(width: nib, height: nib)
                .offset(x: hover.x - nib / 2, y: hover.y - nib / 2)
                .allowsHitTesting(false)
        }
    }

    private func drawn(_ points: [CGPoint], _ layout: ImageMarksLayout) -> some View {
        let nib = layout.nib * state.size.factor
        let area = layout.area(ofStroke: points, nib: nib)
        let rect = layout.rect(of: ImageMark(area: area))
        return ZStack(alignment: .topLeading) {
            MarkerInk(points: points, nib: nib, scale: zoom)
            Color.clear
                .frame(width: rect.width, height: rect.height)
                .overlay(alignment: .bottomTrailing) {
                    Text(verbatim: "\(Int(area.width)) x \(Int(area.height)) px")
                        .font(Theme.Font.caption.monospacedDigit())
                        .foregroundStyle(Theme.onDeep)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Theme.deep, in: RoundedRectangle(cornerRadius: Theme.Radius.thumb))
                        .fixedSize()
                        .offset(y: 22)
                }
                .offset(x: rect.minX, y: rect.minY)
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder private func markView(_ mark: ImageMark, number: Int, _ layout: ImageMarksLayout) -> some View {
        let rect = layout.rect(of: mark)
        let selected = mark.id == state.selected
        MarkerInk(points: mark.path(nib: layout.nib(of: mark) / layout.scale).map { CGPoint(x: $0.x * layout.scale, y: $0.y * layout.scale) },
                  nib: layout.nib(of: mark), scale: zoom, key: mark.id)
            .opacity(selected ? 1 : 0.8)
        Color.clear
            .frame(width: rect.width, height: rect.height)
            .contentShape(.rect)
            .onTapGesture { state.select(mark.id) }
            // With the marker on the picture takes the click, so a new area can start here.
            .allowsHitTesting(!state.marking)
            .offset(x: rect.minX, y: rect.minY)
        Text(verbatim: "\(number)")
            .font(Theme.Font.label.monospacedDigit())
            .foregroundStyle(selected ? Theme.onDeep : Theme.onAccent)
            .frame(width: ImageMarksLayout.tab.width, height: ImageMarksLayout.tab.height)
            .background(selected ? Theme.deep : Theme.accent,
                        in: UnevenRoundedRectangle(bottomLeadingRadius: Theme.Radius.thumb, bottomTrailingRadius: Theme.Radius.thumb))
            .onTapGesture { state.select(mark.id) }
            .offset(x: rect.minX, y: rect.maxY)
            .accessibilityLabel(L("Annotation \(number)"))
    }

    // MARK: Footer

    /// Under the picture, apart from it: the pen alone on hover, the whole bar while marking or with marks to send.
    @ViewBuilder private func footer(_ record: ImageRecord, _ layout: ImageMarksLayout) -> some View {
        if state.footerShown && state.footerIdle {
            Button { toggleMarker() } label: {
                Image(systemName: "highlighter").font(.system(size: 13, weight: .semibold))
                    .frame(width: ImageMarksLayout.barHeight, height: ImageMarksLayout.barHeight)
                    .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.ink)
            .help(L("Drag over the picture to mark an area and say what should change there."))
            .accessibilityLabel(L("Mark"))
            .offset(y: layout.picture.height + ImageMarksLayout.footerGap)
            .transition(.scale(scale: 0.85, anchor: .topLeading).combined(with: .opacity))
        } else if state.footerShown {
            bar(record, layout)
                .transition(.opacity)
        }
    }

    private func bar(_ record: ImageRecord, _ layout: ImageMarksLayout) -> some View {
        let (agents, connected, recommended, target) = store.markTarget(of: record, state)
        let count = state.kept.count
        return VStack(alignment: .leading, spacing: 5) {
            if let sent = state.sent {
                Text(sent).font(Theme.Font.label).foregroundStyle(Theme.deep)
                Text(L("The annotations are gone from the picture. The agent has them.")).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
            } else {
                HStack(spacing: 6) {
                    if !state.footerOpen {
                        Text(state.marking ? L("Drag over the picture to mark an area.") : L("Marks areas of the picture for an agent to change."))
                            .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                            .truncationMode(.tail)
                    }
                    ForEach(Array(state.marks.enumerated()), id: \.element.id) { index, mark in
                        if !mark.text.isEmpty {
                            Button { state.select(mark.id) } label: { Text(verbatim: "\(index + 1)").monospacedDigit() }
                                .buttonStyle(MarkButtonStyle(kind: mark.id == state.selected ? .on : .plain))
                                .help(mark.text)
                        }
                    }
                    Spacer(minLength: 6)
                    if state.marking {
                        ForEach(MarkerSize.allCases, id: \.self) { size in
                            Button { state.size = size } label: {
                                Circle().fill(state.size == size ? Theme.deep : Theme.ink)
                                    .frame(width: size.dot, height: size.dot)
                                    .frame(width: 12)
                            }
                            .buttonStyle(MarkButtonStyle(kind: state.size == size ? .on : .plain))
                            .help(size.title)
                            .accessibilityLabel(size.title)
                        }
                    }
                    Button { toggleMarker() } label: { Label(L("Mark"), systemImage: "highlighter") }
                        .buttonStyle(MarkButtonStyle(kind: state.marking ? .on : .plain))
                        .help(L("Drag over the picture to mark an area and say what should change there."))
                    if state.footerOpen, let target {
                        Menu {
                            ForEach(agents, id: \.id) { agent in
                                Button { state.agent = agent.id } label: {
                                    Text(agent.id == recommended ? L("\(agent.name) - Recommended") : agent.name)
                                    Text(connected.contains(agent.id) ? L("Connected to this image")
                                        : agent.id == agents.first?.id ? L("First agent on the board - sending connects it to this image")
                                        : L("Not connected - sending connects it to this image"))
                                }
                            }
                        } label: { Text(target.name) }
                        .menuStyle(.button)
                        .buttonStyle(MarkButtonStyle())
                        .fixedSize()
                    } else if state.footerOpen {
                        addAgentButton
                    }
                    if state.footerOpen {
                        Button(L("Send")) {
                            if let target { Task { await store.sendMarks(of: id, to: target.id, remember: target.id == recommended) } }
                        }
                        .buttonStyle(MarkButtonStyle(kind: .prominent))
                        .disabled(target == nil || state.sending)
                    }
                }
                if state.footerOpen {
                    if let failure = state.failure {
                        Text(failure).font(Theme.Font.caption).foregroundStyle(Theme.danger)
                    } else if let target {
                        Text(count == 1 ? L("Send delivers it with the picture to \(target.name), then clears it.")
                            : L("Send delivers all \(count) with the picture to \(target.name), then clears them."))
                            .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                    } else {
                        Text(L("No agent on this board. Add agent creates one, then Send works.")).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                    }
                }
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(width: layout.picture.width, height: layout.footer(state).height, alignment: .leading)
        .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .offset(y: layout.picture.height + ImageMarksLayout.footerGap)
    }

    @ViewBuilder private var addAgentButton: some View {
        if AgentCatalog.all.count == 1, let provider = AgentCatalog.all.first {
            Button(L("Add agent")) { addAgent(provider) }.buttonStyle(MarkButtonStyle())
        } else {
            Menu {
                ForEach(AgentCatalog.all, id: \.id) { provider in
                    Button { addAgent(provider) } label: {
                        Text(provider.title)
                        Text(provider.subtitle)
                    }
                }
            } label: { Text(L("Add agent")) }
            .menuStyle(.button)
            .buttonStyle(MarkButtonStyle())
            .fixedSize()
        }
    }
}

extension AgentStore {
    /// Who an image's annotations can go to: the board's agents, those connected to the image, the
    /// recommended one and the one Send goes to (the user's pick, else the recommended).
    func markTarget(of record: ImageRecord, _ state: ImageMarks) -> (agents: [AgentRecord], connected: [UUID], recommended: UUID?, target: AgentRecord?) {
        // A chat's pictures go back to the agent that sent them, and only to it.
        if let gallery = chatGalleries[record.id] {
            let sender = gallery.sender.flatMap { self.record($0) }
            return (sender.map { [$0] } ?? [], sender.map { [$0.id] } ?? [], sender?.id, sender)
        }
        let agents = agents(in: record.worktree).filter { $0.runner == nil }
        let connected = connections.compactMap { $0.other(than: record.id) }.filter { peer in agents.contains { $0.id == peer } }
        let recommended = ImageMarks.recommended(connected: connected, last: lastMarkedAgent, all: agents.map(\.id), oneOff: state.oneOff)
        return (agents, connected, recommended, agents.first { $0.id == state.agent } ?? agents.first { $0.id == recommended })
    }
}

/// A marker's path in PencilKit's marker ink, the one the iPad's canvases paint with: soft
/// ends, smoothed, translucent, deeper where two strokes cross.
struct MarkerInk: View {
    /// In the overlay's points.
    let points: [CGPoint]
    let nib: CGFloat
    /// The board's zoom: the ink is drawn at the pixels it shows at.
    let scale: CGFloat
    /// A finished mark's id: its ink is drawn once per size, not on every pass.
    var key: UUID?

    var body: some View {
        let bounds = Self.bounds(points, nib: nib)
        if let image = Self.image(points, nib: nib, scale: scale, key: key) {
            Image(nsImage: image)
                .resizable()
                .frame(width: bounds.width, height: bounds.height)
                .offset(x: bounds.minX, y: bounds.minY)
                .allowsHitTesting(false)
        }
    }

    nonisolated static func bounds(_ points: [CGPoint], nib: CGFloat) -> CGRect {
        guard let first = points.first else { return .zero }
        return points.reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
            .insetBy(dx: -nib, dy: -nib)
    }

    /// The stroke, its points a display frame apart, as wide as the nib all along.
    nonisolated static func drawing(_ points: [CGPoint], nib: CGFloat) -> PKDrawing {
        let ink = PKInk(.marker, color: NSColor(srgbRed: CGFloat(Theme.Hex.accent >> 16 & 0xFF) / 255, green: CGFloat(Theme.Hex.accent >> 8 & 0xFF) / 255,
                                                 blue: CGFloat(Theme.Hex.accent & 0xFF) / 255, alpha: 0.5))
        let controls = points.enumerated().map { index, point in
            PKStrokePoint(location: point, timeOffset: Double(index) / 60, size: CGSize(width: nib, height: nib),
                          opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        return PKDrawing(strokes: [PKStroke(ink: ink, path: PKStrokePath(controlPoints: controls, creationDate: .distantPast))])
    }

    @MainActor private static func image(_ points: [CGPoint], nib: CGFloat, scale: CGFloat, key: UUID?) -> NSImage? {
        guard points.count > 1 else { return nil }
        // Retina, and sharp up to 4× zoom without drawing huge images.
        let pixels = min(max(scale, 0.25), 4) * 2
        let cacheKey = key.map { "\($0)|\(points.count)|\(nib)|\(pixels)" }
        if let cacheKey, let image = cache[cacheKey] { return image }
        let image = drawing(points, nib: nib).image(from: bounds(points, nib: nib), scale: pixels)
        if let cacheKey {
            // shortcut: the cache only grows within a launch; bound it if boards with many marked pictures show up.
            cache[cacheKey] = image
        }
        return image
    }

    @MainActor private static var cache: [String: NSImage] = [:]

    /// The pointer while marking: a pen, its tip at the hot spot, light with a dark rim to show on any picture.
    @MainActor static let cursor: NSCursor = {
        let config = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        guard let symbol = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return .crosshair }
        func tinted(_ color: NSColor) -> NSImage {
            symbol.withSymbolConfiguration(config.applying(.init(paletteColors: [color]))) ?? symbol
        }
        let light = tinted(NSColor(srgbRed: CGFloat(Theme.Hex.ink >> 16 & 0xFF) / 255, green: CGFloat(Theme.Hex.ink >> 8 & 0xFF) / 255,
                                   blue: CGFloat(Theme.Hex.ink & 0xFF) / 255, alpha: 1))
        let dark = tinted(NSColor(srgbRed: CGFloat(Theme.Hex.window >> 16 & 0xFF) / 255, green: CGFloat(Theme.Hex.window >> 8 & 0xFF) / 255,
                                  blue: CGFloat(Theme.Hex.window & 0xFF) / 255, alpha: 1))
        let size = CGSize(width: symbol.size.width + 2, height: symbol.size.height + 2)
        let image = NSImage(size: size, flipped: false) { _ in
            for (dx, dy) in [(0, 1), (2, 1), (1, 0), (1, 2), (0, 0), (2, 2), (0, 2), (2, 0)] {
                dark.draw(in: CGRect(x: CGFloat(dx), y: CGFloat(dy), width: symbol.size.width, height: symbol.size.height))
            }
            light.draw(in: CGRect(x: 1, y: 1, width: symbol.size.width, height: symbol.size.height))
            return true
        }
        // The pencil's tip is its bottom left corner.
        return NSCursor(image: image, hotSpot: CGPoint(x: 2, y: size.height - 2))
    }()
}

/// The balloon beside a mark: its number and what should change there.
private struct MarkBalloon: View {
    let state: ImageMarks
    let mark: ImageMark
    let number: Int
    @State private var text = ""
    @FocusState private var typing: Bool

    private var kept: Bool { !mark.text.isEmpty }
    private var remark: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L("Annotation \(number)"))
                .font(Theme.Font.eyebrow)
                .foregroundStyle(Theme.onDeep)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .background(Theme.deep)
            VStack(alignment: .leading, spacing: 8) {
                TextField(L("What should change here?"), text: $text)
                    .textFieldStyle(.plain)
                    .font(Theme.Font.body)
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).strokeBorder(typing ? Theme.accent : Theme.line.opacity(0.18)))
                    .focused($typing)
                    .onSubmit(done)
                    .onExitCommand { state.select(nil) }
                HStack(spacing: 6) {
                    Button(L("Done"), action: done)
                        .buttonStyle(MarkButtonStyle(kind: .prominent))
                        .disabled(remark.isEmpty)
                    Button(kept ? L("Delete") : L("Cancel")) {
                        state.marks.removeAll { $0.id == mark.id }
                        state.select(nil)
                    }
                    .buttonStyle(MarkButtonStyle(kind: .on))
                }
                Text(kept ? L("Done keeps the remark. Delete removes this mark.") : L("Done keeps the remark. Cancel drops this mark."))
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.inkMuted)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
        .shadow(color: Theme.window.opacity(Double(Theme.Shadow.opacity)), radius: Theme.Shadow.radius, y: Theme.Shadow.y)
        .onAppear {
            text = mark.text
            typing = true
        }
    }

    private func done() {
        guard !remark.isEmpty, let index = state.marks.firstIndex(where: { $0.id == mark.id }) else { return }
        state.marks[index].text = remark
        state.select(nil)
    }
}
