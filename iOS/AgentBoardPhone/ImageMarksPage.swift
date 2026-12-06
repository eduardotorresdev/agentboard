import AgentRuntime
import PencilKit
import SwiftUI

/// A picture opened to mark: drag the marker over an area, say what should change there, send the marks to an agent.
struct ImageMarksPage: View {
    let link: HostLink
    let item: Media
    @Environment(\.dismiss) private var dismiss
    @State private var state: ImageMarks
    @State private var stroke: MarkerStroke?
    /// The marker's path while a finger drags, in screen points over the picture.
    @State private var live: [CGPoint]?
    @State private var remark = ""
    @FocusState private var typing: Bool

    init(link: HostLink, item: Media) {
        self.link = link
        self.item = item
        _state = State(initialValue: link.marks(of: item))
    }

    private var picture: UIImage? { link.files[item.file].flatMap { UIImage(data: $0) } }
    private var agents: [Card] { link.cards(in: item.worktree).filter { $0.runner == nil } }
    private var connected: [UUID] { link.lines.compactMap { $0.a == item.id ? $0.b : $0.b == item.id ? $0.a : nil }.filter { id in agents.contains { $0.id == id } } }
    private var recommended: UUID? { ImageMarks.recommended(connected: connected, last: link.lastMarkedAgent, all: agents.map(\.id)) }
    private var target: Card? { agents.first { $0.id == state.agent } ?? agents.first { $0.id == recommended } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(item.name).font(Theme.Font.title).foregroundStyle(Theme.ink).lineLimit(1)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
                    .accessibilityHint("Closes the picture. Marks with a remark are kept.")
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            canvas
            panel
        }
        .background(Theme.window.ignoresSafeArea())
        .animation(.snappy, value: state.selected)
        .animation(.snappy, value: state.footerOpen)
        .animation(.snappy, value: state.marking)
        .task { link.fetch(item.file) }
    }

    // MARK: Picture

    private var canvas: some View {
        GeometryReader { geometry in
            if let picture {
                let pixels = item.pixelSize ?? CGSize(width: picture.size.width * picture.scale, height: picture.size.height * picture.scale)
                let fit = min(geometry.size.width / max(pixels.width, 1), geometry.size.height / max(pixels.height, 1))
                let shown = CGSize(width: pixels.width * fit, height: pixels.height * fit)
                let layout = ImageMarksLayout(picture: shown, pixelSize: pixels)
                ZStack(alignment: .topLeading) {
                    Image(uiImage: picture).resizable().frame(width: shown.width, height: shown.height)
                    marks(layout)
                    if let live { drawn(live, layout) }
                    surface(layout)
                }
                .frame(width: shown.width, height: shown.height, alignment: .topLeading)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                .frame(width: geometry.size.width, height: geometry.size.height)
            } else {
                Theme.surfaceDeep.clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)).padding(16)
            }
        }
    }

    /// While the marker is on, a drag over the picture draws; a touch that doesn't travel picks the mark under it.
    @ViewBuilder private func surface(_ layout: ImageMarksLayout) -> some View {
        if state.marking {
            Color.clear
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        if stroke == nil { stroke = MarkerStroke(start: drag.startLocation) }
                        let was = stroke?.isDrawing ?? false
                        stroke?.move(to: drag.location, layout)
                        if !was, stroke?.isDrawing == true { state.select(nil) }
                        live = stroke?.points
                    }
                    .onEnded { drag in
                        defer { stroke = nil; live = nil }
                        guard let stroke else { return }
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
        if let sent = state.sent {
            Text(sent).font(Theme.Font.label).foregroundStyle(Theme.deep)
            Text("The annotations are gone from the picture. The agent has them.").font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
        } else {
            if !state.footerOpen {
                Text(state.marking ? "Drag over the picture to mark an area." : "Marks areas of the picture for an agent to change.")
                    .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
            }
            tools
            if state.footerOpen { sending }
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
            if let target {
                Menu {
                    ForEach(agents) { agent in
                        Button { state.agent = agent.id } label: {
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
                    .disabled(state.sending)
            } else {
                addAgent
            }
        }
        if let failure = state.failure {
            Text(failure).font(Theme.Font.caption).foregroundStyle(Theme.danger)
        } else if let target {
            let count = state.kept.count
            Text(count == 1 ? "Send delivers it with the picture to \(target.name), then clears it." : "Send delivers all \(count) with the picture to \(target.name), then clears them.")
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
        guard let picture, let cg = Self.upright(picture) else { return }
        let pixels = item.pixelSize ?? CGSize(width: cg.width, height: cg.height)
        Task { await link.sendMarks(state, of: item, picture: cg, pixelSize: pixels, to: agent) }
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
