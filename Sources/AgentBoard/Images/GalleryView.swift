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
        switch event.keyCode {
        case 123: model.step(-1)
        case 124: model.step(1)
        case 53: model.escape()
        default: super.keyDown(with: event)
        }
    }
}

/// A gallery in a lightbox: one picture at a time, like slides, each marked with the pen; Send
/// delivers every picture's marks in one message.
struct GalleryView: View {
    let store: AgentStore
    let model: GalleryModel
    let addAgent: (any AgentProvider) -> Void
    @State private var appeared = false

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
                    HStack {
                        arrow(-1, enabled: index > 0)
                        Spacer()
                        arrow(1, enabled: index < pictures.count - 1)
                    }
                    .padding(.horizontal, 18)
                    slide(record, picture: picture, index: index, size: fitted, room: fitted.width + (geometry.size.width - fitted.width) / 2)
                        .id(index)
                        .transition(.asymmetric(insertion: .offset(x: model.direction * 90).combined(with: .opacity), removal: .opacity))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                strip(record, pictures: pictures, index: index)
                bar(record)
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
            Text(L("\(index + 1) of \(count)")).font(Theme.Font.label.monospacedDigit()).foregroundStyle(Theme.inkMuted)
            Spacer()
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
            if let target {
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
