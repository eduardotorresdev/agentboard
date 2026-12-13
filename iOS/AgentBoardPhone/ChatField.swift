import ChatMarkup
import SwiftUI
import UIKit

/// An agent a chat message can name: its name and its program's mark.
struct ChatTag: Hashable {
    let name: String
    let providerID: String

    /// Its mark as a picture, for a tag in the field or in a message.
    @MainActor var icon: UIImage? {
        if let cached = Self.icons[providerID] { return cached }
        let renderer = ImageRenderer(content: AgentIcon(providerID: providerID).frame(width: 14, height: 14))
        renderer.scale = 3
        let image = renderer.uiImage
        Self.icons[providerID] = image
        return image
    }

    @MainActor private static var icons: [String: UIImage] = [:]
}

/// The chat's message field, as the Mac's (`ChatField`): plain text plus agent tags (mark and name), each one piece a
/// backspace takes whole. `@` and the start of a name offers the agents that fit (`query`); a tap on one, or Tab on
/// a keyboard, takes it, and a whole name typed after `@` becomes a tag at the next space. `text` is the message as
/// sent: each tag as `@Name`, which the core reads.
struct ChatField: UIViewRepresentable {
    @Binding var text: String
    @Binding var query: String?
    let placeholder: String
    let tags: [ChatTag]
    /// Set to a name to make the `@` being typed its tag (a suggestion was tapped).
    @Binding var pick: String?

    func makeUIView(context: Context) -> ChatTextView {
        let view = ChatTextView()
        view.delegate = view
        view.backgroundColor = .clear
        view.font = ChatTextView.font
        view.textColor = UIColor(Theme.ink)
        view.tintColor = UIColor(Theme.accentText)
        view.typingAttributes = ChatTextView.plain
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: ChatTextView, context: Context) {
        view.field = self
        view.placeholder.text = placeholder
        if ChatTextView.serialize(view.attributedText) != text {
            view.attributedText = NSAttributedString(string: text, attributes: ChatTextView.plain)
            view.placeholder.isHidden = !text.isEmpty
        }
        if let name = pick {
            DispatchQueue.main.async {
                view.tag(name, replacingQuery: true)
                pick = nil
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ChatTextView, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        let fitted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: min(max(fitted.height, ChatTextView.font.lineHeight), ChatTextView.font.lineHeight * 6))
    }
}

final class ChatTextView: UITextView, UITextViewDelegate {
    var field: ChatField?
    let placeholder = UILabel()

    static let font = UIFont.preferredFont(forTextStyle: .body)
    static let plain: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor(Theme.ink)]
    /// Marks a tag's attachment with the agent's name.
    static let tagName = NSAttributedString.Key("chatTag")

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        placeholder.font = Self.font
        placeholder.textColor = UIColor(Theme.inkMuted)
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholder)
        NSLayoutConstraint.activate([placeholder.leadingAnchor.constraint(equalTo: leadingAnchor), placeholder.topAnchor.constraint(equalTo: topAnchor)])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The message as sent: each tag as `@Name`.
    static func serialize(_ text: NSAttributedString) -> String {
        var out = ""
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
            if let name = attributes[tagName] as? String { out += "@" + name } else { out += text.attributedSubstring(from: range).string }
        }
        return out
    }

    /// The text before the caret, each tag as a space (an `@` in one isn't a new mention).
    private var typedBeforeCaret: String {
        let caret = selectedRange.location
        var out = ""
        attributedText.enumerateAttributes(in: NSRange(location: 0, length: min(caret, attributedText.length))) { attributes, range, _ in
            out += attributes[Self.tagName] != nil ? " " : (attributedText.string as NSString).substring(with: range)
        }
        return out
    }

    func textViewDidChange(_ textView: UITextView) { report() }

    func textViewDidChangeSelection(_ textView: UITextView) {
        let query = ChatMention.query(in: typedBeforeCaret)
        if field?.query != query { field?.query = query }
    }

    private func report() {
        let text = Self.serialize(attributedText)
        placeholder.isHidden = !text.isEmpty
        if field?.text != text { field?.text = text }
        let query = ChatMention.query(in: typedBeforeCaret)
        if field?.query != query { field?.query = query }
        invalidateIntrinsicContentSize()
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText: String) -> Bool {
        // A space right after `@` and a whole agent name makes it a tag first.
        if replacementText == " ", range.length == 0, let names = field?.tags.map(\.name),
           let found = ChatMention.finished(typedBeforeCaret, names: names) {
            tag(found.name, suffix: String(typedBeforeCaret[found.range]))
            return false
        }
        return true
    }

    override var keyCommands: [UIKeyCommand]? {
        guard field?.query != nil else { return super.keyCommands }
        let tab = UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(takeFirst))
        tab.wantsPriorityOverSystemBehavior = true
        return [tab] + (super.keyCommands ?? [])
    }

    /// Tab takes the first agent that fits.
    @objc private func takeFirst() {
        guard let query = field?.query, let tags = field?.tags.map(\.name),
              let name = ChatMention.matches(query, in: tags).first ?? tags.first(where: { $0.caseInsensitiveCompare(query) == .orderedSame }) else { return }
        tag(name, replacingQuery: true)
    }

    /// Puts `name`'s tag and a space where the `@query` being typed is (`replacingQuery`), or over `suffix`, the text
    /// right before the caret.
    func tag(_ name: String, replacingQuery: Bool = false, suffix: String? = nil) {
        guard let tag = field?.tags.first(where: { $0.name == name }) else { return }
        let typed = typedBeforeCaret
        let removed = suffix ?? (replacingQuery ? ChatMention.query(in: typed).map { "@" + $0 } ?? "" : "")
        // A tag reads as one character in `typed` and in the text alike, so lengths agree.
        let length = (removed as NSString).length, caret = selectedRange.location
        let replaced = NSRange(location: max(0, caret - length), length: min(length, caret))
        let piece = NSMutableAttributedString(attributedString: Self.token(tag))
        piece.append(NSAttributedString(string: " ", attributes: Self.plain))
        let text = NSMutableAttributedString(attributedString: attributedText)
        text.replaceCharacters(in: replaced, with: piece)
        attributedText = text
        selectedRange = NSRange(location: replaced.location + piece.length, length: 0)
        typingAttributes = Self.plain
        report()
    }

    /// An agent's tag: its mark and name on a soft accent capsule, one attachment character.
    static func token(_ tag: ChatTag) -> NSAttributedString {
        let label = NSAttributedString(string: tag.name, attributes: [.font: UIFont.systemFont(ofSize: font.pointSize - 1, weight: .medium),
                                                                       .foregroundColor: UIColor(Theme.ink)])
        let icon = MainActor.assumeIsolated { tag.icon }
        let height = ceil(font.lineHeight)
        let size = CGSize(width: ceil(label.size().width) + (icon == nil ? 14 : 34), height: height)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            UIColor(Theme.accentSoft).setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 0, dy: 1), cornerRadius: height / 2 - 1).fill()
            var x: CGFloat = 7
            if let icon {
                icon.draw(in: CGRect(x: x, y: (height - 14) / 2, width: 14, height: 14))
                x += 18
            }
            label.draw(at: CGPoint(x: x, y: (height - label.size().height) / 2))
        }
        let attachment = NSTextAttachment(image: image)
        attachment.bounds = CGRect(x: 0, y: font.descender, width: size.width, height: size.height)
        let token = NSMutableAttributedString(attachment: attachment)
        token.addAttributes(plain, range: NSRange(location: 0, length: token.length))
        token.addAttribute(tagName, value: tag.name, range: NSRange(location: 0, length: token.length))
        return token
    }
}
