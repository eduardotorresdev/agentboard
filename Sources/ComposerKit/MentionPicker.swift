import Connections
import SwiftUI

@MainActor
@Observable
public final class MentionPickerModel {
    public var matches: [PickerItem] = []
    public var selected = 0
    /// The list sits over the field, its last row next to it.
    var above = false
    /// Takes the row the user tapped.
    @ObservationIgnored var pick: (PickerItem) -> Void = { _ in }

    public init() {}

    /// To the next row up or down that can be picked, past headers; stays at the ends.
    public func move(by step: Int) {
        var index = selected + step
        while matches.indices.contains(index), matches[index].isHeader { index += step }
        if matches.indices.contains(index) { selected = index }
    }
}

/// The `@` list: each element with its type; the chosen row follows the arrow keys into view.
struct MentionList: View {
    /// Shows this many rows before it scrolls; the phone's keyboard leaves room for few.
    #if os(macOS)
    private static let rows: CGFloat = 8
    #else
    private static let rows: CGFloat = 4
    #endif
    static var maxHeight: CGFloat { height(rows: rows) }
    static func height(rows: CGFloat) -> CGFloat { min(rows, Self.rows) * (ComposerStyle.shared.rowHeight + 2) + 10 }
    let model: MentionPickerModel
    @Environment(\.displayScale) private var scale

    var body: some View {
        let style = ComposerStyle.shared
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    // By position: two places can share a title.
                    ForEach(Array(model.matches.enumerated()), id: \.offset) { index, item in
                        if case .header(let title) = item {
                            Text(title).font(style.caption.weight(.semibold)).foregroundStyle(style.muted).lineLimit(1)
                                .padding(.horizontal, 8)
                                .frame(height: style.rowHeight, alignment: .bottomLeading)
                                .id(index)
                        } else {
                            Button { model.pick(item) } label: {
                                row(item)
                                    .padding(.horizontal, 8)
                                    .frame(height: style.rowHeight)
                                    .contentShape(.rect)
                                    .background(index == model.selected ? style.accentSoft : .clear,
                                                in: RoundedRectangle(cornerRadius: style.rowRadius, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .id(index)
                        }
                    }
                }
                .padding(6)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: model.selected) { _, selected in
                withAnimation(.snappy) { reader.scrollTo(selected) }
            }
        }
        .frame(height: Self.height(rows: CGFloat(model.matches.count)))
        .background(style.control, in: RoundedRectangle(cornerRadius: style.listRadius, style: .continuous))
    }

    @ViewBuilder private func row(_ item: PickerItem) -> some View {
        let style = ComposerStyle.shared
        HStack(spacing: 8) {
            if case .remote(let remote) = item {
                // `{project tile} Project  {worktree glyph} Worktree  {agent icon} Agent`, each name shrinking before the next.
                if let project = remote.project {
                    style.tile(project)
                    Text(project).font(style.body).foregroundStyle(style.muted).lineLimit(1)
                }
                Image(systemName: remote.isBoard ? "scribble.variable" : "arrow.triangle.branch")
                    .font(style.caption).foregroundStyle(style.muted).frame(width: 16)
                Text(remote.host.map { "\(remote.worktree) · \($0)" } ?? remote.worktree).font(style.body).foregroundStyle(style.muted).lineLimit(1)
                glyph(item)
                Text(BoardName.clean(remote.agent.name) ?? remote.agent.name).font(style.body.weight(.semibold))
                    .foregroundStyle(style.ink).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 0)
            } else {
                glyph(item)
                Text(item.title).font(style.body).foregroundStyle(style.ink).lineLimit(1)
                Spacer()
                Text(item.detail).font(style.caption).foregroundStyle(style.muted).lineLimit(1)
            }
        }
    }

    @ViewBuilder private func glyph(_ item: PickerItem) -> some View {
        if let image = ComposerStyle.shared.icon(item, 13, scale) { Image(decorative: image, scale: scale).frame(width: 16) }
    }
}

#if os(macOS)
/// The list in a borderless panel of its own under the composer (over it when the screen ends
/// there), so the card's view doesn't clip it. It never takes focus: typing stays in the composer.
@MainActor
final class MentionPanel {
    private static let width: CGFloat = 380
    let model: MentionPickerModel
    private var panel: NSPanel?

    init(model: MentionPickerModel) { self.model = model }

    func show(beside field: CGRect, in window: NSWindow) {
        let panel = self.panel ?? makePanel()
        let size = CGSize(width: Self.width, height: MentionList.maxHeight)
        model.above = field.minY - size.height - 6 < (window.screen?.visibleFrame.minY ?? -.infinity)
        panel.setFrame(CGRect(origin: CGPoint(x: field.minX, y: model.above ? field.maxY + 6 : field.minY - size.height - 6), size: size), display: true)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    func close() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentView = NSHostingView(rootView: Content(model: model))
        self.panel = panel
        return panel
    }

    private struct Content: View {
        let model: MentionPickerModel
        var body: some View { MentionList(model: model).frame(maxHeight: .infinity, alignment: model.above ? .bottom : .top) }
    }
}
#endif
