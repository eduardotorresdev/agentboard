import AgentRuntime
import PencilKit
import SwiftUI

/// A picture opened large, or a gallery to flip through like slides: pinch or double-tap to zoom, drag to move it, mark
/// any picture with the marker, then send every picture's marks to an agent in one message.
struct ImageMarksPage: View {
    let link: HostLink
    let item: Media
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    @State private var stroke: MarkerStroke?
    /// The marker's path while a finger drags, in screen points over the picture.
    @State private var live: [CGPoint]?
    @State private var remark = ""
    @FocusState private var typing: Bool
    /// How much larger than fitted the picture shows, and how far it is moved from the middle.
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    /// Where a pinch or a drag started from.
    @State private var gestureStart: (zoom: CGFloat, pan: CGSize)?
    /// Two fingers are pinching: the marker doesn't draw meanwhile.
    @State private var pinching = false

    static let maximumZoom: CGFloat = 8

    init(link: HostLink, item: Media) {
        self.link = link
        self.item = item
    }

    /// The card as it is now: an agent may stack more pictures while it is open.
    private var current: Media { link.media.first { $0.id == item.id } ?? item }
    private var pictures: [Media.Picture] { current.pictures }
    private var shownIndex: Int { min(index, pictures.count - 1) }
    private var state: ImageMarks { link.marks(of: current, picture: shownIndex) }
    /// The top picture's state: who gets the marks, and how sending went.
    private var cover: ImageMarks { link.marks(of: current) }
    private var picture: UIImage? { link.files[pictures[shownIndex].file].flatMap { UIImage(data: $0) } }
    /// A chat message's pictures: their marks go back to the agent that sent them, and only to it.
    private var chat: ChatGallery? { link.chatGalleries[item.id] }
    private var agents: [Card] {
        if let chat { return link.cards.filter { $0.id == chat.sender } }
        return link.cards(in: item.worktree).filter { $0.runner == nil }
    }
    private var connected: [UUID] { link.lines.compactMap { $0.a == item.id ? $0.b : $0.b == item.id ? $0.a : nil }.filter { id in agents.contains { $0.id == id } } }
    private var recommended: UUID? { ImageMarks.recommended(connected: connected, last: link.lastMarkedAgent, all: agents.map(\.id)) }
    private var target: Card? { agents.first { $0.id == cover.agent } ?? agents.first { $0.id == recommended } }
    /// Marks with a remark on every picture.
    private var total: Int { pictures.indices.reduce(0) { $0 + link.marks(of: current, picture: $1).kept.count } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(item.name).font(Theme.Font.title).foregroundStyle(Theme.ink).lineLimit(1)
                if pictures.count > 1 {
                    Text("\(shownIndex + 1) of \(pictures.count)").font(Theme.Font.label.monospacedDigit()).foregroundStyle(Theme.inkMuted)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
                    .accessibilityHint("Closes the picture. Marks with a remark are kept.")
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            canvas
            if pictures.count > 1 { strip }
            panel
        }
        .background(Theme.window.ignoresSafeArea())
        .animation(.snappy, value: state.selected)
        .animation(.snappy, value: state.footerOpen)
        .animation(.snappy, value: state.marking)
        .task(id: pictures.count) { pictures.forEach { link.fetch($0.file) } }
        // Delivered: done here. A failure stays, to be read and tried again.
        .onChange(of: cover.sent) { _, sent in if sent != nil { dismiss() } }
    }

    /// Goes to picture `number`: the marker, on or off, goes along; the zoom starts over.
    private func show(_ number: Int) {
        guard pictures.indices.contains(number), number != shownIndex else { return }
        let old = state, new = link.marks(of: current, picture: number)
        new.marking = old.marking
        new.size = old.size
        old.marking = false
        old.select(nil)
        withAnimation(.snappy) {
            index = number
            zoom = 1
            pan = .zero
        }
    }

    // MARK: Picture

    private var canvas: some View {
        GeometryReader { geometry in
            if let picture {
                let pixels = pictures[shownIndex].pixelSize ?? CGSize(width: picture.size.width * picture.scale, height: picture.size.height * picture.scale)
                let fit = min(geometry.size.width / max(pixels.width, 1), geometry.size.height / max(pixels.height, 1))
                let fitted = CGSize(width: pixels.width * fit, height: pixels.height * fit)
                let shown = CGSize(width: fitted.width * zoom, height: fitted.height * zoom)
                let layout = ImageMarksLayout(picture: shown, pixelSize: pixels)
                ZStack(alignment: .topLeading) {
                    Image(uiImage: picture).resizable().frame(width: shown.width, height: shown.height)
                    marks(layout)
                    if let live { drawn(live, layout) }
                    surface(layout)
                }
                .frame(width: shown.width, height: shown.height, alignment: .topLeading)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                .offset(pan)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .contentShape(.rect)
                .clipped()
                .id(shownIndex)
                .simultaneousGesture(pinch(fitted: fitted, area: geometry.size))
                .simultaneousGesture(move(fitted: fitted, area: geometry.size))
                .onTapGesture(count: 2) { location in
                    guard !state.marking else { return }
                    withAnimation(.snappy) {
                        let anchor = CGSize(width: location.x - geometry.size.width / 2, height: location.y - geometry.size.height / 2)
                        let to: CGFloat = zoom > 1 ? 1 : 2.5
                        pan = Self.clamped(Self.anchoredPan(pan, from: zoom, to: to, at: anchor), fitted: fitted, zoom: to, area: geometry.size)
                        zoom = to
                    }
                }
            } else {
                Theme.surfaceDeep.clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)).padding(16)
            }
        }
    }

    /// Two fingers zoom where they pinch, the marker on or off.
    private func pinch(fitted: CGSize, area: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if gestureStart == nil {
                    gestureStart = (zoom, pan)
                    pinching = true
                    stroke = nil
                    live = nil
                }
                guard let start = gestureStart else { return }
                let to = min(max(start.zoom * value.magnification, 1), Self.maximumZoom)
                let anchor = CGSize(width: value.startLocation.x - area.width / 2, height: value.startLocation.y - area.height / 2)
                zoom = to
                pan = Self.clamped(Self.anchoredPan(start.pan, from: start.zoom, to: to, at: anchor), fitted: fitted, zoom: to, area: area)
            }
            .onEnded { _ in
                gestureStart = nil
                pinching = false
            }
    }

    /// Without the marker one finger moves a zoomed picture, or swipes to the next picture when it isn't zoomed.
    private func move(fitted: CGSize, area: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { drag in
                guard !state.marking, !pinching, zoom > 1 else { return }
                if gestureStart == nil { gestureStart = (zoom, pan) }
                guard let start = gestureStart else { return }
                pan = Self.clamped(CGSize(width: start.pan.width + drag.translation.width, height: start.pan.height + drag.translation.height),
                                   fitted: fitted, zoom: zoom, area: area)
            }
            .onEnded { drag in
                defer { if !pinching { gestureStart = nil } }
                guard !state.marking, !pinching, zoom <= 1, abs(drag.translation.width) > 60, abs(drag.translation.width) > abs(drag.translation.height) else { return }
                show(shownIndex + (drag.translation.width < 0 ? 1 : -1))
            }
    }

    /// Where the picture moves so the point `anchor` away from the middle stays under it when the zoom goes `from` → `to`.
    nonisolated static func anchoredPan(_ pan: CGSize, from: CGFloat, to: CGFloat, at anchor: CGSize) -> CGSize {
        let ratio = to / max(from, 0.0001)
        return CGSize(width: anchor.width - (anchor.width - pan.width) * ratio, height: anchor.height - (anchor.height - pan.height) * ratio)
    }

    /// Never moved past its edges: a zoomed picture always covers the area where it can.
    nonisolated static func clamped(_ pan: CGSize, fitted: CGSize, zoom: CGFloat, area: CGSize) -> CGSize {
        let room = CGSize(width: max(0, (fitted.width * zoom - area.width) / 2), height: max(0, (fitted.height * zoom - area.height) / 2))
        return CGSize(width: min(max(pan.width, -room.width), room.width), height: min(max(pan.height, -room.height), room.height))
    }

    /// Every picture, small: a tap goes to it; a number says how many marks it has.
    private var strip: some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(pictures.enumerated()), id: \.offset) { number, picture in
                        let marks = link.marks(of: current, picture: number).kept.count
                        Button { show(number) } label: {
                            ZStack {
                                Theme.surfaceDeep
                                if let data = link.files[picture.file], let image = Thumbnails.image(picture.file, data: data, width: 72) {
                                    Image(uiImage: image).resizable().scaledToFill()
                                }
                            }
                            .frame(width: 64, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                            .padding(3)
                            .background(number == shownIndex ? Theme.accent : Theme.surface,
                                        in: RoundedRectangle(cornerRadius: Theme.Radius.thumb + 3, style: .continuous))
                            .overlay(alignment: .topTrailing) {
                                if marks > 0 {
                                    Text(verbatim: "\(marks)")
                                        .font(Theme.Font.caption.monospacedDigit().weight(.bold))
                                        .foregroundStyle(Theme.onAccent)
                                        .padding(.horizontal, 5)
                                        .frame(minWidth: 18, minHeight: 18)
                                        .background(Theme.accent, in: Capsule())
                                        .offset(x: 5, y: -5)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .id(number)
                        .accessibilityLabel("Picture \(number + 1)")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .onChange(of: shownIndex) { _, number in withAnimation(.snappy) { scroller.scrollTo(number, anchor: .center) } }
        }
    }

    /// While the marker is on, a drag over the picture draws; a touch that doesn't travel picks the mark under it.
    @ViewBuilder private func surface(_ layout: ImageMarksLayout) -> some View {
        if state.marking {
            Color.clear
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard !pinching else { return }
                        if stroke == nil { stroke = MarkerStroke(start: drag.startLocation) }
                        let was = stroke?.isDrawing ?? false
                        stroke?.move(to: drag.location, layout)
                        if !was, stroke?.isDrawing == true { state.select(nil) }
                        live = stroke?.points
                    }
                    .onEnded { drag in
                        defer { stroke = nil; live = nil }
                        guard !pinching, let stroke else { return }
                        guard stroke.isDrawing else { return state.select(layout.mark(at: stroke.start, in: state.marks)?.id) }
                        if let mark = stroke.finished(at: drag.location, layout, size: state.size) {
                            state.marks.append(mark)
                            state.select(mark.id)
                        }
                    })
        }
    }

    private func drawn(_ points: [CGPoint], _ layout: ImageMarksLayout) -> some View {
        MarkerInk(points: points, nib: layout.nib * state.size.factor).allowsHitTesting(false)
    }

    @ViewBuilder private func marks(_ layout: ImageMarksLayout) -> some View {
        ForEach(Array(state.marks.enumerated()), id: \.element.id) { index, mark in
            let rect = layout.rect(of: mark)
            let picked = mark.id == state.selected
            MarkerInk(points: mark.path(nib: layout.nib(of: mark) / layout.scale).map { CGPoint(x: $0.x * layout.scale, y: $0.y * layout.scale) },
                      nib: layout.nib(of: mark), key: mark.id)
                .opacity(picked ? 1 : 0.8)
            // With the marker on, the picture takes the touch, so a new area can start here.
            Color.clear
                .frame(width: rect.width, height: rect.height)
                .contentShape(.rect)
                .onTapGesture { state.select(mark.id) }
                .allowsHitTesting(!state.marking)
                .offset(x: rect.minX, y: rect.minY)
            Button { state.select(mark.id) } label: {
                Text(verbatim: "\(index + 1)").font(Theme.Font.label.monospacedDigit())
                    .foregroundStyle(picked ? Theme.onDeep : Theme.onAccent)
                    .frame(width: ImageMarksLayout.tab.width, height: ImageMarksLayout.tab.height)
                    .background(picked ? Theme.deep : Theme.accent, in: UnevenRoundedRectangle(bottomLeadingRadius: Theme.Radius.thumb, bottomTrailingRadius: Theme.Radius.thumb, style: .continuous))
            }
            .buttonStyle(.plain)
            .offset(x: rect.minX, y: rect.maxY)
            .accessibilityLabel("Annotation \(index + 1)")
        }
    }

    // MARK: Panel

    @ViewBuilder private var panel: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let index = state.marks.firstIndex(where: { $0.id == state.selected }) {
                editor(state.marks[index], number: index + 1)
            } else {
                footer
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
        .padding(12)
    }

    /// The remark of one mark: Done keeps it, Cancel or Delete drops the mark.
    private func editor(_ mark: ImageMark, number: Int) -> some View {
        let kept = !mark.text.isEmpty
        let trimmed = remark.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Annotation \(number)").font(Theme.Font.heading).foregroundStyle(Theme.ink)
            TextField("What should change here?", text: $remark)
                .font(Theme.Font.body)
                .padding(.horizontal, 10).frame(height: 44)
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).strokeBorder(typing ? Theme.accent : Theme.line.opacity(0.18), lineWidth: 1.5))
                .focused($typing)
                .submitLabel(.done)
                .onSubmit { keep(mark, trimmed) }
            HStack(spacing: 8) {
                Button("Done") { keep(mark, trimmed) }
                    .buttonStyle(SolidButton())
                    .disabled(trimmed.isEmpty)
                Button(kept ? "Delete" : "Cancel") {
                    state.marks.removeAll { $0.id == mark.id }
                    state.select(nil)
                }
                .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
            }
            Text(kept ? "Done keeps the remark. Delete removes this mark." : "Done keeps the remark. Cancel drops this mark.")
                .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
        }
        .onAppear { remark = mark.text; typing = true }
        .id(mark.id)
    }

    private func keep(_ mark: ImageMark, _ text: String) {
        guard !text.isEmpty, let index = state.marks.firstIndex(where: { $0.id == mark.id }) else { return }
        state.marks[index].text = text
        state.select(nil)
    }

    @ViewBuilder private var footer: some View {
        if let chat, chat.sender == nil {
            // The user's own pictures in a chat: nothing to mark them for.
        } else if let sent = cover.sent {
            Text(sent).font(Theme.Font.label).foregroundStyle(Theme.deep)
            Text("The annotations are gone from the picture. The agent has them.").font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
        } else {
            if total == 0 {
                Text(state.marking ? "Drag over the picture to mark an area." : "Marks areas of the picture for an agent to change.")
                    .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
            }
            tools
            if total > 0 { sending }
        }
    }

    private var tools: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(state.marks.enumerated()), id: \.element.id) { index, mark in
                    if !mark.text.isEmpty {
                        Button { state.select(mark.id) } label: { Text(verbatim: "\(index + 1)").monospacedDigit() }
                            .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
                            .accessibilityLabel("Annotation \(index + 1)")
                            .accessibilityHint(mark.text)
                    }
                }
                if state.marking {
                    ForEach(MarkerSize.allCases, id: \.self) { size in
                        let on = state.size == size
                        Button { state.size = size } label: {
                            Circle().fill(on ? Theme.onAccent : Theme.ink).frame(width: size.dot, height: size.dot).frame(width: 14, height: 22)
                        }
                        .buttonStyle(SolidButton(fill: on ? Theme.accent : Theme.surfaceDeep, text: Theme.ink))
                        .accessibilityLabel(size.title)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                Button { state.marking.toggle(); if !state.marking { state.select(nil) } } label: { Label("Mark", systemImage: "highlighter") }
                    .buttonStyle(SolidButton(fill: state.marking ? Theme.accent : Theme.surfaceDeep, text: state.marking ? Theme.onAccent : Theme.ink))
                    .accessibilityHint("Drag over the picture to mark an area and say what should change there.")
                    .accessibilityAddTraits(state.marking ? .isSelected : [])
            }
        }
    }

    @ViewBuilder private var sending: some View {
        HStack(spacing: 6) {
            if let target, chat != nil {
                Button("Send") { send(to: target) }
                    .buttonStyle(SolidButton())
                    .disabled(cover.sending)
            } else if let target {
                Menu {
                    ForEach(agents) { agent in
                        Button { cover.agent = agent.id } label: {
                            Text(agent.id == recommended ? "\(agent.name) - Recommended" : agent.name)
                            Text(connected.contains(agent.id) ? "Connected to this image"
                                : agent.id == agents.first?.id ? "First agent on the board - sending connects it to this image"
                                : "Not connected - sending connects it to this image")
                        }
                    }
                } label: { Text(target.name).font(Theme.Font.label).foregroundStyle(Theme.ink).padding(.horizontal, 14).frame(minHeight: 44) }
                    .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                Button("Send") { send(to: target) }
                    .buttonStyle(SolidButton())
                    .disabled(cover.sending)
            } else {
                addAgent
            }
        }
        if let failure = cover.failure {
            Text(failure).font(Theme.Font.caption).foregroundStyle(Theme.danger)
        } else if let target {
            let count = total
            Text(pictures.count > 1 ? "Send delivers the \(count) marks of every picture to \(target.name) in one message, then clears them."
                 : count == 1 ? "Send delivers it with the picture to \(target.name), then clears it." : "Send delivers all \(count) with the picture to \(target.name), then clears them.")
                .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
        } else {
            Text("No agent on this board. Add agent creates one, then Send works.").font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
        }
    }

    @ViewBuilder private var addAgent: some View {
        if AgentCatalog.all.count == 1, let provider = AgentCatalog.all.first {
            Button("Add agent") { link.addAgent(provider, to: item.worktree) }.buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
        } else {
            Menu {
                ForEach(AgentCatalog.all, id: \.id) { provider in
                    Button { link.addAgent(provider, to: item.worktree) } label: {
                        Text(provider.title)
                        Text(provider.subtitle)
                    }
                }
            } label: { Text("Add agent").font(Theme.Font.label).foregroundStyle(Theme.ink).padding(.horizontal, 14).frame(minHeight: 44) }
                .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        }
    }

    private func send(to agent: Card) {
        Task { await link.sendMarks(of: current, to: agent) }
    }

    /// The picture's pixels the way it is seen: a camera's turned photo drawn upright.
    static func upright(_ image: UIImage) -> CGImage? {
        if image.imageOrientation == .up, let cg = image.cgImage { return cg }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale), format: format)
            .image { _ in image.draw(in: CGRect(x: 0, y: 0, width: image.size.width * image.scale, height: image.size.height * image.scale)) }.cgImage
    }
}

/// A marker's path in PencilKit's marker ink: soft ends, translucent, deeper where two strokes cross.
struct MarkerInk: View {
    /// In the picture's points on screen.
    let points: [CGPoint]
    let nib: CGFloat
    /// A finished mark's id: its ink is drawn once, not on every pass.
    var key: UUID?

    var body: some View {
        let bounds = Self.bounds(points, nib: nib)
        if let image = Self.image(points, nib: nib, key: key) {
            Image(uiImage: image)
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
        let ink = PKInk(.marker, color: UIColor(Theme.accent).withAlphaComponent(0.5))
        let controls = points.enumerated().map { index, point in
            PKStrokePoint(location: point, timeOffset: Double(index) / 60, size: CGSize(width: nib, height: nib),
                          opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        return PKDrawing(strokes: [PKStroke(ink: ink, path: PKStrokePath(controlPoints: controls, creationDate: .distantPast))])
    }

    @MainActor private static func image(_ points: [CGPoint], nib: CGFloat, key: UUID?) -> UIImage? {
        guard points.count > 1 else { return nil }
        let cacheKey = key.map { "\($0)|\(points.count)|\(nib)" }
        if let cacheKey, let image = cache[cacheKey] { return image }
        let image = drawing(points, nib: nib).image(from: bounds(points, nib: nib), scale: 3)
        // shortcut: the cache only grows within a launch; bound it if boards with many marked pictures show up.
        if let cacheKey { cache[cacheKey] = image }
        return image
    }

    @MainActor private static var cache: [String: UIImage] = [:]
}
