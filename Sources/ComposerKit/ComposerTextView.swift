import ChatMarkup
import Connections
import SwiftUI

#if os(macOS)
public typealias BaseTextView = NSTextView
public typealias BaseTextViewDelegate = NSTextViewDelegate
#else
public typealias BaseTextView = UITextView
public typealias BaseTextViewDelegate = UITextViewDelegate
#endif

/// The composer's text view: plain text plus mentions, each one character drawn as a pill, with
/// the `@`, `@@` and `/` picker. What the platforms do apart (events, pasteboard, scrolling) is at
/// the end of the file.
public final class ComposerTextView: BaseTextView, BaseTextViewDelegate {
    var target: ComposerTarget?
    /// The field scrolls past this height.
    var maxHeight: CGFloat = .infinity
    /// Where the `@` being completed sits.
    private var mentionStart: Int?
    /// The width the text was last measured at.
    private var measuredWidth: CGFloat = 0
    #if os(macOS)
    /// Its own: the board's undo is not the text's.
    private let undo = UndoManager()
    private lazy var panel = model.map { MentionPanel(model: $0.picker) }
    #else
    /// The text's length before the edit under way.
    private var length = 0
    #endif

    /// Marks the `@@` chip: while it is in the draft, what follows it up to the cursor filters
    /// the organization's other agents.
    static let chip = NSAttributedString.Key("otherProjectsChip")
    /// Between the text and the field's sides.
    static let padding: CGFloat = 4
    private static var font: PlatformFont { .systemFont(ofSize: ComposerStyle.shared.textSize) }
    private static var inset: CGFloat { (ComposerStyle.shared.height - lineHeight) / 2 }
    public nonisolated static var lineHeight: CGFloat { ComposerStyle.shared.lineHeight }

    static var plain: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        return [.font: font, .foregroundColor: PlatformColor(ComposerStyle.shared.ink), .paragraphStyle: paragraph, .baselineOffset: 1]
    }

    /// The field's height showing `lines` lines.
    public nonisolated static func height(lines: Int) -> CGFloat {
        ComposerStyle.shared.height + CGFloat(lines - 1) * lineHeight
    }

    private var model: ComposerModel? { target.map { ComposerDrafts.model($0.id) } }

    init() {
        // TextKit 1 from the start: asking a TextKit 2 view for its layout manager swaps its layout midway.
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = Self.padding
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        delegate = self
        font = Self.font
        typingAttributes = Self.plain
        setUp()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Text and height

    /// Puts a serialized draft in the field, the cursor at its end.
    func load(_ text: String) {
        let known = text.contains("@[") ? target?.elements() ?? [] : []
        storage.setAttributedString(Self.attributed(BoardMention.parse(text).map { part in
            guard case .mention(let mention) = part, let current = known.first(where: { $0.id == mention.id }) else { return part }
            return .mention(BoardMention(name: mention.name, type: mention.type, id: mention.id, provider: current.provider))
        }))
        forgetUndo()
        caret = NSRange(location: storage.length, length: 0)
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
        let layout = container.layoutManager
        layout?.ensureLayout(for: container)
        return max(ceil(layout?.usedRect(for: container).height ?? 0) + Self.inset * 2, Self.height(lines: 1))
    }

    /// The whole text shows once the field has grown: nothing to scroll.
    var fits: Bool { textHeight <= maxHeight + 1 }

    private func changed() {
        if let target, let model {
            ComposerDrafts.save(BoardMention.serialize(storage), for: target.id)
            // Each only when it changes: a write redraws what reads it, on every key otherwise.
            let empty = storage.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if model.isEmpty != empty { model.isEmpty = empty }
            if model.isBlank != storage.string.isEmpty { model.isBlank = storage.string.isEmpty }
        }
        #if os(iOS)
        length = storage.length
        #endif
        measure()
    }

    private func measure() {
        guard frame.width > 0 else { return }
        let height = textHeight
        fit(height)
        if let model, model.textHeight != height { withAnimation(.snappy) { model.textHeight = height } }
        if !fits { followCaret() }
    }

    /// A narrower field wraps the draft onto more lines. Later: SwiftUI is laying this view out.
    private func remeasure() {
        guard frame.width != measuredWidth else { return }
        measuredWidth = frame.width
        DispatchQueue.main.async { [weak self] in self?.measure() }
    }

    /// The user's edit is in.
    private func edited() {
        typingAttributes = Self.plain
        updatePicker()
        changed()
        guard let target, let model else { return }
        if model.notice != nil { model.notice = nil }
        if target.notice != nil { target.clearNotice() }
    }

    private func moved() {
        typingAttributes = Self.plain
        if mentionStart != nil || chipRange != nil { updatePicker() }
    }

    // MARK: Sending

    /// `now`: interrupts the agent first when it is working, so it reads this now.
    func submit(now: Bool = false) {
        guard let target, let model else { return }
        let text = BoardMention.serialize(storage).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !model.files.isEmpty, !model.isSending else { return }
        if let reason = target.send(NSAttributedString(attributedString: storage), model.files.compactMap(\.path), now) { return model.notice = reason }
        withAnimation(.snappy) { model.files = [] }
        ComposerDrafts.changed()
        load("")
        closePicker()
        if Self.isCommand(text) { target.sentCommand?(self) }
    }

    /// `/name …`, not a path like `/Users/…`.
    static func isCommand(_ text: String) -> Bool {
        text.hasPrefix("/") && !(text.dropFirst().prefix { !$0.isWhitespace }.contains("/")) && text.count > 1
    }

    // MARK: Mentions

    static func token(_ mention: BoardMention) -> NSAttributedString {
        pill(BoardName.clean(mention.name) ?? mention.type, icon: .mention(mention), key: BoardMention.attribute, value: mention)
    }

    /// `text` and its icon on a soft accent capsule: one character, so the cursor steps over it, a
    /// backspace takes it whole and it never breaks across lines.
    private static func pill(_ text: String, icon: PickerItem?, key: NSAttributedString.Key, value: Any) -> NSAttributedString {
        let style = ComposerStyle.shared
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let label = NSAttributedString(string: text, attributes: [.font: PlatformFont.systemFont(ofSize: style.pillSize, weight: .medium),
                                                                  .foregroundColor: PlatformColor(style.ink), .paragraphStyle: paragraph])
        let side = style.pillSize - 1
        let glyph = icon.flatMap { style.icon($0, side, 3) }
        let leading: CGFloat = glyph == nil ? 8 : side + 12
        let width = min(ceil(label.size().width), 220)
        let size = CGSize(width: leading + width + 8, height: lineHeight - 1)
        let image = drawn(size) { context in
            let rect = CGRect(origin: .zero, size: size)
            context.setFillColor(PlatformColor(style.pill).cgColor)
            context.addPath(CGPath(roundedRect: rect.insetBy(dx: 1, dy: 0), cornerWidth: rect.height / 2, cornerHeight: rect.height / 2, transform: nil))
            context.fillPath()
            if let glyph {
                // The context counts down from the top; an image is drawn up from its bottom.
                context.saveGState()
                context.translateBy(x: 0, y: size.height)
                context.scaleBy(x: 1, y: -1)
                context.draw(glyph, in: CGRect(x: 8, y: (size.height - side) / 2, width: side, height: side))
                context.restoreGState()
            }
            let height = ceil(label.size().height)
            label.draw(in: CGRect(x: leading, y: (size.height - height) / 2, width: width, height: height))
        }
        #if os(macOS)
        image.accessibilityDescription = text
        #else
        image.accessibilityLabel = text
        #endif
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(origin: CGPoint(x: 0, y: (font.capHeight - size.height) / 2), size: size)
        let token = NSMutableAttributedString(attachment: attachment)
        token.addAttributes(plain.merging([key: value]) { $1 }, range: NSRange(location: 0, length: token.length))
        return token
    }

    /// After `text` was typed: the second `@` of a word turns `@@` into the chip, and a space after
    /// a whole name turns `@Name` into its pill. In a chat, where `@` only names its agents, the
    /// name's last letter does already.
    private func finish(_ text: String) {
        let inChat = target?.members.isEmpty == false
        guard chipRange == nil, inChat || text == "@" || text == " " else { return }
        let cursor = caret.location
        let before = (storage.string as NSString).substring(to: cursor)
        if case .place(let start, "") = PickerQuery.parse(before) { return enterOtherProjects(at: start) }
        guard before.contains("@"), let mentions = target?.mentionables else { return }
        let spaced = text == " "
        guard let found = Self.finished(spaced ? String(before.dropLast()) : before, in: mentions, before: spaced ? " " : "") else { return }
        let token = Self.token(found.mention)
        replace(NSRange(location: found.start, length: cursor - found.start), with: spaced ? Self.spaced(token) : token)
    }

    /// The element `text` ends naming whole, as `@Name`, and where; nil while a longer name can
    /// still follow (one that goes on with `next`).
    static func finished(_ text: String, in mentions: [BoardMention], before next: String = " ") -> (start: Int, mention: BoardMention)? {
        guard let found = ChatMention.finished(text, names: mentions.map(\.name)),
              !mentions.contains(where: { $0.name.count > found.name.count && $0.name.lowercased().hasPrefix(found.name.lowercased() + next) }),
              let mention = mentions.first(where: { $0.name == found.name }) else { return nil }
        return (text.utf16.distance(from: text.startIndex, to: found.range.lowerBound), mention)
    }

    private static func spaced(_ text: NSAttributedString) -> NSAttributedString {
        let spaced = NSMutableAttributedString(attributedString: text)
        spaced.append(NSAttributedString(string: " ", attributes: plain))
        return spaced
    }

    /// Opens, filters or closes the picker from the `@word` before the cursor, or from a `/command`
    /// that starts the draft.
    private func updatePicker() {
        guard let target else { return closePicker() }
        let text = storage.string as NSString
        let cursor = min(caret.location, text.length)
        // `@@` mode: the chip, then a free query (spaces too) up to the cursor.
        if let chip = chipRange {
            guard cursor >= NSMaxRange(chip) else { return closePicker() }
            mentionStart = chip.location
            return showPicker(target.beyond(otherProjectsQuery ?? ""))
        }
        switch PickerQuery.parse(text.substring(to: cursor)) {
        case .command(let query):
            mentionStart = 0
            showPicker(target.commands().filter { query.isEmpty || $0.name.lowercased().hasPrefix(query) }.map(PickerItem.command))
        case .mention(let start, let query):
            mentionStart = start
            showPicker(target.mentionables.filter { query.isEmpty || $0.name.lowercased().contains(query) }.map(PickerItem.mention))
        case .place, nil:
            closePicker()
        }
    }

    /// Where the `@@` chip sits in the draft, while it is there.
    var chipRange: NSRange? {
        var found: NSRange?
        storage.enumerateAttribute(Self.chip, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
            if value != nil { found = range; stop.pointee = true }
        }
        return found
    }

    /// The `@@` query: what follows the chip up to the cursor; nil out of the mode.
    var otherProjectsQuery: String? {
        guard let chip = chipRange, caret.location >= NSMaxRange(chip) else { return nil }
        return (storage.string as NSString).substring(with: NSRange(location: NSMaxRange(chip), length: caret.location - NSMaxRange(chip)))
    }

    /// Turns the `@@` at `start` into the chip, the cursor after it.
    private func enterOtherProjects(at start: Int) {
        replace(NSRange(location: start, length: 2), with: Self.pill(target?.members.isEmpty == false ? L("Outside this chat") : L("Other projects"), icon: nil, key: Self.chip, value: true))
    }

    /// Takes the chip out; what was typed after it stays as text.
    private func exitOtherProjects() {
        guard let chip = chipRange else { return }
        let cursor = caret.location
        replace(chip, with: NSAttributedString())
        caret = NSRange(location: cursor > chip.location ? cursor - chip.length : cursor, length: 0)
        closePicker()
    }

    private func showPicker(_ matches: [PickerItem]) {
        guard let model, matches.contains(where: { !$0.isHeader }) else { return closePicker() }
        model.picker.pick = { [weak self] in self?.take($0) }
        if model.picker.matches != matches { model.picker.matches = matches }
        model.picker.selected = matches.firstIndex { !$0.isHeader } ?? 0
        presentPicker()
    }

    private func closePicker() {
        mentionStart = nil
        if let model, !model.picker.matches.isEmpty { model.picker.matches = [] }
        #if os(macOS)
        panel?.close()
        #endif
    }

    /// The picker's chosen row, while it is open.
    private var chosen: PickerItem? {
        guard let picker = model?.picker, picker.matches.indices.contains(picker.selected) else { return nil }
        return picker.matches[picker.selected]
    }

    /// Picks `item`; a command runs, as in the agent's own input (Tab only completes it).
    private func take(_ item: PickerItem) {
        pick(item)
        if case .command = item { submit() }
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
        replace(NSRange(location: start, length: caret.location - start), with: Self.spaced(picked))
        closePicker()
    }

    /// Attaches what the pasteboard holds, or pastes text copied from a composer with its mentions; false for any other text.
    private func pasteOwn(_ pasteboard: PlatformPasteboard, text: String?) -> Bool {
        if attach(from: pasteboard) { return true }
        guard let text, text.contains("@[") else { return false }
        let parts = BoardMention.parse(text)
        guard parts.contains(where: { if case .mention = $0 { true } else { false } }) else { return false }
        replace(caret, with: Self.attributed(parts))
        return true
    }

    private func attach(from pasteboard: PlatformPasteboard) -> Bool {
        guard let target, target.takes(pasteboard) else { return false }
        target.attach(pasteboard)
        return true
    }

    // MARK: macOS

    #if os(macOS)
    private var storage: NSTextStorage { textStorage! }
    private var container: NSTextContainer { textContainer! }
    private var caret: NSRange {
        get { selectedRange() }
        set { setSelectedRange(newValue) }
    }

    private func setUp() {
        isRichText = false
        allowsUndo = true
        drawsBackground = false
        defaultParagraphStyle = Self.plain[.paragraphStyle] as? NSParagraphStyle
        insertionPointColor = NSColor(ComposerStyle.shared.caret)
        textContainerInset = CGSize(width: 0, height: Self.inset)
        minSize = .zero
        maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // `fit` alone sets its height: the view's own rounds to pixels at the board's zoom, and the two took turns on every key.
        isVerticallyResizable = false
        isHorizontallyResizable = false
        autoresizingMask = .width
        setAccessibilityLabel(L("Prompt"))
    }

    private func forgetUndo() { undo.removeAllActions() }

    public func undoManager(for view: NSTextView) -> UndoManager? { undo }

    private func followCaret() { scrollRangeToVisible(caret) }

    private func fit(_ height: CGFloat) {
        if frame.height != height { super.setFrameSize(CGSize(width: frame.width, height: height)) }
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        remeasure()
    }

    private static func drawn(_ size: CGSize, _ draw: @escaping (CGContext) -> Void) -> NSImage {
        NSImage(size: size, flipped: true) { _ in
            NSGraphicsContext.current.map { draw($0.cgContext) }
            return true
        }
    }

    /// Replaces `range` as an edit of the user's (it can be undone), the cursor after it.
    private func replace(_ range: NSRange, with text: NSAttributedString) {
        guard shouldChangeText(in: range, replacementString: text.string) else { return }
        storage.replaceCharacters(in: range, with: text)
        caret = NSRange(location: range.location + text.length, length: 0)
        didChangeText()
    }

    private func presentPicker() {
        guard let window, let scroll = enclosingScrollView else { return }
        panel?.show(beside: window.convertToScreen(scroll.convert(scroll.bounds, to: nil)), in: window)
    }

    /// The caret with the field's margin around it, so the last line isn't flush with the edge. A
    /// text that fits stays put: scrolling to where it is moves it by a fraction of a pixel when the
    /// board's zoom isn't whole, and the text shook on every key.
    public override func scrollRangeToVisible(_ range: NSRange) {
        guard !fits else { return }
        guard range.length == 0, let layoutManager, layoutManager.numberOfGlyphs > 0 else { return super.scrollRangeToVisible(range) }
        let atEnd = range.location >= storage.length
        var line = layoutManager.extraLineFragmentRect
        if !atEnd || line.isEmpty {
            let glyph = min(layoutManager.glyphIndexForCharacter(at: range.location), layoutManager.numberOfGlyphs - 1)
            line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        }
        scrollToVisible(CGRect(x: 0, y: line.minY, width: 1, height: line.height + Self.inset * 2))
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { closePicker() }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Back in the field with the `@@` chip in it: the mode's list comes back.
    public override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        if chipRange != nil { DispatchQueue.main.async { [weak self] in self?.updatePicker() } }
        return true
    }

    public func textDidChange(_ notification: Notification) { edited() }

    public func textViewDidChangeSelection(_ notification: Notification) { moved() }

    /// Completes once the text view has finished its own edit: changing the text inside it leaves the layout behind.
    public override func insertText(_ text: Any, replacementRange: NSRange) {
        super.insertText(text, replacementRange: replacementRange)
        // Dictation brings more than a character at once: the last one tells.
        if let last = (text as? String)?.last { finish(String(last)) }
    }

    /// Control-V pastes a picture, as in the agent's terminal; otherwise it keeps its text-view meaning.
    public override func keyDown(with event: NSEvent) {
        // Esc leaves the `@@` mode before anything else can take it.
        if event.keyCode == 53, chipRange != nil { return exitOtherProjects() }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .control, event.charactersIgnoringModifiers == "v",
           attach(from: .general) { return }
        super.keyDown(with: event)
    }

    public func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(insertNewline(_:)) where NSApp.currentEvent?.modifierFlags.contains(.shift) == true,
             #selector(insertNewlineIgnoringFieldEditor(_:)):
            insertText("\n", replacementRange: selectedRange())
        case #selector(insertNewline(_:)):
            if let chosen { take(chosen) } else { submit() }
        case #selector(moveDown(_:)) where chosen != nil:
            model?.picker.move(by: 1)
        case #selector(moveUp(_:)) where chosen != nil:
            model?.picker.move(by: -1)
        case #selector(cancelOperation(_:)) where chipRange != nil, #selector(complete(_:)) where chipRange != nil:
            exitOtherProjects()
        case #selector(cancelOperation(_:)) where chosen != nil:
            closePicker()
        case #selector(insertTab(_:)) where chosen != nil:
            chosen.map(pick)
        default:
            return false
        }
        return true
    }

    public override func paste(_ sender: Any?) {
        if !pasteOwn(.general, text: NSPasteboard.general.string(forType: .string)) { pasteAsPlainText(sender) }
    }

    /// A plain-text view greys out Paste for a picture alone, so `paste` would never run.
    public override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), target?.takes(.general) == true { return true }
        return super.validateUserInterfaceItem(item)
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        attach(from: sender.draggingPasteboard) || super.performDragOperation(sender)
    }

    /// Mentions leave as text, not as the attachment character that draws them.
    public override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string else { return super.writeSelection(to: pasteboard, type: type) }
        return pasteboard.setString(BoardMention.serialize(storage.attributedSubstring(from: caret)), forType: .string)
    }
    #endif

    // MARK: iOS

    #if os(iOS)
    private var storage: NSTextStorage { textStorage }
    private var container: NSTextContainer { textContainer }
    private var caret: NSRange {
        get { selectedRange }
        set { selectedRange = newValue }
    }

    private func setUp() {
        backgroundColor = .clear
        tintColor = UIColor(ComposerStyle.shared.caret)
        textContainerInset = UIEdgeInsets(top: Self.inset, left: 0, bottom: Self.inset, right: 0)
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        accessibilityLabel = L("Prompt")
    }

    /// The text view's own undo doesn't know the edits made here: replaying it past one would run off the text.
    private func forgetUndo() { undoManager?.removeAllActions() }

    private func fit(_ height: CGFloat) {}

    /// The system scrolls to the caret itself, but leaves the last line flush with the field's
    /// edge: at the text's end, on to the margin. Later: it scrolls after the edit.
    private func followCaret() {
        guard caret.location == storage.length else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !fits, caret.location == storage.length else { return }
            setContentOffset(CGPoint(x: 0, y: textHeight - bounds.height), animated: false)
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        remeasure()
    }

    /// Typing scrolls to the caret before the field has grown, which would hide the first line
    /// until the growth ends: a text that will fit stays at its top.
    public override var contentOffset: CGPoint {
        get { super.contentOffset }
        set { super.contentOffset = fits ? .zero : newValue }
    }

    public override func setContentOffset(_ offset: CGPoint, animated: Bool) {
        super.setContentOffset(fits ? .zero : offset, animated: animated && !fits)
    }

    private static func drawn(_ size: CGSize, _ draw: @escaping (CGContext) -> Void) -> UIImage {
        UIGraphicsImageRenderer(size: size).image { draw($0.cgContext) }
    }

    private func replace(_ range: NSRange, with text: NSAttributedString) {
        storage.replaceCharacters(in: range, with: text)
        caret = NSRange(location: range.location + text.length, length: 0)
        forgetUndo()
        edited()
    }

    /// The list shows over the composer, which observes it.
    private func presentPicker() {}

    public func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        // Return takes the chosen row, as on the Mac; with no list open it breaks the line.
        if text == "\n", let chosen {
            take(chosen)
            return false
        }
        return true
    }

    public func textViewDidChange(_ textView: UITextView) {
        // Told by the text itself: dictation and suggestions don't come key by key.
        let grew = storage.length > length
        edited()
        guard grew, markedTextRange == nil, caret.length == 0, caret.location > 0 else { return }
        finish((storage.string as NSString).substring(with: NSRange(location: caret.location - 1, length: 1)))
    }

    public func textViewDidChangeSelection(_ textView: UITextView) { moved() }

    /// Tab, on a keyboard, takes the chosen row.
    public override var keyCommands: [UIKeyCommand]? {
        guard chosen != nil else { return super.keyCommands }
        let tab = UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(takeChosen))
        tab.wantsPriorityOverSystemBehavior = true
        return [tab] + (super.keyCommands ?? [])
    }

    @objc private func takeChosen() { chosen.map(pick) }

    public override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), target?.takes(.general) == true { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    public override func paste(_ sender: Any?) {
        if !pasteOwn(.general, text: UIPasteboard.general.string) { super.paste(sender) }
    }

    /// Mentions leave as text, not as the attachment character that draws them.
    public override func copy(_ sender: Any?) {
        UIPasteboard.general.string = BoardMention.serialize(storage.attributedSubstring(from: caret))
    }

    public override func cut(_ sender: Any?) {
        copy(sender)
        replace(caret, with: NSAttributedString())
    }
    #endif
}

#if os(macOS)
struct ComposerField: NSViewRepresentable {
    let target: ComposerTarget
    let maxHeight: CGFloat

    func makeNSView(context: Context) -> ComposerScrollView {
        let view = ComposerTextView()
        view.start(target, maxHeight: maxHeight)
        return ComposerScrollView(view)
    }

    func updateNSView(_ scroll: ComposerScrollView, context: Context) {
        scroll.text.target = target
        scroll.text.maxHeight = maxHeight
    }
}

/// Holds the text still while it fits (the field grows around it) and scrolls it past its limit.
final class ComposerScrollView: NSScrollView {
    let text: ComposerTextView

    init(_ view: ComposerTextView) {
        text = view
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
        if text.fits || event.modifierFlags.contains(.command) { nextResponder?.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
    }

    /// Typing scrolls to the caret before the field has grown, which would hide the first line
    /// until the growth ends: a text that will fit stays at its top.
    private final class Clip: NSClipView {
        override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
            var bounds = super.constrainBoundsRect(proposed)
            if (superview as? ComposerScrollView)?.text.fits == true { bounds.origin.y = 0 }
            return bounds
        }
    }
}
#else
struct ComposerField: UIViewRepresentable {
    let target: ComposerTarget
    let maxHeight: CGFloat

    func makeUIView(context: Context) -> ComposerTextView {
        let view = ComposerTextView()
        view.start(target, maxHeight: maxHeight)
        return view
    }

    func updateUIView(_ view: ComposerTextView, context: Context) {
        view.target = target
        view.maxHeight = maxHeight
    }

    /// Whatever it is given: `Composer` sets its height from the text's.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ComposerTextView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}
#endif

extension ComposerTextView {
    /// Shows `target`'s draft. Not while SwiftUI builds the view: this writes what it reads.
    func start(_ target: ComposerTarget, maxHeight: CGFloat) {
        self.target = target
        self.maxHeight = maxHeight
        ComposerDrafts.model(target.id).view = self
        DispatchQueue.main.async { [weak self] in self?.load(ComposerDrafts.text(target.id)) }
    }
}
