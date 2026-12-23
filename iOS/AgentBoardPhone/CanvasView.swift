import AgentRuntime
import AVKit
import Connections
import SwiftUI

/// A video card: plays from a copy in the app's temporary folder.
struct VideoCard: View {
    let data: Data
    let name: String
    @State private var player: AVPlayer?

    var body: some View {
        VideoPlayer(player: player)
            .task {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
                if (try? data.write(to: url, options: .atomic)) != nil { player = AVPlayer(url: url) }
            }
    }
}

/// A worktree's board, as the Mac lays it out: cards at their frames, lines between them, on
/// the sky. Pan with one finger, pinch to zoom around the fingers, tap a card to open it. Hold a
/// card, post-it or picture to lift it: it follows that finger while the other fingers keep
/// panning and zooming; let go without moving it for its actions. Tap a line to remove it.
struct CanvasView: View {
    let link: HostLink
    let worktree: Worktree
    @State private var offset: CGSize = .zero
    @State private var zoom: CGFloat = 0
    /// The zoom the cards' glyphs are drawn for: the last settled one.
    @State private var rasterZoom: CGFloat?
    @State private var dragging: (id: UUID, frame: CGRect)?
    /// The lifted card and where it was held, in board points from its corner.
    @State private var lifted: (id: UUID, grab: CGPoint, from: CGRect)?
    @State private var opened: Card?
    @State private var watching: Element?
    @State private var chatting: Element?
    @State private var browsing: FileTreeRecord?
    @State private var listening: EventSourceRecord?
    /// Drawing on the board: the tool in hand and what a touch is doing with it.
    @State private var sketch = SketchSession()
    /// The board's frame when drawing began, so a stroke past its edge doesn't move the view.
    @State private var frozenBoard: CGRect?
    /// The picture opened to mark.
    @State private var marking: Media?
    /// A label being written: a new one or one being changed.
    @State private var labeling: SketchItem?
    @State private var label = ""
    @State private var addingPostIt = false
    @State private var addingRunner = false
    @State private var draft = ""
    @State private var editing: PostIt?
    @State private var text = ""
    /// Zen mode, as on the Mac: only the canvas, its tools and Needs you. Not kept across launches.
    @State private var zen = false
    /// The element held and let go of in place, whose actions show.
    @State private var acting: ItemActions.Item?
    /// What the actions sheet asked for, done once it is gone.
    @State private var chosen: (id: UUID, choice: ItemActions.Choice)?
    @State private var renaming: UUID?
    @State private var name = ""
    @State private var deleting: UUID?
    /// The element a new line starts from, while the user picks the other end.
    @State private var connecting: UUID?
    @State private var unlinking: Line?
    /// The lines, or the cable tie, a held finger carries.
    @State private var tieDrag: TieDrag?
    @State private var untying: CableTie?

    /// Tap bands and message pulses over the lines; apart from `body` so it type-checks in time.
    @ViewBuilder private func lineTargets(_ hung: [(line: Line, points: [CGPoint])], scale: CGFloat) -> some View {
            // A finger-wide band along each line, under the cards: tapping it asks to remove it.
            ForEach(hung, id: \.line.id) { line, points in
                Color.clear
                    .contentShape(Self.band(points, width: 28 / scale))
                    .onTapGesture { if connecting == nil { unlinking = line } }
                    .accessibilityElement()
                    .accessibilityLabel("Line between \(link.elementName(line.a)) and \(link.elementName(line.b))")
                    .accessibilityAction(named: "Disconnect") { unlinking = line }
            }
            ForEach(LinePulses.shared.live) { pulse in
                if let hit = hung.first(where: { $0.line.joins(pulse.from, pulse.to) }) {
                    PulseTrail(points: hit.line.a == pulse.from ? hit.points : hit.points.reversed())
                }
            }
    }

    /// The lines between this board's elements, as they would be if the finger let go now.
    private func boardLines(_ frames: (UUID) -> CGRect?, scale: CGFloat) -> [Line] {
        var lines = link.lines.filter { frames($0.a) != nil && frames($0.b) != nil }
        if let tieDrag, tieDrag.distance * scale >= 8 {
            for change in tieDrag.changes(in: lines, snap: 20 / scale) { lines.setTie(change.tie, lines: change.lines) { frames($0).map(Self.middle) } }
        }
        return lines
    }

    /// The cable ties, and the lines as drawn on the laid out board.
    private func hang(_ frames: (UUID) -> CGRect?, board: CGRect, scale: CGFloat) -> ([CableLayout.Band], Ropes.Hung) {
        let (layout, lines) = Ropes.hang(boardLines(frames, scale: scale), frames: frames, moving: tieDrag != nil)
        var hung: Ropes.Hung = []
        for (line, points) in lines { hung.append((line, points.map { (point: CGPoint) in CGPoint(x: point.x - board.minX, y: point.y - board.minY) })) }
        return (layout.bands, hung)
    }

    private static func middle(_ frame: CGRect) -> CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

    /// The cable ties across the lines they hold: held, one moves; tapped, it asks to go.
    @ViewBuilder private func tieMarks(_ bands: [CableLayout.Band], board: CGRect, scale: CGFloat) -> some View {
        ForEach(bands, id: \.tie.id) { band in
            let lit: Bool = tieDrag?.tie.id == band.tie.id
            let side: CGFloat = max(28 / scale, band.span + 12)
            Color.clear
                .frame(width: side, height: side)
                .overlay {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .frame(width: 6, height: band.span + 12)
                        .overlay(alignment: .top) { RoundedRectangle(cornerRadius: 3, style: .continuous).frame(width: 10, height: 10).offset(y: -5) }
                        .foregroundStyle(lit ? Theme.accentText : Theme.inkMuted)
                        .rotationEffect(.radians(atan2(band.direction.dy, band.direction.dx)))
                }
                .contentShape(Rectangle())
                .onTapGesture { if connecting == nil { untying = band.tie } }
                .offset(x: band.tie.point.x - board.minX - side / 2, y: band.tie.point.y - board.minY - side / 2)
                .accessibilityElement()
                .accessibilityLabel("Cable tie, \(band.count) line\(band.count == 1 ? "" : "s")")
                .accessibilityAction(named: "Remove") { untying = band.tie }
        }
    }

    private static func band(_ points: [CGPoint], width: CGFloat) -> Path {
        var path = Path()
        path.addLines(points)
        return path.strokedPath(StrokeStyle(lineWidth: width, lineCap: .round))
    }

    @ViewBuilder private func boardLayer(cards: [Card], notes: [PostIt], media: [Media], streamed: [Element], sketches: [SketchItem], picked: [CGRect], board: CGRect, scale: CGFloat,
                            visible: CGRect, frame: @escaping (Card) -> CGRect, frameOf: @escaping (UUID) -> CGRect?,
                            place: @escaping (CGRect) -> CGRect) -> some View {
        let current: (UUID, CGRect) -> CGRect = { id, rect in
            if let dragging, dragging.id == id { return dragging.frame }
            return rect
        }
        ZStack(alignment: .topLeading) {
            // Under everything, in board points; only read.
            SketchLayer(items: sketches, frames: { id in frameOf(id) ?? sketches.first { $0.id == id }.map { item in SketchRenderer.outerFrame(of: item) { _ in nil } } })
                .offset(x: -board.minX, y: -board.minY)
            // What is picked among the drawings: the accent ring the canvas gives a held element.
            ForEach(Array(picked.enumerated()), id: \.offset) { _, box in
                let ring: CGRect = place(box.insetBy(dx: -6, dy: -6))
                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .strokeBorder(Theme.accent, lineWidth: 2 / scale)
                    .frame(width: ring.width, height: ring.height)
                    .offset(x: ring.minX, y: ring.minY)
                    .allowsHitTesting(false)
            }
            groupPanels(media: media, current: current, place: place)
            let (bands, hung) = hang(frameOf, board: board, scale: scale)
            let ropes = hung.map(\.points)
            // As the Mac's lines: faint, dashed, a dot where each meets its card. Board
            // points: they thicken with zoom.
            Path { path in
                for points in ropes { path.addLines(points) }
            }
            .stroke(Theme.faint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round, dash: [4, 5]))
            Path { path in
                for point in ropes.flatMap({ [$0.first, $0.last].compactMap { $0 } }) {
                    path.addEllipse(in: CGRect(x: point.x - 3.5, y: point.y - 3.5, width: 7, height: 7))
                }
            }
            .fill(Theme.faint)
            lineTargets(hung, scale: scale)
            tieMarks(bands, board: board, scale: scale)
            ForEach(notes) { note in
                held(PostItView(note: note), note.id, at: place(current(note.id, note.frame)))
                    .onTapGesture { tap(note.id, otherwise: { edit(note) }) }
            }
            ForEach(media) { item in
                held(MediaView(link: link, item: item), item.id, at: place(current(item.id, item.frame)))
                    // Alongside a video's own controls.
                    .simultaneousGesture(TapGesture().onEnded { tap(item.id, otherwise: { if !item.isVideo, sketch.tool == nil { marking = item } }) })
            }
            ForEach(streamed) { element in
                held(ElementTile(element: element), element.id, at: place(current(element.id, element.frame)))
                    .onTapGesture { tap(element.id, otherwise: { open(element) }) }
            }
            ForEach(cards) { card in
                let cardFrame: CGRect = frame(card)
                let rect: CGRect = place(cardFrame)
                let isLive: Bool = visible.intersects(cardFrame)
                let isLifted: Bool = lifted?.id == card.id || connecting == card.id
                let rasterized: CGFloat = rasterZoom ?? scale
                CardView(link: link, card: card, live: isLive, zoom: rasterized,
                         lifted: isLifted, place: worktree.place)
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
                .onTapGesture { tap(card.id, otherwise: { opened = card }) }
                .accessibilityAction(named: "Actions") { acting = .init(id: card.id) }
            }
        }
    }

    /// The light panel of each picture group behind its members, as the Mac's board.
    @ViewBuilder private func groupPanels(media: [Media], current: @escaping (UUID, CGRect) -> CGRect, place: @escaping (CGRect) -> CGRect) -> some View {
        ForEach(link.imageGroups) { group in
            let members: [CGRect] = media.filter { group.members.contains($0.id) }.map { current($0.id, $0.frame) }
            let area: CGRect = members.reduce(CGRect.null) { $0.union($1) }
            if !area.isNull {
                let panel: CGRect = place(area.insetBy(dx: -ImageGroup.padding, dy: -ImageGroup.padding))
                RoundedRectangle(cornerRadius: Theme.Radius.card + ImageGroup.padding / 2, style: .continuous)
                    .fill(Theme.color(Theme.Hex.group[group.color] ?? Theme.Hex.deep))
                    .frame(width: panel.width, height: panel.height)
                    .offset(x: panel.minX, y: panel.minY)
                    .allowsHitTesting(false)
            }
        }
    }

    /// The board laid out in its own points, then scaled and moved to the view; touches reach it only while not drawing.
    @ViewBuilder private func boardStack(cards: [Card], notes: [PostIt], media: [Media], streamed: [Element], sketches: [SketchItem], picked: [CGRect],
                                         board: CGRect, scale: CGFloat, origin: CGPoint, visible: CGRect, frame: @escaping (Card) -> CGRect,
                                         frameOf: @escaping (UUID) -> CGRect?, place: @escaping (CGRect) -> CGRect) -> some View {
        let layer = boardLayer(cards: cards, notes: notes, media: media, streamed: streamed, sketches: sketches, picked: picked, board: board,
                               scale: scale, visible: visible, frame: frame, frameOf: frameOf, place: place)
        layer
            .allowsHitTesting(sketch.tool == nil)
            .frame(width: board.width, height: board.height, alignment: .topLeading)
            .scaleEffect(scale, anchor: .topLeading)
            .offset(x: board.minX * scale - origin.x, y: board.minY * scale - origin.y)
    }

    /// A finger held at a screen point: lifts the movable element under it, if any.
    private func liftAt(_ point: CGPoint, origin: CGPoint, scale: CGFloat, cards: [Card], notes: [PostIt], media: [Media], streamed: [Element]) -> Bool {
        let atX: CGFloat = (point.x + origin.x) / scale
        let atY: CGFloat = (point.y + origin.y) / scale
        let at = CGPoint(x: atX, y: atY)
        // Drawn bottom to top; the Mac's browsers and simulators stay where the Mac puts them, but still lift for their actions.
        var layers: [(id: UUID, frame: CGRect, movable: Bool)] = []
        for n in notes { layers.append((id: n.id, frame: n.frame, movable: true)) }
        for m in media { layers.append((id: m.id, frame: m.frame, movable: true)) }
        for e in streamed { layers.append((id: e.id, frame: e.frame, movable: e.kind == "filetree" || e.kind == "chat")) }
        for c in cards { layers.append((id: c.id, frame: c.frame, movable: true)) }
        guard connecting == nil else { return false }
        let hit = layers.last { (layer: (id: UUID, frame: CGRect, movable: Bool)) -> Bool in layer.frame.contains(at) }
        guard let top = hit else {
            // No element there: the lines, or the cable tie, under the finger.
            let placed: [UUID: CGRect] = Dictionary(layers.map { ($0.id, $0.frame) }, uniquingKeysWith: { _, last in last })
            let frames: (UUID) -> CGRect? = { id in placed[id] }
            let lines = boardLines(frames, scale: scale)
            let (layout, hung) = Ropes.hang(lines, frames: frames)
            var routes: [UUID: Connections.Route] = [:]
            for (line, points) in hung { routes[line.id] = Connections.Route(points: points) }
            tieDrag = TieDrag(at: at, layout: layout, among: lines, routes: routes, reach: 14 / scale)
            return tieDrag != nil
        }
        let grab = CGPoint(x: at.x - top.frame.minX, y: at.y - top.frame.minY)
        lifted = (top.id, grab, top.frame)
        if top.movable { dragging = (top.id, top.frame) }
        return true
    }

    /// Pan and pinch with the fingers on the board, and carry the lifted element with the held one. Read live:
    /// several touches arrive between renders.
    private func navigate(_ previous: [CGPoint], _ current: [CGPoint], _ held: CGPoint?, fit: CGFloat, focus: CGRect, size: CGSize) {
        // Read live: several touches arrive between renders, so the values captured
        // by this body are already stale.
        let scale: CGFloat = zoom == 0 ? fit : zoom
        let originX: CGFloat = focus.midX * scale - size.width / 2 - offset.width
        let originY: CGFloat = focus.midY * scale - size.height / 2 - offset.height
        let origin = CGPoint(x: originX, y: originY)
        // Zoom around the fingers' centroid and pan with it: the board point under the
        // fingers stays under them.
        var next = scale
        if current.count >= 2 {
            let spread = { (points: [CGPoint]) -> CGFloat in
                let c = Self.centroid(points)
                var sum: CGFloat = 0
                for p in points { sum += hypot(p.x - c.x, p.y - c.y) }
                return sum
            }
            let before = spread(previous)
            if before > 1 { next = min(3, max(0.1, scale * spread(current) / before)) }
        }
        var newOrigin = origin
        if !current.isEmpty {
            let c0 = Self.centroid(previous), c1 = Self.centroid(current)
            let nx: CGFloat = (c0.x + origin.x) / scale * next - c1.x
            let ny: CGFloat = (c0.y + origin.y) / scale * next - c1.y
            newOrigin = CGPoint(x: nx, y: ny)
            zoom = next
            let w: CGFloat = focus.midX * next - size.width / 2 - newOrigin.x
            let h: CGFloat = focus.midY * next - size.height / 2 - newOrigin.y
            offset = CGSize(width: w, height: h)
        }
        if let held, tieDrag != nil { tieDrag?.point = CGPoint(x: (held.x + newOrigin.x) / next, y: (held.y + newOrigin.y) / next) }
        if let held, let lifted, var moved = dragging?.frame {
            let mx: CGFloat = (held.x + newOrigin.x) / next - lifted.grab.x
            let my: CGFloat = (held.y + newOrigin.y) / next - lifted.grab.y
            moved.origin = CGPoint(x: mx, y: my)
            dragging = (lifted.id, moved)
        }
    }

    /// The touches the board takes: its own (pan, pinch, lift) and the drawing finger's.
    fileprivate func touching<V: View>(_ view: V, board: CGRect, fitted: CGRect, origin: CGPoint, scale: CGFloat, fit: CGFloat, focus: CGRect, size: CGSize,
                                       context: SketchContext, cards: [Card], notes: [PostIt], media: [Media], streamed: [Element]) -> some View {
        view
        .onChange(of: sketch.tool == nil) { _, off in
            if !off { frozenBoard = board; return }
            // Back to the fitted board without the view jumping: keep what is on screen where it is.
            guard let frozen = frozenBoard else { return }
            frozenBoard = nil
            guard fitted != frozen else { return }
            let live: CGFloat = zoom == 0 ? fit : zoom
            zoom = live
            offset.width += (fitted.midX - frozen.midX) * live
            offset.height += (fitted.midY - frozen.midY) * live
        }
        .gesture(BoardTouches(
            sketching: sketch.tool != nil,
            sketch: { phase, point in touchSketch(phase, point, origin: origin, scale: scale, context) },
            lift: { point in liftAt(point, origin: origin, scale: scale, cards: cards, notes: notes, media: media, streamed: streamed) },
            move: { previous, current, held in navigate(previous, current, held, fit: fit, focus: focus, size: size) },
            end: {
                letGoOfTie(cards: cards, notes: notes, media: media, streamed: streamed, scale: zoom == 0 ? fit : zoom)
                if let dragging, let lifted {
                    // Let go where it was lifted: its actions, as the Mac's right click.
                    let dx: CGFloat = dragging.frame.minX - lifted.from.minX
                    let dy: CGFloat = dragging.frame.minY - lifted.from.minY
                    let live: CGFloat = zoom == 0 ? fit : zoom
                    let shift: CGFloat = hypot(dx, dy) * live
                    if shift < 8 { acting = .init(id: lifted.id) } else { link.place(dragging.id, at: dragging.frame) }
                } else if let lifted {
                    acting = .init(id: lifted.id)
                }
                dragging = nil
                withAnimation(.spring) { lifted = nil }
                // Glyphs are drawn again for the new size once the fingers lift, never during it.
                if zoom != 0 { rasterZoom = zoom }
            }))
    }

    /// Saves what the held finger did to lines or a cable tie; a tie let go in place asks to go.
    private func letGoOfTie(cards: [Card], notes: [PostIt], media: [Media], streamed: [Element], scale: CGFloat) {
        guard let drag = tieDrag else { return }
        tieDrag = nil
        let frames: [UUID: CGRect] = Dictionary(cards.map { ($0.id, $0.frame) } + notes.map { ($0.id, $0.frame) } + media.map { ($0.id, $0.frame) }
            + streamed.map { ($0.id, $0.frame) }, uniquingKeysWith: { a, _ in a })
        let lines = link.lines.filter { frames[$0.a] != nil && frames[$0.b] != nil }
        if drag.distance * scale >= 8 {
            for change in drag.changes(in: lines, snap: 20 / scale) { link.setTie(change.tie, lines: change.lines) { frames[$0].map(Self.middle) } }
        } else if !lines.held(by: drag.tie.id).isEmpty {
            untying = drag.tie
        }
    }

    /// One finger's touch while drawing, from screen points to board points.
    private func touchSketch(_ phase: SketchPhase, _ point: CGPoint, origin: CGPoint, scale: CGFloat, _ context: SketchContext) {
        let at = CGPoint(x: (point.x + origin.x) / scale, y: (point.y + origin.y) / scale)
        switch phase {
        case .began: sketch.began(at: at, context)
        case .moved: sketch.dragged(to: at, context)
        case .ended: sketch.ended(at: at, context)
        case .cancelled: sketch.cancel()
        }
    }

    /// What a touch needs to know of the board while drawing, and the boxes of what is picked.
    private func sketchState(stored: [SketchItem], shown: [SketchItem], cards: [Card], others: [UUID: CGRect], frameOf: @escaping (UUID) -> CGRect?,
                             current: (UUID, CGRect) -> CGRect, scale: CGFloat) -> (SketchContext, [CGRect]) {
        let frames: SketchRenderer.Frames = { id in
            if let rect = frameOf(id) { return rect }
            guard let item = shown.first(where: { $0.id == id }) else { return nil }
            return SketchRenderer.outerFrame(of: item) { _ in nil }
        }
        var elements: [(id: UUID, frame: CGRect)] = cards.map { (id: $0.id, frame: current($0.id, $0.frame)) }
        for (id, rect) in others { elements.append((id: id, frame: current(id, rect))) }
        let picked: [CGRect] = shown.filter { sketch.selection.contains($0.id) }.map { SketchRenderer.outerFrame(of: $0, frames: frames) }
        return (SketchContext(items: stored, frames: frames, elements: elements, zoom: scale), picked)
    }

    /// Wires what a finished touch does to the board: save through the link, ask for a label's text.
    private func wireSketch() {
        sketch.worktree = worktree.path
        sketch.organization = worktree.organization
        sketch.commit = { [link] before, after in link.commitSketches(before: before, after: after) }
        sketch.askText = { item in
            label = item.text
            labeling = item
        }
    }

    private func saveLabel() {
        guard let item = labeling else { return }
        var edited = item
        edited.text = label.trimmingCharacters(in: .whitespacesAndNewlines)
        labeling = nil
        let stored = link.sketches.first { $0.id == item.id }
        if edited.text.isEmpty { if let stored { sketch.saved([stored], []) } } else { sketch.saved(stored.map { [$0] } ?? [], [edited]) }
    }

    /// The drawing tools, at the bottom while drawing is on: each tool, the colors, and what to do with what is picked.
    @ViewBuilder private var sketchBar: some View {
        if let tool = sketch.tool {
            VStack(spacing: 8) {
                HStack {
                    Text(tool.hint).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                    Spacer(minLength: 8)
                    Button { withAnimation(.snappy) { sketch.tool = nil; sketch.select([]) } } label: { Text("Done").padding(.horizontal, 6) }
                        .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
                        .accessibilityHint("Closes the drawing tools.")
                }
                ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 6) {
                    ForEach(SketchTool.allCases) { option in
                        let on = option == tool
                        Button { withAnimation(.snappy) { sketch.tool = option; if option != .select { sketch.select([]) } } } label: {
                            Image(systemName: option.symbol).frame(width: 22, height: 22)
                        }
                        .buttonStyle(SolidButton(fill: on ? Theme.accent : Theme.surfaceDeep, text: on ? Theme.onAccent : Theme.ink))
                        .accessibilityLabel(option.title)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                } }
                ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 6) {
                    Button { withAnimation(.snappy) { sketch.undo() } } label: { Image(systemName: "arrow.uturn.backward").frame(width: 22, height: 22) }
                        .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: sketch.canUndo ? Theme.ink : Theme.faint))
                        .disabled(!sketch.canUndo)
                        .accessibilityLabel("Undo")
                        .accessibilityHint("Takes back the last change to the drawings.")
                    Button { withAnimation(.snappy) { sketch.redo() } } label: { Image(systemName: "arrow.uturn.forward").frame(width: 22, height: 22) }
                        .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: sketch.canRedo ? Theme.ink : Theme.faint))
                        .disabled(!sketch.canRedo)
                        .accessibilityLabel("Redo")
                        .accessibilityHint("Brings back what Undo took back.")
                    ForEach(SketchRenderer.palette, id: \.self) { name in
                        let on = name == sketch.color
                        Button {
                            let items = link.sketches.filter { $0.worktree == worktree.path }
                            withAnimation(.snappy) { sketch.setColor(name, SketchContext(items: items, frames: { _ in nil }, elements: [], zoom: 1)) }
                        } label: {
                            ZStack {
                                Circle().fill(Theme.color(SketchRenderer.hex(name))).frame(width: 18, height: 18)
                                // The picked color: a ring set apart from the swatch, so it reads on any color.
                                if on { Circle().strokeBorder(Theme.ink, lineWidth: 2).frame(width: 26, height: 26) }
                            }
                            .frame(width: 26, height: 26)
                        }
                        .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
                        .accessibilityLabel(name.capitalized)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                    if !sketch.selection.isEmpty {
                        Button {
                            let items = link.sketches.filter { $0.worktree == worktree.path }
                            withAnimation(.snappy) { sketch.deleteSelection(SketchContext(items: items, frames: { _ in nil }, elements: [], zoom: 1)) }
                        } label: { Image(systemName: "trash").frame(width: 22, height: 22) }
                            .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
                            .accessibilityLabel("Delete")
                            .accessibilityHint("Takes what is picked off the board.")
                        if let text = link.sketches.first(where: { sketch.selection.contains($0.id) && $0.kind == .text }) {
                            Button { label = text.text; labeling = text } label: { Image(systemName: "pencil").frame(width: 22, height: 22) }
                                .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
                                .accessibilityLabel("Edit label")
                        }
                    }
                } }
            }
            .padding(12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
            .padding(16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// A tap on a tile: a chat opens its page, an event source its page (a channel's element is its source's card), a file tree its folder, a browser or simulator its stream; the rest only show.
    private func open(_ element: Element) {
        if element.kind == "chat" { chatting = element } else if element.kind == "eventchannel" { listening = link.eventSources.first { $0.id == element.id || ($0.channels ?? []).contains { $0.id == element.id } } } else if element.kind == "filetree" { browsing = link.fileTrees.first { $0.id == element.id } } else if element.streams { watching = element }
    }

    var body: some View {
        dialogs(chrome(canvas))
    }

    /// The board itself: its layers, and the touches that move, lift and draw on it.
    @ViewBuilder private var canvas: some View {
        #if DEBUG
        let _ = DebugPerf.count("canvas")
        #endif
        let cards = link.cards(in: worktree.path)
        let notes = link.postIts.filter { $0.worktree == worktree.path }
        let media = link.media.filter { $0.worktree == worktree.path }
        let streamed = link.tiles(in: worktree.path, organization: worktree.organization)
        let stored = link.sketches.filter { $0.worktree == worktree.path && $0.organizationID == (worktree.organization ?? OrganizationHome.defaultID) }
            .sorted { $0.z < $1.z }
        let sketches = sketch.shown(stored)
        let others = Dictionary(notes.map { ($0.id, $0.frame) } + media.map { ($0.id, $0.frame) } + streamed.map { ($0.id, $0.frame) },
                                uniquingKeysWith: { a, _ in a })
        GeometryReader { geometry in
            let drawn: [CGRect] = stored.map { item in SketchRenderer.outerFrame(of: item) { _ in nil } }
            let bounds = (cards.map(\.frame) + Array(others.values) + drawn).reduce(CGRect.null) { $0.union($1) }
            let fitted = bounds.isNull ? CGRect(x: 0, y: 0, width: 1, height: 1) : bounds.insetBy(dx: -40, dy: -40)
            let board: CGRect = frozenBoard ?? fitted
            // Starts with every element in view, as the Mac frames a board.
            let focus = board
            let fit: CGFloat = min(1, geometry.size.width / focus.width, geometry.size.height / focus.height)
            let scale: CGFloat = zoom == 0 ? fit : zoom
            let originX: CGFloat = focus.midX * scale - geometry.size.width / 2 - offset.width
            let originY: CGFloat = focus.midY * scale - geometry.size.height / 2 - offset.height
            let origin = CGPoint(x: originX, y: originY)
            #if DEBUG
            // Each element's board frame and where it lands on screen, once per layout change.
            let _ = DebugLayout.log(scale: scale, origin: origin, [("card", cards.map { ($0.name, $0.frame) }), ("postit", notes.map { ($0.name, $0.frame) }), ("image", media.map { ($0.name, $0.frame) })])
            #endif
            // What the screen shows, in board points: only cards there draw live.
            let visible = CGRect(x: origin.x / scale, y: origin.y / scale, width: geometry.size.width / scale, height: geometry.size.height / scale)
            let current: (UUID, CGRect) -> CGRect = { id, rect in
                if let dragging, dragging.id == id { return dragging.frame }
                return rect
            }
            let frame: (Card) -> CGRect = { card in current(card.id, card.frame) }
            let frameOf: (UUID) -> CGRect? = { id in
                let ofCard: CGRect? = cards.first(where: { $0.id == id })?.frame
                guard let rect: CGRect = ofCard ?? others[id] else { return nil }
                return current(id, rect)
            }
            let place: (CGRect) -> CGRect = { rect in rect.offsetBy(dx: -board.minX, dy: -board.minY) }
            let (context, picked) = sketchState(stored: stored, shown: sketches, cards: cards, others: others, frameOf: frameOf, current: current, scale: scale)

            ZStack(alignment: .topLeading) {
                Theme.canvas
                DotGrid(origin: origin, scale: scale)
                // The board, laid out once in its own points; panning and zooming only move and
                // scale it as a whole.
                boardStack(cards: cards, notes: notes, media: media, streamed: streamed, sketches: sketches, picked: picked, board: board,
                           scale: scale, origin: origin, visible: visible, frame: frame, frameOf: frameOf, place: place)
            }
            .clipped()  // nothing of the board under the top bar
            .background(Theme.canvas.ignoresSafeArea())
            .contentShape(Rectangle())
            .modifier(Touching(canvas: self, board: board, fitted: fitted, origin: origin, scale: scale, fit: fit, focus: focus, size: geometry.size, context: context,
                               cards: cards, notes: notes, media: media, streamed: streamed))
            .sensoryFeedback(.impact(weight: .medium), trigger: lifted?.id ?? tieDrag?.tie.id) { _, now in now != nil }
            .onAppear { if rasterZoom == nil { rasterZoom = scale } }
            .overlay {
                if cards.isEmpty, others.isEmpty {
                    SkyBlobEmptyState()
                }
            }
        }
    }

    /// What sits over the board and how the page behaves around it.
    private func chrome<V: View>(_ view: V) -> some View {
        view
        .overlay(alignment: .bottom) { connectBar }
        .overlay(alignment: .bottom) { sketchBar }
        .onAppear { wireSketch() }
        .overlay(alignment: .topTrailing) { zenTools }
        .toolbar(zen ? .hidden : .visible, for: .navigationBar)
        .statusBarHidden(zen)
        .navigationTitle(worktree.title)
        .onAppear { WaitingBanner.board = worktree }
        #if DEBUG
        // `-leaveAfterTyping YES`: the terminal closed after typing; leave the board too, so the
        // agent's decision finds the user on another screen.
        .onChange(of: opened) { before, now in
            if before != nil, now == nil, UserDefaults.standard.bool(forKey: "leaveAfterTyping"), !DebugOnce.left {
                DebugOnce.left = true
                // After the terminal's own pop has settled: a dismiss during it is dropped.
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    DebugTerm.log("test: leaving the board")
                    NotificationCenter.default.post(name: DebugTerm.leaveBoard, object: nil)
                }
            }
        }
        #endif
        .onDisappear { if WaitingBanner.board == worktree { WaitingBanner.board = nil } }
        .toolbarBackground(.visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $opened) { card in TerminalPage(link: link, card: card) }
        .navigationDestination(item: $watching) { element in StreamPage(link: link, element: element) }
        .navigationDestination(item: $chatting) { element in ChatPage(link: link, element: element) }
        .navigationDestination(item: $listening) { source in EventSourcePage(link: link, id: source.id) }
        .navigationDestination(item: $browsing) { tree in FileTreePage(link: link, name: tree.name, root: tree.worktree) }
        #if DEBUG
        // `-perf YES` logs fps; `-zoom <scale>` sets the zoom; `-autoPan YES` pans back and forth
        // as a finger would, for measuring without touching the simulator.
        .task {
            DebugPerf.shared.start()
            // Once per launch: coming back from a card shows the board again, and must not
            // open it, or ask, a second time.
            guard !DebugOnce.canvas else { return }
            DebugOnce.canvas = true
            await debugTestBoard()
            // `-answerDecision <ok|letter>`: once an agent here opens a decision, answers it as its
            // balloon's button does (after `-answerDelay` seconds, 10 by default, for screenshots), then logs the agent's lines
            // that say ANSWER.
            if let answer = DebugLaunch.value("answerDecision") { Task { @MainActor [link, worktree] in
                var asked: Decision?
                for _ in 0..<600 where asked == nil {
                    asked = link.decisions.first { decision in link.cards(in: worktree.path).contains { $0.id == decision.agent } }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                if let asked {
                    DebugTerm.log("decision: opened \"\(asked.ask.question)\"")
                    try? await Task.sleep(nanoseconds: UInt64(DebugLaunch.value("answerDelay").flatMap(Double.init) ?? 10) * 1_000_000_000)
                    link.send(BoardSay.answerDecision(asked.id, answer == "ok" ? .ok : .option(answer)))
                    DebugTerm.log("decision: answered \(answer)")
                    for _ in 0..<120 {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        let lines = link.session(asked.agent).withTerminal { $0.screenText() }.filter { $0.contains("ANSWER") }
                        if lines.contains(where: { !$0.contains("<") }) { DebugTerm.log("decision: agent shows \(lines)"); break }
                    }
                } else {
                    DebugTerm.log("decision: none opened")
                }
            } }
            // `-openStream YES`: the first streamed card, full screen, once it is on the board.
            if UserDefaults.standard.bool(forKey: "openStream") {
                for _ in 0..<30 where watching == nil {
                    watching = link.elements.first { $0.worktree == worktree.path && $0.streams }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
            if let value = DebugLaunch.value("zoom"), let scale = Double(value) { zoom = scale; rasterZoom = scale }
            guard UserDefaults.standard.bool(forKey: "autoPan") else { return }
            let start = Date()
            while !Task.isCancelled {
                let t = Date().timeIntervalSince(start)
                offset = CGSize(width: sin(t * 1.5) * 220, height: cos(t * 1.1) * 160)
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
        }
        #endif
    }

    /// The prompts and sheets the board opens.
    private func dialogs<V: View>(_ view: V) -> some View {
        view
        .sheet(item: $editing) { note in
            NavigationStack {
                TextEditor(text: $text)
                    .font(Theme.Font.body).foregroundStyle(Theme.ink)
                    .padding(12)
                    .background(Theme.surface)
                    .navigationTitle(note.name)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editing = nil } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") {
                                link.writePostIt(note.id, text)
                                editing = nil
                            }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
        }
        .toolbar { boardTools }
        .sheet(item: $acting, onDismiss: act) { item in
            ItemActions(link: link, id: item.id) { chosen = (item.id, $0) }
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $name)
            Button("Rename") { if let renaming { link.rename(renaming, to: name) } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete \(deleting.map(link.elementName) ?? "")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) { if let deleting { link.remove(deleting) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This can't be undone.")
        }
        .alert("Disconnect \(unlinking.map { link.elementName($0.a) } ?? "") and \(unlinking.map { link.elementName($0.b) } ?? "")?",
               isPresented: Binding(get: { unlinking != nil }, set: { if !$0 { unlinking = nil } })) {
            if let line = unlinking, let ties = line.ties {
                Button("Release from cable ties") {
                    for tie in ties { link.setTie(tie, lines: link.lines.held(by: tie.id).subtracting([line.id])) { _ in nil } }
                }
            }
            Button("Disconnect", role: .destructive) { if let unlinking { link.removeLine(unlinking.id) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("They stop reaching each other along this line.")
        }
        .alert("Remove the cable tie?", isPresented: Binding(get: { untying != nil }, set: { if !$0 { untying = nil } })) {
            Button("Remove", role: .destructive) { if let untying { link.setTie(untying, lines: []) { _ in nil } } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The lines it holds stay connected.")
        }
        .alert("New post-it", isPresented: $addingPostIt) {
            TextField("Text", text: $draft)
            Button("Add") { link.addPostIt(draft, to: worktree.path) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Shows on this worktree's board.")
        }
        .fullScreenCover(item: $marking) { picture in ImageMarksPage(link: link, item: picture) }
        .sheet(isPresented: $addingRunner) { RunnerSheet(link: link, worktree: worktree.path) }
        .alert("Label", isPresented: Binding(get: { labeling != nil }, set: { if !$0 { labeling = nil } })) {
            TextField("Text", text: $label)
            Button("Save") { saveLabel() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Shows on the board for everyone. Leave it empty to remove a label.")
        }
    }

    /// A post-it, picture or stream on the board: its ring while held or drawing a line, its actions for VoiceOver.
    private func held(_ view: some View, _ id: UUID, at rect: CGRect) -> some View {
        view.focusRing(lifted?.id == id || connecting == id)
            .frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
            .accessibilityAction(named: "Actions") { acting = .init(id: id) }
    }

    private func edit(_ note: PostIt) {
        text = note.text
        editing = note
    }

    /// A tap picks the other end of the line being drawn, or does what it otherwise does.
    private func tap(_ id: UUID, otherwise: () -> Void) {
        guard let from = connecting else { return otherwise() }
        link.drawLine(from: from, to: id)
        withAnimation(.snappy) { connecting = nil }
    }

    /// What the actions sheet asked for, once it is gone: a prompt can't show over it.
    private func act() {
        guard let id = chosen?.id, let choice = chosen?.choice else { return }
        chosen = nil
        switch choice {
        case .rename: name = link.elementName(id); renaming = id
        case .connect: withAnimation(.snappy) { connecting = id }
        case .delete: deleting = id
        }
    }

    /// The element tools: what can be added to this board.
    @ToolbarContentBuilder private var boardTools: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button { withAnimation(.smooth) { zen = true } } label: { Image(systemName: "figure.mind.and.body") }
                .accessibilityLabel("Zen mode")
                .accessibilityHint("Hides everything but the canvas, its tools, and Needs you.")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button { withAnimation(.snappy) { sketch.tool = sketch.tool == nil ? .pen : nil; sketch.select([]) } } label: { Image(systemName: "pencil.tip.crop.circle") }
                .accessibilityLabel("Draw")
                .accessibilityHint("Shows the drawing tools: draw, mark and write on the board with a finger.")
                .accessibilityAddTraits(sketch.tool != nil ? .isSelected : [])
        }
        ToolbarItem(placement: .topBarTrailing) { addMenu }
    }

    @ViewBuilder private var connectBar: some View {
        if let connecting {
            HStack(spacing: 12) {
                Text("Tap what to connect \(link.elementName(connecting)) to.")
                    .font(Theme.Font.label).foregroundStyle(Theme.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Cancel") { withAnimation(.snappy) { self.connecting = nil } }
                    .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
            }
            .padding(12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
            .padding(16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder private var zenTools: some View {
        // The bar steps aside in zen; its tools and the way out float over the canvas.
        if zen {
            HStack(spacing: 6) {
                addMenu.buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
                Button { withAnimation(.smooth) { zen = false } } label: { Image(systemName: "figure.walk") }
                    .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
                    .accessibilityLabel("Leave zen mode")
                    .accessibilityHint("Brings back the bar.")
            }
            .padding(.horizontal, 12).padding(.top, 4)
            .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .topTrailing)))
        }
    }

    private func addToBoard(_ element: HostLink.NewElement) {
        // The Mac's board shows the new card; there is nothing to report back here.
        Task { _ = await link.add(element, to: worktree.path, organization: worktree.organization) }
    }

    private var addMenu: some View {
        Menu {
            Section("Agent") {
                ForEach(AgentCatalog.all, id: \.id) { provider in
                    Button { link.addAgent(provider, to: worktree.path) } label: {
                        Text(provider.title)
                        Text(provider.subtitle.isEmpty ? "Starts a new conversation in this worktree." : provider.subtitle)
                    }
                }
            }
            // Browsers and simulators run on the Mac, which adds them.
            if link.host.isMac {
                Section("Board") {
                    Button { addToBoard(.browser("desktop")) } label: {
                        Text("Browser")
                        Text("A web page you and connected agents can use.")
                    }
                    Button { addToBoard(.browser("phone")) } label: {
                        Text("Phone browser")
                        Text("The page at a phone's size, with touch.")
                    }
                    Button { addToBoard(.simulator("ios")) } label: {
                        Text("iOS Simulator")
                        Text("A phone agents can tap and read.")
                    }
                }
            }
            Button { addingRunner = true } label: {
                Text("Runner")
                Text("Keeps a command running, like a dev server.")
            }
            Button {
                let chat = link.addChat(to: worktree.path)
                withAnimation(.snappy) { connecting = chat }
            } label: {
                Text("Chat")
                Text("Talk to connected agents here; tap an agent next to connect it.")
            }
            Button { draft = ""; addingPostIt = true } label: {
                Text("Post-it")
                Text("A note every connected agent can read.")
            }
        } label: { Image(systemName: "plus") }
        .accessibilityLabel("Add")
    }
}

#if DEBUG
/// What a DEBUG launch does only once, though its screen shows again.
@MainActor enum DebugOnce {
    static var left = false
    static var canvas = false
    static var typed = false
}

extension CanvasView {
    /// A throwaway board on the host, only for worktrees named `phone-test-…`:
    /// `-testAgent YES` makes the folder a git repository if it isn't one, adds an agent card
    /// when there is none and opens it; `-removeTest YES` takes its cards off and deletes the folder.
    func debugTestBoard() async {
        let path = worktree.path
        guard (path as NSString).lastPathComponent.hasPrefix("phone-test-") else { return }
        let defaults = UserDefaults.standard
        guard ["testAgent", "testRunner", "testBoard", "prepareTest", "removeTest"].contains(where: defaults.bool(forKey:)) else { return }
        while link.phase != .connected { try? await Task.sleep(nanoseconds: 300_000_000) }
        // Read-only: which phone-test folders the host still has.
        let left = await link.run("sh", ["-c", "ls -d \"$HOME\"/agentboard/projects/phone-test-* 2>/dev/null; true"])
        DebugTerm.log("test: folders left: \(String(decoding: left?.output ?? Data(), as: UTF8.self).split(separator: "\n"))")
        if defaults.bool(forKey: "removeTest") {
            for card in link.cards(in: path) { link.send(BoardSay.removeCard(card.id)) }
            for note in link.postIts where note.worktree == path { link.send(BoardSay.json(["removePostIt": ["_0": note.id.uuidString]])) }
            for item in link.media where item.worktree == path { link.send(BoardSay.json(["removeImage": ["_0": item.id.uuidString]])) }
            _ = await link.run("rm", ["-rf", path])
            return
        }
        let setup = "[ -d \"$1/.git\" ] || { mkdir -p \"$1\" && cd \"$1\" && git init -q && git -c user.name=phone-test -c user.email=phone-test@localhost commit -q --allow-empty -m init; }"
        DebugTerm.log("test: setting up \(path)")
        let ran = await link.run("sh", ["-c", setup, "sh", path])
        DebugTerm.log("test: setup status \(ran?.status ?? -1), agents \(link.cards(in: path).count), provider \(AgentCatalog.all.first?.id ?? "none")")
        // `-prepareTest YES`: only the folder, for a UI test that adds the cards itself.
        if defaults.bool(forKey: "prepareTest") { return }
        // `-testBoard YES`: an agent, a post-it and a picture, left closed, to compare with the Mac.
        if defaults.bool(forKey: "testBoard") {
            if !link.cards(in: path).contains(where: { $0.runner == nil }), let provider = AgentCatalog.all.first { link.addAgent(provider, to: path) }
            if !link.postIts.contains(where: { $0.worktree == path }) { link.addPostIt("# Plan\n- one\n- two", to: path) }
            if !link.media.contains(where: { $0.worktree == path }) { await link.debugAddImage(to: path) }
            return
        }
        // `-testRunner YES`: a shell runner instead, for typing into a plain prompt.
        let runner = defaults.bool(forKey: "testRunner")
        let wanted = { (card: Card) in (card.runner != nil) == runner }
        if !link.cards(in: path).contains(where: wanted) {
            if runner { link.addRunner("", to: path) } else if let provider = AgentCatalog.all.first { link.addAgent(provider, to: path) }
        }
        for _ in 0..<100 {
            if let card = link.cards(in: path).first(where: wanted) { DebugTerm.log("test: opening \(card.id)"); opened = card; return }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }
}
#endif

/// The canvas's dot grid (the Mac's `SkyCanvas`): a dot every 22 board points, moving and
/// scaling with the board. Zoomed far out it keeps every other dot, so it never thickens into a haze.
struct DotGrid: View {
    let origin: CGPoint
    let scale: CGFloat

    var body: some View {
        Canvas { context, size in
            var step: CGFloat = 22 * scale
            while step < 11 { step *= 2 }
            let r = max(0.5, scale)
            var dots = Path()
            var x = (-origin.x).truncatingRemainder(dividingBy: step)
            if x < 0 { x += step }
            while x < size.width {
                var y = (-origin.y).truncatingRemainder(dividingBy: step)
                if y < 0 { y += step }
                while y < size.height {
                    dots.addEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
                    y += step
                }
                x += step
            }
            context.fill(dots, with: .color(Theme.dot))
        }
        .allowsHitTesting(false)
    }
}

/// A card's solid title bar, as the Mac's `CardFrame`: its icon, its name, and on the right
/// whatever state it shows.
struct CardHeader<Icon: View, Trailing: View>: View {
    let name: String
    @ViewBuilder let icon: Icon
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 8) {
            icon.frame(width: 14, height: 14)
            Text(name).font(Theme.Font.label).foregroundStyle(Theme.ink).lineLimit(1)
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 12).frame(height: 34)
        .background(Theme.surfaceDeep)
    }
}

extension CardHeader where Trailing == EmptyView {
    init(name: String, @ViewBuilder icon: () -> Icon) { self.init(name: name, icon: icon, trailing: { EmptyView() }) }
}

/// A card's glyph: Claude's own mark in its orange, a runner's play box, other agents a generic
/// glyph in their catalog brand color (the Mac's `CardFrame.agentIcon`).
struct AgentIcon: View {
    let providerID: String

    var body: some View {
        if providerID == "runner" {
            Image(systemName: "play.rectangle").font(Theme.Font.label).foregroundStyle(Theme.inkMuted)
        } else if providerID == "claude", let mark = Self.claudeMark {
            Image(decorative: mark, scale: Self.markScale).resizable().scaledToFit()
        } else {
            Image(systemName: "chevron.left.forwardslash.chevron.right").font(Theme.Font.caption.weight(.semibold))
                .foregroundStyle(AgentCatalog.provider(id: providerID)?.brandColor.map(Theme.color) ?? Theme.ink)
        }
    }

    /// Drawn once, sharp up to the board's largest zoom on a 3x screen.
    private static let markScale: CGFloat = 9
    /// The Mac's ClaudeSymbol.svg path; that resource isn't in the phone's bundle.
    private static let claudeMark: CGImage? = {
        guard let brand = AgentCatalog.provider(id: "claude")?.brandColor else { return nil }
        let color = String(format: "#%06X", brand)
        let path = "m19.6 66.5 19.7-11 .3-1-.3-.5h-1l-3.3-.2-11.2-.3L14 53l-9.5-.5-2.4-.5L0 49l.2-1.5 2-1.3 2.9.2 6.3.5 9.5.6 6.9.4L38 49.1h1.6l.2-.7-.5-.4-.4-.4L29 41l-10.6-7-5.6-4.1-3-2-1.5-2-.6-4.2 2.7-3 3.7.3.9.2 3.7 2.9 8 6.1L37 36l1.5 1.2.6-.4.1-.3-.7-1.1L33 25l-6-10.4-2.7-4.3-.7-2.6c-.3-1-.4-2-.4-3l3-4.2L28 0l4.2.6L33.8 2l2.6 6 4.1 9.3L47 29.9l2 3.8 1 3.4.3 1h.7v-.5l.5-7.2 1-8.7 1-11.2.3-3.2 1.6-3.8 3-2L61 2.6l2 2.9-.3 1.8-1.1 7.7L59 27.1l-1.5 8.2h.9l1-1.1 4.1-5.4 6.9-8.6 3-3.5L77 13l2.3-1.8h4.3l3.1 4.7-1.4 4.9-4.4 5.6-3.7 4.7-5.3 7.1-3.2 5.7.3.4h.7l12-2.6 6.4-1.1 7.6-1.3 3.5 1.6.4 1.6-1.4 3.4-8.2 2-9.6 2-14.3 3.3-.2.1.2.3 6.4.6 2.8.2h6.8l12.6 1 3.3 2 1.9 2.7-.3 2-5.1 2.6-6.8-1.6-16-3.8-5.4-1.3h-.8v.4l4.6 4.5 8.3 7.5L89 80.1l.5 2.4-1.3 2-1.4-.2-9.2-7-3.6-3-8-6.8h-.5v.7l1.8 2.7 9.8 14.7.5 4.5-.7 1.4-2.6 1-2.7-.6-5.8-8-6-9-4.7-8.2-.5.4-2.9 30.2-1.3 1.5-3 1.2-2.5-2-1.4-3 1.4-6.2 1.6-8 1.3-6.4 1.2-7.9.7-2.6v-.2H49L43 72l-9 12.3-7.2 7.6-1.7.7-3-1.5.3-2.8L24 86l10-12.8 6-7.9 4-4.6-.1-.5h-.3L17.2 77.4l-4.7.6-2-2 .2-3 1-1 8-5.5Z"
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 100 100\"><path fill=\"\(color)\" d=\"\(path)\"/></svg>"
        return (try? SVGDiagram(svg))?.image(size: CGSize(width: 14, height: 14), scale: markScale)
    }()
}

/// A post-it; tapping it edits its text.
struct PostItView: View {
    let note: PostIt

    /// As the Mac's post-it card: a solid title bar, the text in the board's hand at board size;
    /// what doesn't fit the card scrolls.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CardHeader(name: note.name) { Image(systemName: "note.text").font(Theme.Font.label).foregroundStyle(Theme.inkMuted) }
            // Only a text that needs it gets a scroll view, which draws softer when zoomed in.
            ViewThatFits(in: .vertical) {
                content
                ScrollView { content }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.surface)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    private var content: some View {
        PostItText(markdown: note.text)
            .padding(EdgeInsets(top: 4, leading: 16, bottom: 16, trailing: 16))
            .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// A post-it's markdown, line by line as the Mac's `MarkdownText` shows it: headings, lists, task
/// boxes and simple tables in the hand font; inline styles through SwiftUI's markdown.
/// shortcut: one line per block (no wrapped list items, quotes or code blocks); parse blocks if post-its need them.
struct PostItText: View {
    let markdown: String

    var body: some View {
        let lines = markdown.components(separatedBy: "\n")
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(Self.blocks(lines).enumerated()), id: \.offset) { _, block in
                switch block {
                case .table(let rows):
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { index, cells in
                            GridRow { ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in text(cell, bold: index == 0) } }
                        }
                    }
                case .line(let line):
                    row(line)
                }
            }
        }
    }

    enum Block { case line(String), table([[String]]) }

    /// Runs of `| a | b |` lines become one table; their `| --- |` rule is dropped.
    static func blocks(_ lines: [String]) -> [Block] {
        var blocks: [Block] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("|") else { blocks.append(.line(line)); continue }
            let cells = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "|")).components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            if cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "-:".contains($0) } }) { continue }
            if case .table(let rows) = blocks.last { blocks[blocks.count - 1] = .table(rows + [cells]) } else { blocks.append(.table([cells])) }
        }
        return blocks
    }

    @ViewBuilder private func row(_ line: String) -> some View {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let depth = CGFloat(line.prefix { $0 == " " }.count / 2) * 18
        if let level = [3, 2, 1].first(where: { trimmed.hasPrefix(String(repeating: "#", count: $0) + " ") }) {
            text(String(trimmed.dropFirst(level + 1)), size: [24, 20, 17][level - 1], bold: true)
        } else if let marker = Self.marker(trimmed) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker.glyph).font(Theme.Font.hand(size: 15)).foregroundStyle(Theme.accentText)
                text(marker.rest)
            }
            .padding(.leading, depth)
        } else {
            text(line)
        }
    }

    /// A list item's box or bullet and its words.
    static func marker(_ line: String) -> (glyph: String, rest: String)? {
        for (prefix, glyph) in [("- [ ] ", "☐"), ("- [x] ", "☑"), ("- [X] ", "☑"), ("* [ ] ", "☐"), ("* [x] ", "☑"), ("- ", "•"), ("* ", "•")]
        where line.hasPrefix(prefix) { return (glyph, String(line.dropFirst(prefix.count))) }
        return nil
    }

    private func text(_ string: String, size: CGFloat = 15, bold: Bool = false) -> some View {
        Text(LocalizedStringKey(string)).font(Theme.Font.hand(size: size, bold: bold))
            .foregroundStyle(bold ? Theme.ink : Theme.ink.opacity(0.85))
    }
}

/// A picture or a video, brought from the host when it first shows.
struct MediaView: View {
    let link: HostLink
    let item: Media

    /// As the Mac's image card: a video keeps its title bar; a picture has no frame, only its name over it, and a
    /// gallery's other pictures lie piled behind it, turned a little, like cards.
    var body: some View {
        if item.isVideo {
            VStack(spacing: 0) {
                CardHeader(name: item.name) { Image(systemName: "film").font(Theme.Font.label).foregroundStyle(Theme.inkMuted) }
                content(item.file)
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .task { link.fetch(item.file) }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Text(item.name).font(Theme.Font.label).foregroundStyle(Theme.inkMuted).lineLimit(1)
                    if let stack = item.stack, !stack.isEmpty {
                        Text("\(stack.count + 1) pictures").font(Theme.Font.caption).foregroundStyle(Theme.inkMuted.opacity(0.8))
                    }
                }
                .padding(.horizontal, 4)
                .frame(height: 32, alignment: .center)
                ZStack {
                    ForEach(Array((item.stack ?? []).prefix(3).enumerated().reversed()), id: \.offset) { depth, picture in
                        let side: CGFloat = depth % 2 == 0 ? 1 : -1
                        content(picture.file)
                            .opacity(0.85)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                            .rotationEffect(.degrees(side * (2.5 + Double(depth))))
                            .offset(x: side * CGFloat(depth + 1) * 3, y: CGFloat(depth + 1) * 5)
                    }
                    content(item.file)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                }
            }
            .task { item.pictures.prefix(4).forEach { link.fetch($0.file) } }
        }
    }

    /// One file shown: the picture or the clip, a plain fill until it arrives (a spinner per card would keep a still board busy).
    private func content(_ file: String) -> some View {
        ZStack {
            Theme.surfaceDeep
            if let data = link.files[file] {
                if item.isVideo {
                    VideoCard(data: data, name: file)
                } else if let image = Thumbnails.image(file, data: data, width: item.frame.width) {
                    // The card keeps the top picture's proportions; a piled one of another shape fills it, cropped.
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
        }
        .clipped()
    }
}

extension Card: Hashable {
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// A terminal card: a solid header, the live screen under it, and the agent's decisions in
/// a balloon at its left. Held, it wears the accent ring, as a focused card on the Mac.
struct CardView: View {
    let link: HostLink
    let card: Card
    let live: Bool
    let zoom: CGFloat
    let lifted: Bool
    /// Project and worktree, for the decision balloon's band.
    let place: String

    var body: some View {
        #if DEBUG
        let _ = DebugPerf.count("card")
        #endif
        content
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(Theme.accent.opacity(lifted ? 1 : 0), lineWidth: 2)
                    .animation(.spring, value: lifted)
            }
    }

    private var content: some View {
        VStack(spacing: 0) {
            CardHeader(name: card.name) { AgentIcon(providerID: card.providerID) } trailing: {
                CardStatusPill(status: link.status(of: card))
            }
            if card.runner != nil { RunnerStrip(link: link, card: card).allowsHitTesting(false) }
            // As the Mac's card: the terminal inset 12 points on the card's surface.
            MetalTerminal(session: link.session(card.id), live: live, zoom: zoom)
                .allowsHitTesting(false)
                .padding([.horizontal, .bottom], 12)
                .background(Theme.surface)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        // As the Mac's: left of the card, its top at the card's, the wedge pointing at it.
        .overlay(alignment: .topLeading) {
            Group {
                if let sequence = link.decisionSequence(of: card.id) {
                    DecisionBalloon(link: link, sequence: sequence, name: card.name, place: place)
                } else if let asked = link.attention.first(where: { $0.id == card.id }), let questions = asked.questions, !questions.isEmpty {
                    QuestionBalloon(link: link, agent: card.id, name: card.name, questions: questions)
                }
            }
            .alignmentGuide(.leading) { $0[.trailing] + DecisionMetrics.gap }
            .transition(.scale(scale: 0.02, anchor: .topTrailing).combined(with: .opacity))
        }
        .animation(.snappy, value: link.decisionSequence(of: card.id) == nil)
    }
}

/// An agent's questions, held by the core until they are answered: tapping opens them as a sheet.
struct QuestionBalloon: View {
    let link: HostLink
    let agent: UUID
    let name: String
    let questions: [AgentQuestion]
    @State private var reading = false

    var body: some View {
        BalloonShape {
            Text(name).font(Theme.Font.label.weight(.regular)).foregroundStyle(Theme.ink).lineLimit(1)
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                Text(questions[0].question).font(Theme.Font.heading).foregroundStyle(Theme.ink)
                Text(questions.count == 1 ? "Tap to answer." : "And \(questions.count - 1) more. Tap to answer.")
                    .font(Theme.Font.label.weight(.regular)).foregroundStyle(Theme.inkMuted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 14)
        }
        .contentShape(Rectangle())
        .onTapGesture { reading = true }
        .sheet(isPresented: $reading) { QuestionSheet(link: link, agent: agent, questions: questions) }
        #if DEBUG
        // `-readQuestions YES`: opens the sheet as a tap would; `-answerQuestions <label>` then
        // picks that option for every question and sends, after 8 s, for screenshots.
        .task { if UserDefaults.standard.bool(forKey: "readQuestions") || DebugLaunch.value("answerQuestions") != nil { reading = true } }
        #endif
    }
}

/// An agent's questions at reading size: each with its options as full-width buttons and a
/// field for an answer of one's own; Send answers them all, and the other button leaves them
/// to the agent's terminal.
struct QuestionSheet: View {
    let link: HostLink
    let agent: UUID
    let questions: [AgentQuestion]
    @State private var picked: [Int: Set<String>] = [:]
    @State private var written: [Int: String] = [:]
    @Environment(\.dismiss) private var dismiss

    private var answers: [String: String] {
        var result: [String: String] = [:]
        for (index, question) in questions.enumerated() {
            result[question.question] = question.answer(picked: picked[index] ?? [], written: written[index] ?? "")
        }
        return result
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                ForEach(Array(questions.enumerated()), id: \.offset) { index, question in
                    VStack(alignment: .leading, spacing: 10) {
                        if let header = question.header {
                            Text(header.uppercased()).font(Theme.Font.eyebrow).foregroundStyle(Theme.inkMuted)
                        }
                        Text(question.question).font(Theme.Font.title).foregroundStyle(Theme.ink)
                        if question.multiSelect { Text("Pick any.").font(Theme.Font.caption).foregroundStyle(Theme.inkMuted) }
                        ForEach(question.options, id: \.label) { option in
                            let on = picked[index, default: []].contains(option.label)
                            Button {
                                withAnimation(.snappy) {
                                    if question.multiSelect { picked[index, default: []].formSymmetricDifference([option.label]) } else { picked[index] = on ? [] : [option.label] }
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.label)
                                    if let description = option.description { Text(description).font(Theme.Font.caption).opacity(0.85) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(SolidButton(fill: on ? Theme.accent : Theme.surfaceDeep, text: on ? Theme.onAccent : Theme.ink))
                            .accessibilityIdentifier("questionOption-\(option.label)")
                        }
                        TextField("Your own answer", text: Binding(get: { written[index] ?? "" }, set: { written[index] = $0 }))
                            .font(Theme.Font.body)
                            .padding(10)
                            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).stroke(Theme.line.opacity(0.28)))
                    }
                }
                VStack(spacing: 10) {
                    Button { send(answers) } label: { Text("Send").frame(maxWidth: .infinity) }
                        .buttonStyle(SolidButton())
                        .disabled(answers.isEmpty)
                        .accessibilityIdentifier("questionsSend")
                    Button { send(nil) } label: { Text("Answer in its terminal").frame(maxWidth: .infinity) }
                        .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
                    Text("The agent asks again in its terminal, where you answer it.").font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                }
            }
            .padding(20)
        }
        .background(Theme.surface)
        .presentationDetents([.medium, .large])
        .presentationCornerRadius(Theme.Radius.dialog)
        #if DEBUG
        .task {
            guard let label = DebugLaunch.value("answerQuestions") else { return }
            DebugTerm.log("questions: shown \(questions.map(\.question))")
            for (index, question) in questions.enumerated() where question.options.contains(where: { $0.label == label }) { picked[index] = [label] }
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            DebugTerm.log("questions: answered \(answers)")
            send(answers)
        }
        #endif
    }

    private func send(_ answers: [String: String]?) {
        link.send(BoardSay.answerQuestions(agent, answers))
        withAnimation(.snappy) { dismiss() }
    }
}

/// Pictures decoded once, at the size their card shows them (2x its board width), not at
/// their full resolution on every redraw.
@MainActor enum Thumbnails {
    private static var cache: [String: UIImage] = [:]

    static func image(_ file: String, data: Data, width: CGFloat) -> UIImage? {
        if let image = cache[file] { return image }
        guard let full = UIImage(data: data) else { return nil }
        let target = min(1, width * 2 / max(full.size.width, 1))
        let image = full.preparingThumbnail(of: CGSize(width: full.size.width * target, height: full.size.height * target)) ?? full
        cache[file] = image
        return image
    }
}

/// Lines hang as the Mac's ropes between card handles and through cable ties, settled once per
/// place of their stops.
@MainActor enum Ropes {
    typealias Hung = [(line: Line, points: [CGPoint])]
    private static var cache: [UUID: (anchors: [RopeAnchor], points: [CGPoint])] = [:]

    /// Where `lines` run between `frames`, and the ties they pass, in board points. While `moving`
    /// a line whose stops change isn't settled: that is too slow for every step of a drag.
    static func hang(_ lines: [Line], frames: (UUID) -> CGRect?, moving: Bool = false) -> (layout: CableLayout, hung: Hung) {
        let layout = CableLayout(lines) { line in
            guard let a = frames(line.a).map(handles), let b = frames(line.b).map(handles) else { return nil }
            let sides = line.sides(a, b)
            return (RopeAnchor(point: a[sides.0.rawValue], side: sides.0), RopeAnchor(point: b[sides.1.rawValue], side: sides.1))
        }
        return (layout, lines.compactMap { line in layout.anchors[line.id].map { (line, points(line.id, $0, moving: moving)) } })
    }

    private static func points(_ id: UUID, _ anchors: [RopeAnchor], moving: Bool) -> [CGPoint] {
        if let hit = cache[id], hit.anchors == anchors { return hit.points }
        if moving { return Cable(through: anchors).points }
        let points = Cable.resting(through: anchors).points
        cache[id] = (anchors, points)
        return points
    }

    private static func handles(_ frame: CGRect) -> [CGPoint] { Side.allCases.map { handle(frame, $0) } }

    /// Mirrors the Mac's `CardMetrics.handles`: the middle of each side.
    static func handle(_ frame: CGRect, _ side: Side) -> CGPoint {
        switch side {
        case .top: CGPoint(x: frame.midX, y: frame.minY)
        case .right: CGPoint(x: frame.maxX, y: frame.midY)
        case .bottom: CGPoint(x: frame.midX, y: frame.maxY)
        case .left: CGPoint(x: frame.minX, y: frame.midY)
        }
    }
}

#if DEBUG
@MainActor enum DebugLayout {
    private static var last = ""

    static func log(scale: CGFloat, origin: CGPoint, _ groups: [(String, [(String, CGRect)])]) {
        // Off while measuring: building these strings every frame would be the cost measured.
        guard !UserDefaults.standard.bool(forKey: "perf") else { return }
        let lines = groups.flatMap { kind, items in items.map { name, f in
            let screen = CGRect(x: f.minX * scale - origin.x, y: f.minY * scale - origin.y, width: f.width * scale, height: f.height * scale)
            return "\(kind) \(name) board=\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width)),\(Int(f.height)) screen=\(Int(screen.minX)),\(Int(screen.minY)),\(Int(screen.width)),\(Int(screen.height))"
        } }
        let text = "layout scale=\(String(format: "%.3f", scale))\n" + lines.joined(separator: "\n")
        guard text != last else { return }
        last = text
        DebugTerm.log(text)
    }
}
#endif

extension CanvasView {
    static func centroid(_ points: [CGPoint]) -> CGPoint {
        guard !points.isEmpty else { return .zero }
        return CGPoint(x: points.map(\.x).reduce(0, +) / CGFloat(points.count), y: points.map(\.y).reduce(0, +) / CGFloat(points.count))
    }
}

/// Every finger on the board, one by one: SwiftUI's drag and pinch can't tell a finger holding a
/// card from the ones navigating. `move` gets the navigating fingers before and after, and where
/// the holding finger is.
/// What one finger does while drawing is on: it begins, moves, ends, or is dropped when a second finger joins.
enum SketchPhase { case began, moved, ended, cancelled }

/// `CanvasView.touching` as a modifier, so the canvas body stays small enough to type-check.
private struct Touching: ViewModifier {
    let canvas: CanvasView
    let board: CGRect, fitted: CGRect, origin: CGPoint, scale: CGFloat, fit: CGFloat, focus: CGRect, size: CGSize
    let context: SketchContext
    let cards: [Card], notes: [PostIt], media: [Media], streamed: [Element]

    func body(content: Content) -> some View {
        canvas.touching(content, board: board, fitted: fitted, origin: origin, scale: scale, fit: fit, focus: focus, size: size, context: context,
                        cards: cards, notes: notes, media: media, streamed: streamed)
    }
}

struct BoardTouches: UIGestureRecognizerRepresentable {
    /// Drawing is on: one finger goes to `sketch`; two or more still pan and zoom.
    var sketching = false
    var sketch: (SketchPhase, CGPoint) -> Void = { _, _ in }
    let lift: (CGPoint) -> Bool
    let move: ([CGPoint], [CGPoint], CGPoint?) -> Void
    let end: () -> Void

    func makeUIGestureRecognizer(context: Context) -> Recognizer { Recognizer() }

    func updateUIGestureRecognizer(_ recognizer: Recognizer, context: Context) {
        recognizer.lift = lift; recognizer.move = move; recognizer.end = end
        recognizer.sketching = sketching; recognizer.sketch = sketch
    }

    final class Recognizer: UIGestureRecognizer {
        var lift: (CGPoint) -> Bool = { _ in false }
        var move: ([CGPoint], [CGPoint], CGPoint?) -> Void = { _, _, _ in }
        var end: () -> Void = {}
        var sketching = false
        var sketch: (SketchPhase, CGPoint) -> Void = { _, _ in }
        /// The one finger drawing, until a second joins or it lifts.
        private var drawing: UITouch?
        private var held: UITouch?
        private var start: CGPoint?
        private var timer: Timer?

        override init(target: Any? = nil, action: Selector? = nil) {
            super.init(target: target, action: action)
            cancelsTouchesInView = true
            delaysTouchesBegan = false
        }

        private var active: Set<UITouch> = []

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            active.formUnion(touches)
            if sketching {
                if active.count == 1, let touch = touches.first {
                    drawing = touch
                    state = .began
                    sketch(.began, touch.location(in: view))
                } else if let drawing {
                    // A second finger: the first was heading for a pinch, not a stroke.
                    self.drawing = nil
                    sketch(.cancelled, drawing.location(in: view))
                }
                return
            }
            if active.count == 1, held == nil, let touch = touches.first {
                start = touch.location(in: view)
                timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
                    guard let self, self.active.count == 1, self.active.first === touch, self.state == .possible,
                          self.lift(touch.location(in: self.view)) else { return }
                    self.held = touch
                    self.state = .began  // cancels the tap that would open the card
                }
            } else {
                timer?.invalidate()
            }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            if let drawing, touches.contains(drawing) {
                state = .changed
                sketch(.moved, drawing.location(in: view))
                return
            }
            if state == .possible {
                guard let start, let touch = touches.first,
                      active.count > 1 || hypot(touch.location(in: view).x - start.x, touch.location(in: view).y - start.y) > 8 else { return }
                timer?.invalidate()
                // One finger on a text longer than its card scrolls it; two still move the board.
                if active.count == 1, Self.scrolls(touch.view) { return }
                state = .began
            } else {
                state = .changed
            }
            let navigating = active.filter { $0 !== held }
            move(navigating.map { $0.previousLocation(in: view) }, navigating.map { $0.location(in: view) }, held?.location(in: view))
        }

        private static func scrolls(_ view: UIView?) -> Bool {
            sequence(first: view, next: { $0?.superview }).contains { ($0 as? UIScrollView).map { $0.contentSize.height > $0.bounds.height + 1 } ?? false }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lose(touches) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lose(touches, cancelled: true) }

        private func lose(_ touches: Set<UITouch>, cancelled: Bool = false) {
            active.subtract(touches)
            if let drawing, touches.contains(drawing) {
                self.drawing = nil
                // The system took the touch away: nothing was meant to be saved.
                sketch(cancelled ? .cancelled : .ended, drawing.location(in: view))
            }
            // The holding finger let go: drop the card, the others keep navigating.
            if let held, touches.contains(held), !active.isEmpty { self.held = nil; end() }
            guard active.isEmpty else { return }
            timer?.invalidate()
            if state == .possible { state = .failed } else { end(); state = .ended }
        }

        override func reset() { active = []; held = nil; drawing = nil; start = nil; timer?.invalidate() }
    }
}
