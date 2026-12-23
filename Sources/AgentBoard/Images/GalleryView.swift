import AgentRuntime
import AppKit
import Orchestration
import SwiftUI

/// Which picture of a gallery the lightbox shows.
@MainActor
@Observable
final class GalleryModel {
    let id: UUID
    @ObservationIgnored let store: AgentStore
    private(set) var index = 0
    /// 1 going forward, -1 back: the side the next picture comes in from.
    private(set) var direction: CGFloat = 1
    @ObservationIgnored var close: () -> Void = {}
    /// How much larger than fitted the picture shows, from 1 (all of it) up to `maximumZoom`.
    private(set) var zoom: CGFloat = 1
    /// How far the zoomed picture is moved from the middle, in screen points.
    private(set) var pan: CGSize = .zero
    /// The picture fitted, and the area it shows in: their sizes and the area's middle in the host's points.
    @ObservationIgnored var fitted: CGSize = .zero
    @ObservationIgnored var area: CGRect = .zero

    static let maximumZoom: CGFloat = 8

    init(store: AgentStore, id: UUID) {
        self.store = store
        self.id = id
    }

    var count: Int { store.image(id)?.pictures.count ?? 0 }

    /// Shows picture `index`; the marker, on or off, goes along, and a balloon left open closes.
    func show(_ index: Int) {
        guard let record = store.image(id), record.pictures.indices.contains(index), index != self.index else { return }
        let old = store.marks(of: record, picture: self.index), new = store.marks(of: record, picture: index)
        new.marking = old.marking
        new.size = old.size
        old.marking = false
        old.select(nil)
        direction = index > self.index ? 1 : -1
        self.index = index
        zoom = 1
        pan = .zero
    }

    /// Zooms by `factor` keeping the picture's point under `anchor` (host points; the middle when nil) in place.
    func zoom(by factor: CGFloat, at anchor: CGPoint? = nil) {
        zoom(to: zoom * factor, at: anchor)
    }

    func zoom(to wanted: CGFloat, at anchor: CGPoint? = nil) {
        let new = min(max(wanted, 1), Self.maximumZoom)
        let point = anchor.map { CGSize(width: $0.x - area.midX, height: $0.y - area.midY) } ?? .zero
        let pan = GalleryView.anchoredPan(pan, from: zoom, to: new, at: point)
        zoom = new
        self.pan = GalleryView.clamped(pan, fitted: fitted, zoom: new, area: area.size)
    }

    func move(by delta: CGSize) {
        pan = GalleryView.clamped(CGSize(width: pan.width + delta.width, height: pan.height + delta.height), fitted: fitted, zoom: zoom, area: area.size)
    }

    /// Double-click: in to 2.5× where it was clicked, or back to all of it.
    func toggleZoom(at anchor: CGPoint?) {
        if zoom > 1 { zoom(to: 1) } else { zoom(to: 2.5, at: anchor) }
    }

    func step(_ by: Int) { show(min(max(index + by, 0), count - 1)) }

    /// Esc: closes the balloon or puts the marker down first, then the gallery.
    func escape() {
        guard let record = store.image(id), store.marks(of: record, picture: index).escape() else { return close() }
    }
}

/// Holds the gallery over the window and takes its keys: the arrows flip, Esc steps out.
final class GalleryHost: NSHostingView<GalleryView> {
    let model: GalleryModel

    init(model: GalleryModel, addAgent: @escaping (any AgentProvider) -> Void) {
        self.model = model
        super.init(rootView: GalleryView(store: model.store, model: model, addAgent: addAgent))
    }

    @MainActor required init(rootView: GalleryView) { fatalError("not used") }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        switch (event.keyCode, event.charactersIgnoringModifiers) {
        case (123, _): model.step(-1)
        case (124, _): model.step(1)
        case (53, _): model.escape()
        case (_, "="), (_, "+"): withAnimation(.snappy) { model.zoom(by: 1.5) }
        case (_, "-"): withAnimation(.snappy) { model.zoom(by: 1 / 1.5) }
        case (_, "0"): withAnimation(.snappy) { model.zoom(to: 1) }
        default: super.keyDown(with: event)
        }
    }

    /// A pinch zooms where the fingers are.
    override func magnify(with event: NSEvent) {
        model.zoom(by: 1 + event.magnification, at: convert(event.locationInWindow, from: nil))
    }

    /// Two fingers or the wheel move a zoomed picture; ⌘ with the wheel zooms.
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            model.zoom(by: 1 + event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.01 : 0.1), at: convert(event.locationInWindow, from: nil))
        } else {
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
            model.move(by: CGSize(width: event.scrollingDeltaX * scale, height: event.scrollingDeltaY * scale))
        }
    }
}

/// The lightbox in the window's root view, where it gets its clicks and takes the keys.
struct GalleryLayer: NSViewRepresentable {
    let model: GalleryModel
    let addAgent: (any AgentProvider) -> Void

    func makeNSView(context: Context) -> GalleryHost {
        let host = GalleryHost(model: model, addAgent: addAgent)
        // Sized by its frame: the window's layout never asks for its ideal sizes.
        host.sizingOptions = []
        // Once it is in the window.
        DispatchQueue.main.async { [weak host] in host?.window?.makeFirstResponder(host) }
        return host
    }

    func updateNSView(_ host: GalleryHost, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: GalleryHost, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

/// A gallery in a lightbox: one picture at a time, like slides, each marked with the pen; Send
/// delivers every picture's marks in one message.
struct GalleryView: View {
    let store: AgentStore
    let model: GalleryModel
    let addAgent: (any AgentProvider) -> Void
    @State private var appeared = false
    /// How far the current drag has moved the picture so far.
    @State private var dragged: CGSize = .zero

    private static let side: CGFloat = 76
    private static let top: CGFloat = 56
    private static let bottom: CGFloat = 150

    var body: some View {
        ZStack {
            Theme.window.opacity(0.94)
                .contentShape(.rect)
                .onTapGesture { model.close() }
            if let record = store.image(model.id) {
                content(record)
                    .scaleEffect(appeared ? 1 : 0.96)
                    .opacity(appeared ? 1 : 0)
            }
        }
        .onAppear { withAnimation(.snappy) { appeared = true } }
        .onChange(of: store.image(model.id) == nil) { _, gone in if gone { model.close() } }
    }

    private func content(_ record: ImageRecord) -> some View {
        let pictures = record.pictures
        let index = min(model.index, pictures.count - 1)
        return GeometryReader { geometry in
            let picture = pictures[index]
            let area = CGSize(width: max(0, geometry.size.width - Self.side * 2), height: max(0, geometry.size.height - Self.top - Self.bottom))
            let fitted = Self.fit(picture.pixelSize, in: area)
            VStack(spacing: 0) {
                header(record, index: index, count: pictures.count)
                    .frame(height: Self.top)
                ZStack {
                    if pictures.count > 1 {
                        HStack {
                            arrow(-1, enabled: index > 0)
                            Spacer()
                            arrow(1, enabled: index < pictures.count - 1)
                        }
                        .padding(.horizontal, 18)
                        .zIndex(1)
                    }
                    let shown = CGSize(width: fitted.width * model.zoom, height: fitted.height * model.zoom)
                    slide(record, picture: picture, index: index, size: shown, room: shown.width / 2 + geometry.size.width / 2 - model.pan.width)
                        .offset(model.pan)
                        .id(index)
                        .transition(.asymmetric(insertion: .offset(x: model.direction * 90).combined(with: .opacity), removal: .opacity))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    model.area = CGRect(x: frame.minX + Self.side, y: frame.minY, width: max(0, frame.width - Self.side * 2), height: frame.height)
                }
                .onChange(of: fitted, initial: true) { _, fitted in model.fitted = fitted }
                if pictures.count > 1 { strip(record, pictures: pictures, index: index) } else { Spacer().frame(height: 70) }
                // The user's own pictures in a chat have no one to mark them for.
                if store.chatGalleries[record.id].map({ $0.sender != nil }) ?? true { bar(record) }
            }
            .animation(.snappy, value: index)
        }
    }

    /// The largest size of `pixels`' proportion that fits `area`, never above its own pixels.
    nonisolated static func fit(_ pixels: CGSize, in area: CGSize) -> CGSize {
        let scale = min(area.width / max(pixels.width, 1), area.height / max(pixels.height, 1), 1)
        return CGSize(width: (pixels.width * scale).rounded(), height: (pixels.height * scale).rounded())
    }

    private func header(_ record: ImageRecord, index: Int, count: Int) -> some View {
        HStack(spacing: 10) {
            Text(record.name).font(Theme.Font.title).foregroundStyle(Theme.ink).lineLimit(1)
            if count > 1 {
                Text(L("\(index + 1) of \(count)")).font(Theme.Font.label.monospacedDigit()).foregroundStyle(Theme.inkMuted)
            }
            Spacer()
            zoomControls
            Button { model.close() } label: {
                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).frame(width: 30, height: 30)
                    .background(Theme.surface, in: Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.ink)
            .help(L("Closes the gallery. Esc does too."))
        }
        .padding(.horizontal, 20)
    }

    /// Out, how near it is (a click shows all of it again), in.
    private var zoomControls: some View {
        HStack(spacing: 4) {
            Button { withAnimation(.snappy) { model.zoom(by: 1 / 1.5) } } label: { Image(systemName: "minus").frame(width: 14) }
                .buttonStyle(MarkButtonStyle())
                .disabled(model.zoom <= 1)
                .help(L("Zoom out (−)"))
            Button { withAnimation(.snappy) { model.zoom(to: 1) } } label: { Text(verbatim: "\(Int((model.zoom * 100).rounded()))%").monospacedDigit().frame(minWidth: 40) }
                .buttonStyle(MarkButtonStyle())
                .help(L("Shows the whole picture (0)"))
            Button { withAnimation(.snappy) { model.zoom(by: 1.5) } } label: { Image(systemName: "plus").frame(width: 14) }
                .buttonStyle(MarkButtonStyle())
                .disabled(model.zoom >= GalleryModel.maximumZoom)
                .help(L("Zoom in (+). Pinch or ⌘-scroll zooms where the pointer is; scroll or drag moves."))
        }
        .padding(.trailing, 6)
    }

    /// Where the picture moves so the point `anchor` away from the middle stays under it when the zoom goes `from` → `to`.
    nonisolated static func anchoredPan(_ pan: CGSize, from: CGFloat, to: CGFloat, at anchor: CGSize) -> CGSize {
        let ratio = to / max(from, 0.0001)
        return CGSize(width: anchor.width - (anchor.width - pan.width) * ratio, height: anchor.height - (anchor.height - pan.height) * ratio)
    }

    /// Kept so the zoomed picture always covers the area where it can: never moved past its edges.
    nonisolated static func clamped(_ pan: CGSize, fitted: CGSize, zoom: CGFloat, area: CGSize) -> CGSize {
        let room = CGSize(width: max(0, (fitted.width * zoom - area.width) / 2), height: max(0, (fitted.height * zoom - area.height) / 2))
        return CGSize(width: min(max(pan.width, -room.width), room.width), height: min(max(pan.height, -room.height), room.height))
    }

    private func arrow(_ step: Int, enabled: Bool) -> some View {
        Button { model.step(step) } label: {
            Image(systemName: step < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 40, height: 40)
                .background(Theme.surface, in: Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.ink)
        .opacity(enabled ? 1 : 0.3)
        .disabled(!enabled)
        .help(step < 0 ? L("Previous picture (←)") : L("Next picture (→)"))
    }

    private func slide(_ record: ImageRecord, picture: ImageRecord.Picture, index: Int, size: CGSize, room: CGFloat) -> some View {
        let state = store.marks(of: record, picture: index)
        return GalleryPicture(file: picture.file, dataFolder: store.dataFolder)
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            // Without the marker: double-click zooms, a drag moves the zoomed picture.
            .gesture(DragGesture(minimumDistance: 2).onChanged { drag in
                model.move(by: CGSize(width: drag.translation.width - dragged.width, height: drag.translation.height - dragged.height))
                dragged = drag.translation
            }.onEnded { _ in dragged = .zero }, isEnabled: !state.marking && model.zoom > 1)
            .onTapGesture(count: 2, coordinateSpace: .global) { point in
                guard !state.marking else { return }
                withAnimation(.snappy) { model.toggleZoom(at: point) }
            }
            .overlay(alignment: .topLeading) {
                ImageMarksView(store: store, state: state, id: record.id, addAgent: addAgent, shown: size, pixels: picture.pixelSize, space: room)
                    .frame(width: size.width, height: size.height, alignment: .topLeading)
            }
    }

    /// Every picture, small: a click goes to it; a number says how many marks it has.
    private func strip(_ record: ImageRecord, pictures: [ImageRecord.Picture], index: Int) -> some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(pictures.enumerated()), id: \.offset) { number, picture in
                        let marks = store.marks(of: record, picture: number).kept.count
                        Button { model.show(number) } label: {
                            GalleryPicture(file: picture.file, dataFolder: store.dataFolder, fill: true)
                                .frame(width: 72, height: 48)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                                .padding(3)
                                .background(number == index ? Theme.accent : Theme.surface,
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
                        .help(L("Picture \(number + 1)"))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                // Beside the pictures it is still the backdrop, which a scroll view would keep clicks from.
                .containerRelativeFrame(.horizontal, alignment: .leading) { length, _ in length }
                .background { Color.clear.contentShape(.rect).onTapGesture { model.close() } }
            }
            .onChange(of: index) { _, index in withAnimation(.snappy) { scroller.scrollTo(index, anchor: .center) } }
        }
        .frame(height: 70)
    }

    /// The marker, who gets the marks and Send, for every picture at once.
    private func bar(_ record: ImageRecord) -> some View {
        let cover = store.marks(of: record, picture: 0)
        let current = store.marks(of: record, picture: min(model.index, record.pictures.count - 1))
        let (agents, connected, recommended, target) = store.markTarget(of: record, cover)
        let marked = record.pictures.indices.map { store.marks(of: record, picture: $0).kept.count }
        let count = marked.reduce(0, +), pictures = marked.filter { $0 > 0 }.count
        return HStack(spacing: 8) {
            Group {
                if let sent = cover.sent {
                    Text(sent).foregroundStyle(Theme.deep)
                } else if let failure = cover.failure {
                    Text(failure).foregroundStyle(Theme.danger)
                } else if count == 0 {
                    Text(current.marking ? L("Drag over the picture to mark an area.") : L("Mark areas on any picture; Send delivers them all at once."))
                        .foregroundStyle(Theme.inkMuted)
                } else if let target {
                    Text(L("Send delivers \(count) marks on \(pictures) pictures to \(target.name) in one message."))
                        .foregroundStyle(Theme.inkMuted)
                } else {
                    Text(L("No agent on this board. Add agent creates one, then Send works.")).foregroundStyle(Theme.inkMuted)
                }
            }
            .font(Theme.Font.caption)
            .lineLimit(1)
            Spacer(minLength: 8)
            if current.marking {
                ForEach(MarkerSize.allCases, id: \.self) { size in
                    Button { current.size = size } label: {
                        Circle().fill(current.size == size ? Theme.deep : Theme.ink)
                            .frame(width: size.dot, height: size.dot)
                            .frame(width: 12)
                    }
                    .buttonStyle(MarkButtonStyle(kind: current.size == size ? .on : .plain))
                    .help(size.title)
                    .accessibilityLabel(size.title)
                }
            }
            Button {
                current.marking.toggle()
                if !current.marking { current.select(nil) }
            } label: { Label(L("Mark"), systemImage: "highlighter") }
                .buttonStyle(MarkButtonStyle(kind: current.marking ? .on : .plain))
                .help(L("Drag over the picture to mark an area and say what should change there."))
            if store.chatGalleries[record.id] != nil {
                // A chat's pictures go back to their sender: no one else to pick.
            } else if let target {
                Menu {
                    ForEach(agents, id: \.id) { agent in
                        Button { cover.agent = agent.id } label: {
                            Text(agent.id == recommended ? L("\(agent.name) - Recommended") : agent.name)
                            Text(connected.contains(agent.id) ? L("Connected to this image") : L("Not connected - sending connects it to this image"))
                        }
                    }
                } label: { Text(target.name) }
                .menuStyle(.button)
                .buttonStyle(MarkButtonStyle())
                .fixedSize()
            } else if let provider = AgentCatalog.all.first {
                Button(L("Add agent")) { addAgent(provider) }.buttonStyle(MarkButtonStyle())
            }
            Button(L("Send")) {
                if let target { Task { await store.sendMarks(of: record.id, to: target.id, remember: target.id == recommended) } }
            }
            .buttonStyle(MarkButtonStyle(kind: .prominent))
            .disabled(target == nil || count == 0 || cover.sending)
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
        .animation(.snappy, value: current.marking)
        // Delivered: done here. A failure stays, to be read and tried again.
        .onChange(of: cover.sent) { _, sent in if sent != nil { model.close() } }
    }
}

/// One of a gallery's pictures, loaded off the main thread; its place stays filled meanwhile.
struct GalleryPicture: View {
    let file: String
    let dataFolder: URL
    /// Fills its frame, cropping, rather than fitting it.
    var fill = false
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: fill ? .fill : .fit)
            } else {
                Theme.surfaceDeep
            }
        }
        .task(id: file) {
            image = if let cached = ImageCardLayer.cache[file] { cached } else { await ImageCardLayer.picture(file, in: dataFolder) }
        }
    }
}
