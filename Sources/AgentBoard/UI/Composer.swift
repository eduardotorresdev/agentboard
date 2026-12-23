import AgentRuntime
import AppKit
import ChatMarkup
import Connections
import Orchestration
import SwiftUI

/// Whom a composer writes to: an agent's card or a chat card, by its `id`.
@MainActor
struct ComposerTarget {
    let id: UUID
    let store: AgentStore
    let worktree: String
    let placeholder: String
    /// A chat's agents: offered first after `@`.
    var members: [UUID] = []
    /// Why nothing can be sent now, or nil.
    var blocker: String?
    /// Someone it reaches is in the middle of a turn: Send now interrupts.
    var working = false
    /// Sends the draft with its files (paths on the store's machine), now or once the turn ends.
    /// Answers why it couldn't, and the draft stays; nil when it went.
    let send: (_ draft: NSAttributedString, _ files: [String], _ now: Bool) -> String?

    var mentionables: [BoardMention] {
        let all = store.mentionables(in: worktree, except: id)
        return all.filter { members.contains($0.id) } + all.filter { !members.contains($0.id) }
    }

    /// Copies files to the store's machine and adds them to the draft.
    func attach(_ sources: [ImageSource]) {
        guard !sources.isEmpty else { return }
        let model = ComposerDrafts.model(id)
        Task {
            let paths = await store.attachmentPaths(sources, for: id)
            withAnimation(.snappy) { model.files += paths.filter { !model.files.contains($0) } }
            ComposerDrafts.changed()
        }
    }
}

/// What a composer shows besides its text, kept while its view comes and goes.
@MainActor
@Observable
final class ComposerModel {
    /// Files going with the next message, as their paths on the agent's machine.
    var files: [String] = []
    /// Why the last send didn't go, shown until the text changes.
    var notice: String?
    fileprivate(set) var isEmpty = true
    /// The whole text's height at the field's width.
    fileprivate(set) var textHeight = ComposerTextView.height(lines: 1)
    /// The composer's height on screen, rows above and below the text included.
    @ObservationIgnored fileprivate(set) var height = ComposerTextView.height(lines: 1)
    @ObservationIgnored fileprivate(set) weak var view: ComposerTextView?
}

/// Unsent composer text by card: kept while the board view comes and goes, and across launches.
@MainActor
enum ComposerDrafts {
    private static var models: [UUID: ComposerModel] = [:]
    /// Serialized drafts, read from the data folder once and written back on each change.
    private static var saved: [String: String] = {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }()
    private static var file: URL { DataFolder.url.appendingPathComponent("composer-drafts.json") }
    private static var pendingWrite: DispatchWorkItem?

    static func model(_ id: UUID) -> ComposerModel {
        if let model = models[id] { return model }
        let model = ComposerModel()
        models[id] = model
        return model
    }

    /// Puts the cursor in the card's composer; false when it has none on screen.
    @discardableResult
    static func focus(_ id: UUID) -> Bool {
        guard let view = models[id]?.view, let window = view.window else { return false }
        return window.makeFirstResponder(view)
    }

    static func text(_ id: UUID) -> String { saved[id.uuidString] ?? "" }

    static func save(_ text: String, for id: UUID) {
        guard self.text(id) != text else { return }
        saved[id.uuidString] = text.isEmpty ? nil : text
        changed()
    }

    /// The card is gone: so is its draft.
    static func forget(_ id: UUID) {
        models[id] = nil
        save("", for: id)
    }

    /// A prompt the core gave back: in front of whatever the user wrote since.
    static func restore(_ text: String, for id: UUID) {
        let current = self.text(id)
        save(current.isEmpty ? text : text + " " + current, for: id)
        models[id]?.view?.load(self.text(id))
    }

    /// Written once the typing pauses: a file write on every key stalls the field.
    static func changed() {
        pendingWrite?.cancel()
        let write = DispatchWorkItem { flush() }
        pendingWrite = write
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: write)
    }

    /// Writes the drafts still waiting to be written; the app calls it as it leaves.
    static func flush() {
        guard let write = pendingWrite else { return }
        write.cancel()
        pendingWrite = nil
        // Attached files come back as paths in the text after a relaunch.
        var drafts = saved
        for (id, model) in models where !model.files.isEmpty {
            drafts[id.uuidString] = [text(id), AgentStore.typed(model.files)].filter { !$0.isEmpty }.joined(separator: " ")
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(drafts).write(to: file, options: [.atomic])
    }
}

/// The field the user writes to agents in, the same on an agent's card and on a chat: `@` mentions
/// board elements, `@@` agents of other worktrees, Return sends and Shift-Return breaks the line.
/// It floats on glass over what is behind it and grows upward with the text, then scrolls.
struct Composer<Header: View>: View {
    let target: ComposerTarget
    var maxLines = 8
    /// Rows of the card's own above the text.
    @ViewBuilder let header: Header

    var body: some View {
        let model = ComposerDrafts.model(target.id)
        let store = target.store
        let empty = model.isEmpty && model.files.isEmpty
        let off = empty || target.blocker != nil
        let notice = model.notice ?? store.composerNotices[target.id] ?? (empty ? nil : target.blocker)
        VStack(alignment: .leading, spacing: 6) {
            header
            if !model.files.isEmpty { files(model) }
            if let notice {
                Text(notice).font(Theme.Font.caption).foregroundStyle(Theme.ink).lineLimit(2)
                    .padding(.horizontal, 8).padding(.top, 6)
                    .help(notice)
            }
            HStack(alignment: .bottom, spacing: 6) {
                Button { pickFiles() } label: { ComposerButton(symbol: "paperclip", on: false) }
                    .buttonStyle(.plain)
                    .help(L("Attaches pictures, videos or other files to the message."))
                    .accessibilityLabel(L("Attach"))
                ComposerField(target: target, maxHeight: ComposerTextView.height(lines: maxLines))
                    .frame(height: min(model.textHeight, ComposerTextView.height(lines: maxLines)))
                if !off && target.working {
                    Button { model.view?.submit(now: true) } label: {
                        Text(L("Send now")).font(Theme.Font.label).foregroundStyle(Theme.ink).lineLimit(1)
                            .padding(.horizontal, 10).frame(height: ComposerButton.size)
                            .background(Theme.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(L("An agent is working. Interrupts it so it reads this now."))
                    .padding(.bottom, ComposerButton.inset)
                    .transition(.opacity)
                }
                Button { model.view?.submit() } label: { ComposerButton(symbol: "arrow.up", on: !off) }
                    .buttonStyle(.plain)
                    .disabled(off)
                    .help(target.blocker ?? (target.working ? L("The agent is working: it reads this once its turn ends.")
                                                            : L("Sends the message to the agent (↩). Shift-Return breaks the line.")))
                    .accessibilityLabel(L("Send"))
            }
            ForEach(store.uploads[target.id] ?? []) { UploadRow(upload: $0) }
        }
        .padding(.horizontal, ComposerButton.inset)
        .modifier(ComposerGlass())
        .dropDestination(for: URL.self) { urls, _ in
            target.attach(urls.map(ImageSource.file))
            return true
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.height = $0 }
        .animation(.snappy, value: notice)
        .animation(.snappy, value: off)
        .animation(.snappy, value: store.uploads[target.id]?.count)
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        target.attach(panel.urls.map(ImageSource.file))
    }

    /// The files going with the next message, each with a button to leave it out.
    private func files(_ model: ComposerModel) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(model.files, id: \.self) { path in
                    let name = (path as NSString).lastPathComponent
                    HStack(spacing: 6) {
                        Image(systemName: "doc").font(Theme.Font.caption)
                        Text(name).font(Theme.Font.caption).lineLimit(1)
                        Button {
                            withAnimation(.snappy) { model.files.removeAll { $0 == path } }
                            ComposerDrafts.changed()
                        } label: {
                            Image(systemName: "xmark").font(Theme.Font.caption)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L("Remove \(name)"))
                    }
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 10).frame(height: 26)
                    .background(Theme.surface, in: Capsule())
                    .help(path)
                }
            }
        }
        .padding(.top, 6)
    }
}

/// A round button face: filled with the accent when it can act.
private struct ComposerButton: View {
    static let size: CGFloat = 28
    /// Centers it on the field's last line.
    static let inset = (ComposerTextView.height(lines: 1) - size) / 2
    let symbol: String
    let on: Bool

    var body: some View {
        Image(systemName: symbol).font(Theme.Font.label).foregroundStyle(on ? Theme.onAccent : Theme.ink)
            .frame(width: Self.size, height: Self.size)
            .background(on ? Theme.accent : Theme.surface, in: Circle())
            .padding(.bottom, Self.inset)
    }
}

/// Liquid Glass, tinted so the text stays readable over any terminal; a solid well before macOS 26.
private struct ComposerGlass: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous)
        if #available(macOS 26, *) {
            content.glassEffect(.regular.tint(Theme.surfaceDeep.opacity(0.8)), in: shape)
        } else {
            content.background(Theme.surfaceDeep, in: shape)
        }
    }
}

/// A file on its way to the host: "Sending name", a bar that eases toward its share, the percent.
private struct UploadRow: View {
    let upload: Upload

    var body: some View {
        HStack(spacing: 8) {
            Text(L("Sending \(upload.name)")).font(Theme.Font.caption).foregroundStyle(Theme.ink)
                .lineLimit(1).truncationMode(.middle)
            GeometryReader { box in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.surface)
                    Capsule().fill(Theme.accent).frame(width: box.size.width * upload.progress)
                }
            }
            .frame(height: 5)
            .animation(.smooth(duration: 0.6), value: upload.progress)
            Text("\(Int(upload.progress * 100))%").font(Theme.Font.caption).monospacedDigit().foregroundStyle(Theme.inkMuted)
                .frame(width: 34, alignment: .trailing)
        }
        .frame(height: 20)
        .padding(.horizontal, 8).padding(.bottom, 4)
        .accessibilityElement(children: .combine)
    }
}

private struct ComposerField: NSViewRepresentable {
    let target: ComposerTarget
    let maxHeight: CGFloat

    func makeNSView(context: Context) -> ComposerScrollView {
        let view = ComposerTextView()
        view.target = target
        let scroll = ComposerScrollView(view)
        scroll.maxHeight = maxHeight
        ComposerDrafts.model(target.id).view = view
        // Not while SwiftUI builds the view: this writes what it reads.
        DispatchQueue.main.async { view.load(ComposerDrafts.text(target.id)) }
        return scroll
    }

    func updateNSView(_ scroll: ComposerScrollView, context: Context) {
        scroll.maxHeight = maxHeight
        guard let view = scroll.documentView as? ComposerTextView else { return }
        if view.target?.placeholder != target.placeholder { view.needsDisplay = true }
        view.target = target
    }
}

/// Holds the text still while it fits (the field grows around it) and scrolls it past `maxHeight`.
final class ComposerScrollView: NSScrollView {
    var maxHeight: CGFloat = .infinity
    /// The whole text shows once the field has grown: nothing to scroll.
    var fits: Bool { (documentView?.frame.height ?? 0) <= maxHeight + 1 }

    init(_ view: ComposerTextView) {
        super.init(frame: .zero)
        contentView = Clip()
        contentView.drawsBackground = false
        drawsBackground = false
        // No bar: where the system always shows them it would sit there with nothing to scroll.
        hasVerticalScroller = false
        documentView = view
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The wheel goes to what is behind while there is nothing to scroll, and ⌘ always zooms the board.
    override func scrollWheel(with event: NSEvent) {
        if fits || event.modifierFlags.contains(.command) { nextResponder?.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
    }

    /// Typing scrolls to the caret before the field has grown, which would hide the first line
    /// until the growth ends: a text that will fit stays at its top.
    private final class Clip: NSClipView {
        override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
            var bounds = super.constrainBoundsRect(proposed)
            if (superview as? ComposerScrollView)?.fits == true { bounds.origin.y = 0 }
            return bounds
        }
    }
}

/// The composer's text view: plain text plus mentions, each one character drawn as a pill, with
/// the `@`, `@@` and `/` picker.
final class ComposerTextView: NSTextView, NSTextViewDelegate {
    var target: ComposerTarget?
    private lazy var picker = MentionPanel { [weak self] item in
        self?.pick(item)
        if case .command = item { self?.submit() }
    }
    /// Where the `@` being completed sits.
    private var mentionStart: Int?
    /// Its own: the board's undo is not the text's.
    private let undo = UndoManager()
    /// Marks the `@@` chip: while it is in the draft, what follows it up to the cursor filters
    /// the organization's other agents.
    static let chip = NSAttributedString.Key("otherProjectsChip")

    static let font = NSFont.systemFont(ofSize: Theme.Font.readingSize)
    /// Every line is this tall whatever is on it (pills, emoji), so none moves its neighbors.
    static let lineHeight: CGFloat = 20
    private static let inset: CGFloat = 9
    static let plain: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        return [.font: font, .foregroundColor: NSColor(Theme.ink), .paragraphStyle: paragraph, .baselineOffset: 1]
    }()

    /// The field's height showing `lines` lines.
    nonisolated static func height(lines: Int) -> CGFloat { CGFloat(lines) * 20 + 18 }

    private var model: ComposerModel? { target.map { ComposerDrafts.model($0.id) } }

    init() {
        // TextKit 1 from the start: asking a TextKit 2 view for its layout manager swaps its layout midway.
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 4
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        delegate = self
        isRichText = false
        allowsUndo = true
        drawsBackground = false
        font = Self.font
        defaultParagraphStyle = Self.plain[.paragraphStyle] as? NSParagraphStyle
        typingAttributes = Self.plain
        insertionPointColor = NSColor(Theme.accentText)
        textContainerInset = CGSize(width: 0, height: Self.inset)
        minSize = .zero
        maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = .width
        setAccessibilityLabel(L("Prompt"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Text and height

    /// Puts a serialized draft in the field, the cursor at its end.
    func load(_ text: String) {
        let known = text.contains("@[") ? target?.mentionables ?? [] : []
        textStorage?.setAttributedString(Self.attributed(BoardMention.parse(text).map { part in
            guard case .mention(let mention) = part, let current = known.first(where: { $0.id == mention.id }) else { return part }
            return .mention(BoardMention(name: mention.name, type: mention.type, id: mention.id, provider: current.provider))
        }))
        undo.removeAllActions()
        setSelectedRange(NSRange(location: textStorage?.length ?? 0, length: 0))
        typingAttributes = Self.plain
        changed()
    }

    static func attributed(_ parts: [BoardMention.Either]) -> NSAttributedString {
        let text = NSMutableAttributedString()
        for part in parts {
            switch part {
            case .text(let string): text.append(NSAttributedString(string: string, attributes: plain))
            case .mention(let mention): text.append(token(mention))
            }
        }
        return text
    }

    /// The text's height at the width the field has.
    var textHeight: CGFloat {
        guard let layoutManager, let textContainer else { return Self.height(lines: 1) }
        layoutManager.ensureLayout(for: textContainer)
        return max(ceil(layoutManager.usedRect(for: textContainer).height) + Self.inset * 2, Self.height(lines: 1))
    }

    private func changed() {
        needsDisplay = true
        if let target, let model {
            ComposerDrafts.save(textStorage.map { BoardMention.serialize($0) } ?? "", for: target.id)
            // Each only when it changes: a write redraws what reads it, on every key otherwise.
            let empty = string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if model.isEmpty != empty { model.isEmpty = empty }
        }
        measure()
    }

    private func measure() {
        guard frame.width > 0 else { return }
        let height = textHeight
        if frame.height != height { super.setFrameSize(CGSize(width: frame.width, height: height)) }
        if let model, model.textHeight != height { withAnimation(.snappy) { model.textHeight = height } }
        scrollRangeToVisible(selectedRange())
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        // A narrower card wraps the draft onto more lines. Later: SwiftUI is laying this view out.
        if widthChanged { DispatchQueue.main.async { [weak self] in self?.measure() } }
    }

    /// The caret with the field's margin around it, so the last line isn't flush with the edge.
    override func scrollRangeToVisible(_ range: NSRange) {
        guard range.length == 0, let layoutManager, layoutManager.numberOfGlyphs > 0 else { return super.scrollRangeToVisible(range) }
        let atEnd = range.location >= (string as NSString).length
        var line = layoutManager.extraLineFragmentRect
        if !atEnd || line.isEmpty {
            let glyph = min(layoutManager.glyphIndexForCharacter(at: range.location), layoutManager.numberOfGlyphs - 1)
            line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        }
        scrollToVisible(CGRect(x: 0, y: line.minY, width: 1, height: line.height + Self.inset * 2))
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, let placeholder = target?.placeholder else { return }
        var attributes = Self.plain
        attributes[.foregroundColor] = NSColor(Theme.inkMuted)
        let padding = textContainer?.lineFragmentPadding ?? 0
        (placeholder as NSString).draw(with: CGRect(x: padding, y: Self.inset, width: bounds.width - padding * 2, height: Self.lineHeight),
                                       options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { closePicker() }
        super.viewWillMove(toWindow: newWindow)
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    func textDidChange(_ notification: Notification) {
        typingAttributes = Self.plain
        updatePicker()
        changed()
        guard let target, let model else { return }
        if model.notice != nil { model.notice = nil }
        if target.store.composerNotices[target.id] != nil { target.store.composerNotices[target.id] = nil }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        typingAttributes = Self.plain
        if mentionStart != nil || chipRange != nil { updatePicker() }
    }

    // MARK: Pasting

    override func paste(_ sender: Any?) {
        if attach(from: .general) { return }
        // Text copied from a composer brings its mentions back.
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        let parts = BoardMention.parse(text)
        guard parts.contains(where: { if case .mention = $0 { true } else { false } }) else { return pasteAsPlainText(sender) }
        replace(selectedRange(), with: Self.attributed(parts))
    }

    /// Mentions leave as text, not as the attachment character that draws them.
    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let selected = textStorage?.attributedSubstring(from: selectedRange()) else {
            return super.writeSelection(to: pasteboard, type: type)
        }
        return pasteboard.setString(BoardMention.serialize(selected), forType: .string)
    }

    /// A plain-text view greys out Paste for a picture alone, so `paste` would never run.
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), Self.takesAttachment(from: .general) { return true }
        return super.validateUserInterfaceItem(item)
    }

    /// Control-V pastes a picture, as in the agent's terminal; otherwise it keeps its text-view meaning.
    override func keyDown(with event: NSEvent) {
        // Esc leaves the `@@` mode before anything else can take it.
        if event.keyCode == 53, chipRange != nil { return exitOtherProjects() }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .control, event.charactersIgnoringModifiers == "v",
           attach(from: .general) { return }
        super.keyDown(with: event)
    }

    /// Copied files, or a picture with no text: what goes in as files instead of pasted text.
    static func takesAttachment(from pasteboard: NSPasteboard) -> Bool {
        let sources = AgentStore.attachments(on: pasteboard)
        let hasFiles = sources.contains { if case .file = $0 { true } else { false } }
        return !sources.isEmpty && (hasFiles || pasteboard.string(forType: .string) == nil)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        attach(from: sender.draggingPasteboard) || super.performDragOperation(sender)
    }

    private func attach(from pasteboard: NSPasteboard) -> Bool {
        guard let target, Self.takesAttachment(from: pasteboard) else { return false }
        target.attach(AgentStore.attachments(on: pasteboard))
        return true
    }

    // MARK: Sending

    /// `now`: interrupts the agent first when it is working, so it reads this now.
    func submit(now: Bool = false) {
        guard let target, let model, let storage = textStorage else { return }
        let text = BoardMention.serialize(storage).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !model.files.isEmpty else { return }
        if let reason = target.send(NSAttributedString(attributedString: storage), model.files, now) { return model.notice = reason }
        withAnimation(.snappy) { model.files = [] }
        ComposerDrafts.changed()
        load("")
        closePicker()
        // A command may open a menu in the agent's terminal: keys go there, the board being first
        // responder for the focused card.
        if target.store.record(target.id) != nil, Self.isCommand(text),
           let board = sequence(first: self as NSView, next: { $0.superview }).first(where: { $0 is BoardView }) {
            window?.makeFirstResponder(board)
        }
    }

    /// `/name …`, not a path like `/Users/…`.
    static func isCommand(_ text: String) -> Bool {
        text.hasPrefix("/") && !(text.dropFirst().prefix { !$0.isWhitespace }.contains("/")) && text.count > 1
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let model = picker.model
        let open = picker.isShown && !model.matches.isEmpty
        switch selector {
        case #selector(insertNewline(_:)) where NSApp.currentEvent?.modifierFlags.contains(.shift) == true,
             #selector(insertNewlineIgnoringFieldEditor(_:)):
            insertText("\n", replacementRange: selectedRange())
        case #selector(insertNewline(_:)):
            guard open else { submit(); break }
            let item = model.matches[model.selected]
            pick(item)
            // Return on a command runs it, as in the agent's own input; Tab only completes it.
            if case .command = item { submit() }
        case #selector(moveDown(_:)) where open:
            model.move(by: 1)
        case #selector(moveUp(_:)) where open:
            model.move(by: -1)
        case #selector(cancelOperation(_:)) where chipRange != nil, #selector(complete(_:)) where chipRange != nil:
            exitOtherProjects()
        case #selector(cancelOperation(_:)) where picker.isShown:
            closePicker()
        case #selector(insertTab(_:)) where open:
            pick(model.matches[model.selected])
        default:
            return false
        }
        return true
    }

    // MARK: Mentions

    static func token(_ mention: BoardMention) -> NSAttributedString {
        pill(BoardName.clean(mention.name) ?? mention.type, icon: PickerItem.mention(mention).icon, key: BoardMention.attribute, value: mention)
    }

    /// `text` and its icon on a soft accent capsule: one character, so the cursor steps over it, a
    /// backspace takes it whole and it never breaks across lines.
    private static func pill(_ text: String, icon: CardIcon?, key: NSAttributedString.Key, value: Any) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let label = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: Theme.Font.bodySize, weight: .medium),
                                                                  .foregroundColor: NSColor(Theme.ink), .paragraphStyle: paragraph])
        let glyph = icon?.image(size: 12, scale: 3)
        let leading: CGFloat = glyph == nil ? 8 : 24
        let width = min(ceil(label.size().width), 220)
        let size = CGSize(width: leading + width + 8, height: lineHeight - 1)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor(Theme.accentTint).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 0), xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
            if let glyph {
                NSImage(cgImage: glyph, size: CGSize(width: 12, height: 12)).draw(in: CGRect(x: 8, y: (rect.height - 12) / 2, width: 12, height: 12))
            }
            let height = ceil(label.size().height)
            label.draw(in: CGRect(x: leading, y: (rect.height - height) / 2, width: width, height: height))
            return true
        }
        image.accessibilityDescription = text
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(origin: CGPoint(x: 0, y: (font.capHeight - size.height) / 2), size: size)
        let token = NSMutableAttributedString(attachment: attachment)
        token.addAttributes(plain.merging([key: value]) { $1 }, range: NSRange(location: 0, length: token.length))
        return token
    }

    /// Back in the field with the `@@` chip in it: the mode's list comes back.
    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        if chipRange != nil { DispatchQueue.main.async { [weak self] in self?.updatePicker() } }
        return true
    }

    /// Typing the second `@` of a word turns `@@` into the chip, and a space after a whole name
    /// turns `@Name` into its pill; both once the text view has finished its own edit: changing
    /// the text inside it leaves the layout behind.
    override func insertText(_ text: Any, replacementRange: NSRange) {
        super.insertText(text, replacementRange: replacementRange)
        guard chipRange == nil else { return }
        let cursor = selectedRange().location
        let before = (string as NSString).substring(to: cursor)
        if case .place(let start, "") = PickerQuery.parse(before) { return enterOtherProjects(at: start) }
        guard text as? String == " ", before.contains("@"), let mentions = target?.mentionables,
              let found = Self.finished(String(before.dropLast()), in: mentions) else { return }
        replace(NSRange(location: found.start, length: cursor - found.start), with: Self.spaced(Self.token(found.mention)))
    }

    /// The element `text` ends naming whole, as `@Name`, and where; nil while a longer name can still follow.
    static func finished(_ text: String, in mentions: [BoardMention]) -> (start: Int, mention: BoardMention)? {
        guard let found = ChatMention.finished(text, names: mentions.map(\.name)),
              !mentions.contains(where: { $0.name.lowercased().hasPrefix(found.name.lowercased() + " ") }),
              let mention = mentions.first(where: { $0.name == found.name }) else { return nil }
        return (text.utf16.distance(from: text.startIndex, to: found.range.lowerBound), mention)
    }

    private static func spaced(_ text: NSAttributedString) -> NSAttributedString {
        let spaced = NSMutableAttributedString(attributedString: text)
        spaced.append(NSAttributedString(string: " ", attributes: plain))
        return spaced
    }

    /// Replaces `range` as an edit of the user's (it can be undone), the cursor after it.
    private func replace(_ range: NSRange, with text: NSAttributedString) {
        guard shouldChangeText(in: range, replacementString: text.string) else { return }
        textStorage?.replaceCharacters(in: range, with: text)
        setSelectedRange(NSRange(location: range.location + text.length, length: 0))
        didChangeText()
    }

    /// Opens, filters or closes the picker from the `@word` before the cursor, or from a `/command`
    /// that starts the draft.
    private func updatePicker() {
        guard let target else { return closePicker() }
        let text = string as NSString
        let cursor = min(selectedRange().location, text.length)
        // `@@` mode: the chip, then a free query (spaces too) up to the cursor.
        if let chip = chipRange {
            guard cursor >= NSMaxRange(chip) else { return closePicker() }
            mentionStart = chip.location
            return showPicker(target.store.remoteItems(in: target.worktree, matching: otherProjectsQuery ?? ""))
        }
        switch PickerQuery.parse(text.substring(to: cursor)) {
        case .command(let query):
            guard let record = target.store.record(target.id) else { return closePicker() }
            mentionStart = 0
            let commands = record.provider?.commands(in: record.worktree) ?? []
            showPicker(commands.filter { query.isEmpty || $0.name.lowercased().hasPrefix(query) }.map(PickerItem.command))
        case .mention(let start, let query):
            mentionStart = start
            showPicker(target.mentionables.filter { query.isEmpty || $0.name.lowercased().contains(query) }.map(PickerItem.mention))
        case .place, nil:
            closePicker()
        }
    }

    /// Where the `@@` chip sits in the draft, while it is there.
    var chipRange: NSRange? {
        guard let storage = textStorage else { return nil }
        var found: NSRange?
        storage.enumerateAttribute(Self.chip, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
            if value != nil { found = range; stop.pointee = true }
        }
        return found
    }

    /// The `@@` query: what follows the chip up to the cursor; nil out of the mode.
    var otherProjectsQuery: String? {
        guard let chip = chipRange, selectedRange().location >= NSMaxRange(chip) else { return nil }
        return (string as NSString).substring(with: NSRange(location: NSMaxRange(chip), length: selectedRange().location - NSMaxRange(chip)))
    }

    /// Turns the `@@` at `start` into the chip, the cursor after it.
    private func enterOtherProjects(at start: Int) {
        replace(NSRange(location: start, length: 2), with: Self.pill(L("Other projects"), icon: nil, key: Self.chip, value: true))
    }

    /// Takes the chip out; what was typed after it stays as text.
    private func exitOtherProjects() {
        guard let chip = chipRange else { return }
        let cursor = selectedRange().location
        replace(chip, with: NSAttributedString())
        setSelectedRange(NSRange(location: cursor > chip.location ? cursor - chip.length : cursor, length: 0))
        closePicker()
    }

    private func showPicker(_ matches: [PickerItem]) {
        picker.model.matches = matches
        picker.model.selected = matches.firstIndex { !$0.isHeader } ?? 0
        if matches.allSatisfy(\.isHeader) { return closePicker() }
        if let window, let scroll = enclosingScrollView {
            picker.show(beside: window.convertToScreen(scroll.convert(scroll.bounds, to: nil)), in: window)
        }
    }

    private func closePicker() {
        mentionStart = nil
        picker.close()
    }

    /// Replaces the `@query` (or the `@@` chip and its query) with the element's pill, or the
    /// `/query` with the command, and a space.
    private func pick(_ item: PickerItem) {
        guard let start = mentionStart, !item.isHeader else { return }
        let picked = switch item {
        case .mention(let mention): Self.token(mention)
        // Where the agent is shows in its pill.
        case .remote(let remote), .member(let remote, _):
            Self.token(BoardMention(name: remote.shown, type: "agent", id: remote.agent.id, provider: remote.agent.provider))
        case .command, .header: NSAttributedString(string: item.title, attributes: Self.plain)
        }
        replace(NSRange(location: start, length: selectedRange().location - start), with: Self.spaced(picked))
        closePicker()
    }
}
