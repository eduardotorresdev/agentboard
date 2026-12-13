import AppKit
import ChatMarkup
import Orchestration
import SwiftUI

/// An agent a chat message can name: its name and its program's mark.
struct ChatTag: Hashable {
    let name: String
    let provider: String
}

/// The chat's message field: plain text plus agent tags (icon and name), each one piece that a
/// backspace takes whole. `@` and the start of a name offers the agents that fit (`query`); Tab
/// or a click takes the first, and a whole name typed after `@` becomes a tag at the next space.
/// `text` is the message as sent: each tag as `@Name`, which the core reads.
struct ChatField: NSViewRepresentable {
    @Binding var text: String
    /// What follows the `@` being typed, while there is one.
    @Binding var query: String?
    let placeholder: String
    let tags: [ChatTag]
    let submit: () -> Void
    /// Files or a picture pasted with Command-V.
    let paste: ([ImageSource]) -> Void
    /// Bumped to put the caret in the field.
    var focus = 0
    /// Set to a name to make the `@` being typed its tag (a suggestion was clicked).
    @Binding var pick: String?

    func makeNSView(context: Context) -> NSScrollView {
        let view = ChatTextView()
        view.field = self
        view.delegate = view
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.font = ChatTextView.font
        view.textColor = NSColor(Theme.ink)
        view.insertionPointColor = NSColor(Theme.ink)
        view.typingAttributes = ChatTextView.plain
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.isVerticallyResizable = true
        view.autoresizingMask = .width
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? ChatTextView else { return }
        view.field = self
        view.placeholder = placeholder
        // Cleared after sending, or set from outside: tags come back as plain `@Name`.
        if ChatTextView.serialize(view.attributedString()) != text {
            view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: ChatTextView.plain))
        }
        if let name = pick {
            DispatchQueue.main.async {
                view.tag(name, replacingQuery: true)
                pick = nil
            }
        }
        if view.focused != focus {
            view.focused = focus
            DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        }
        view.needsDisplay = true
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let view = nsView.documentView as? ChatTextView, let width = proposal.width else { return nil }
        view.frame.size.width = width
        let lines = min(max(view.lineCount, 1), 8)
        return CGSize(width: width, height: CGFloat(lines) * ChatTextView.lineHeight)
    }
}

final class ChatTextView: NSTextView, NSTextViewDelegate {
    var field: ChatField?
    var placeholder = ""
    var focused = 0

    static let font = NSFont.systemFont(ofSize: Theme.Font.readingSize)
    static let lineHeight = NSLayoutManager().defaultLineHeight(for: font)
    static let plain: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(Theme.ink)]
    /// Marks a tag's attachment with the agent's name.
    static let tagName = NSAttributedString.Key("chatTag")

    var lineCount: Int {
        guard let layoutManager, let textContainer else { return 1 }
        layoutManager.ensureLayout(for: textContainer)
        return max(1, Int((layoutManager.usedRect(for: textContainer).height / Self.lineHeight).rounded()))
    }

    /// The message as sent: each tag as `@Name`.
    static func serialize(_ text: NSAttributedString) -> String {
        var out = ""
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
            if let name = attributes[tagName] as? String { out += "@" + name } else { out += text.attributedSubstring(from: range).string }
        }
        return out
    }

    /// The text before the caret, tags left out (an `@` in one isn't a new mention).
    private var typedBeforeCaret: String {
        let caret = selectedRange().location
        var out = ""
        textStorage?.enumerateAttributes(in: NSRange(location: 0, length: caret)) { attributes, range, _ in
            out += attributes[Self.tagName] != nil ? " " : (string as NSString).substring(with: range)
        }
        return out
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty else { return }
        NSAttributedString(string: placeholder, attributes: [.font: Self.font, .foregroundColor: NSColor(Theme.inkMuted)]).draw(at: .zero)
    }

    func textDidChange(_ notification: Notification) {
        report()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        let query = ChatMention.query(in: typedBeforeCaret)
        if field?.query != query { field?.query = query }
    }

    private func report() {
        let text = Self.serialize(attributedString())
        if field?.text != text { field?.text = text }
        let query = ChatMention.query(in: typedBeforeCaret)
        if field?.query != query { field?.query = query }
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        // A space right after `@` and a whole agent name makes it a tag first.
        if replacementString == " ", range.length == 0, let names = field?.tags.map(\.name),
           let found = ChatMention.finished(typedBeforeCaret, names: names) {
            tag(found.name, suffix: String(typedBeforeCaret[found.range]))
            return false
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 36, 76: // Return sends; Shift- or Option-Return breaks the line.
            if flags.contains(.shift) || flags.contains(.option) { insertNewlineIgnoringFieldEditor(nil) } else { field?.submit() }
        case 48 where field?.query != nil: // Tab takes the first agent that fits.
            if let query = field?.query, let name = ChatMention.matches(query, in: field?.tags.map(\.name) ?? []).first
                ?? field?.tags.first(where: { $0.name.caseInsensitiveCompare(query) == .orderedSame })?.name {
                tag(name, replacingQuery: true)
            }
        default: super.keyDown(with: event)
        }
    }

    override func paste(_ sender: Any?) {
        if let sources = ChatView.pasted(from: .general) { field?.paste(sources) } else { pasteAsPlainText(sender) }
    }

    /// Puts `name`'s tag and a space where the `@query` being typed is (`replacingQuery`), or over
    /// `suffix`, the text right before the caret.
    func tag(_ name: String, replacingQuery: Bool = false, suffix: String? = nil) {
        let typed = typedBeforeCaret
        let removed = suffix ?? (replacingQuery ? ChatMention.query(in: typed).map { "@" + $0 } ?? "" : "")
        // A tag reads as one character in `typed` and in the text alike, so lengths agree.
        let length = (removed as NSString).length, caret = selectedRange().location
        let replaced = NSRange(location: max(0, caret - length), length: min(length, caret))
        guard let provider = field?.tags.first(where: { $0.name == name })?.provider else { return }
        let piece = NSMutableAttributedString(attributedString: Self.token(name, provider: provider))
        piece.append(NSAttributedString(string: " ", attributes: Self.plain))
        guard shouldChangeText(in: replaced, replacementString: piece.string) else { return }
        textStorage?.replaceCharacters(in: replaced, with: piece)
        didChangeText()
        setSelectedRange(NSRange(location: replaced.location + piece.length, length: 0))
        typingAttributes = Self.plain
        report()
    }

    /// An agent's tag: its mark and name on a soft accent capsule, one attachment character.
    static func token(_ name: String, provider: String) -> NSAttributedString {
        let attachment = NSTextAttachment()
        let label = NSAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: Theme.Font.readingSize - 1, weight: .medium),
                                                                   .foregroundColor: NSColor(Theme.ink)])
        let icon = CardFrame.agentIcon(provider: provider).image(size: 12, scale: 2)
        let size = CGSize(width: ceil(label.size().width) + (icon == nil ? 12 : 30), height: ceil(lineHeight))
        attachment.image = NSImage(size: size, flipped: false) { rect in
            NSColor(Theme.accentSoft).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 0, dy: 1), xRadius: rect.height / 2 - 1, yRadius: rect.height / 2 - 1).fill()
            var x: CGFloat = 6
            if let icon {
                NSImage(cgImage: icon, size: CGSize(width: 12, height: 12)).draw(in: CGRect(x: x, y: (rect.height - 12) / 2, width: 12, height: 12))
                x += 16
            }
            label.draw(at: CGPoint(x: x, y: (rect.height - label.size().height) / 2))
            return true
        }
        attachment.bounds = CGRect(x: 0, y: font.descender, width: size.width, height: size.height)
        let token = NSMutableAttributedString(attachment: attachment)
        token.addAttributes(plain, range: NSRange(location: 0, length: token.length))
        token.addAttribute(tagName, value: name, range: NSRange(location: 0, length: token.length))
        return token
    }
}
