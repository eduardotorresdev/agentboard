import AppKit
import Orchestration
import PDFKit
import SwiftUI

/// A chat card's content, laid out like a messaging app: who you talk to on top, the
/// conversation as bubbles, and a field with an attach button below. Agents answer with
/// `chat_send`, so only what they mean for the user shows here. With more than one agent joined
/// it is a group: a message goes to all of them, or to those it names with `@`, and they name
/// each other the same way.
struct ChatView: View {
    let chats: ChatStore
    let id: UUID
    /// Opens a gallery in the lightbox over the window, by its image id.
    var openGallery: (UUID) -> Void = { _ in }
    @State private var draft = ""
    @State private var notice: String?
    /// The user asked to clear the conversation, and the confirmation is open.
    @State private var clearing = false
    /// The agent's message the next one answers: it goes ahead of the text as a quote.
    @State private var replying: ChatMessage?
    /// Files attached to the next message, as their paths on the agent's machine.
    @State private var attached: [String] = []
    /// Bumped to put the caret in the field.
    @State private var focus = 0
    /// What follows the `@` being typed in the field.
    @State private var query: String?
    /// A suggestion clicked: the field makes it a tag.
    @State private var pick: String?

    var body: some View {
        let agents = chats.connectedAgents(of: id)
        VStack(spacing: 0) {
            if let first = agents.first {
                header(agents)
                conversation(agents)
                composer(to: first.id, agents: agents)
            } else {
                Text(L("Connect agents to this card to talk to them here."))
                    .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Theme.surfaceDeep, in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .animation(.snappy, value: replying)
    }

    /// The core says the agent is writing an answer (an older core: it hasn't answered yet), and
    /// nothing of the user's waits behind its terminal.
    private func isTyping(_ agent: UUID) -> Bool {
        guard let store = chats.agentStore(of: id), store.heldMessages[agent] == nil else { return false }
        return store.chatTyping.map { $0.contains(ChatTyping(chat: id, agent: agent)) } ?? chats.waiting.contains([id, agent])
    }

    /// Who the conversation is with: the agent, or the group's name and its agents.
    private func header(_ agents: [AgentRecord]) -> some View {
        let typing = agents.filter { isTyping($0.id) }.map(\.name)
        let group = agents.count > 1
        return HStack(spacing: 8) {
            HStack(spacing: 4) { ForEach(agents.prefix(4)) { Avatar(provider: $0.providerID) } }
            VStack(alignment: .leading, spacing: 1) {
                Text(group ? chats.record(id)?.name ?? "" : agents[0].name).font(Theme.Font.heading).foregroundStyle(Theme.ink).lineLimit(1)
                if !typing.isEmpty {
                    Text(group ? L("\(typing.joined(separator: ", ")) typing…") : L("typing…"))
                        .font(Theme.Font.caption).foregroundStyle(Theme.accentText).lineLimit(1)
                } else if group {
                    Text(agents.map(\.name).joined(separator: ", ")).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Button { clearing = true } label: {
                Image(systemName: "trash").font(Theme.Font.label).foregroundStyle(Theme.ink)
                    .frame(width: 26, height: 26)
                    .background(Theme.surface, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled((chats.messages[id] ?? []).isEmpty)
            .help(L("Clears this conversation from the card. The agents keep their own."))
            .accessibilityLabel(L("Clear conversation"))
        }
        .padding(.horizontal, 12).frame(height: 46)
        .background(Theme.surfaceDeep)
        .alert(L("Clear this conversation?"), isPresented: $clearing) {
            Button(L("Clear"), role: .destructive) { chats.clear(id) }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("Every message leaves this card. This can't be undone."))
        }
    }

    private func conversation(_ agents: [AgentRecord]) -> some View {
        let messages = chats.messages[id] ?? []
        let typing = agents.contains { isTyping($0.id) }
        let group = agents.count > 1
        // The core holds the newest ones while the user has text typed in an agent's terminal.
        let holding = agents.filter { (chats.agentStore(of: id)?.heldMessages[$0.id] ?? 0) > 0 }.map(\.id)
        let heldIDs = Set(holding.flatMap { agent in
            messages.filter { $0.mine && $0.reached(agent) }.suffix(chats.agentStore(of: id)?.heldMessages[agent] ?? 0).map(\.id)
        })
        let held = messages.filter { heldIDs.contains($0.id) }.map(\.id)
        return GeometryReader { outer in ScrollViewReader { reader in
            ScrollView {
                // Not lazy: a LazyVStack measures rows as they scroll in and moves the content
                // when they differ from its guess, so a scroll down jumped up now and then.
                VStack(spacing: 0) {
                    ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                        let previous = index > 0 ? messages[index - 1] : nil
                        let next = index + 1 < messages.count ? messages[index + 1] : nil
                        if previous.map({ Calendar.current.isDate($0.time, inSameDayAs: message.time) }) != true {
                            DayChip(date: message.time).padding(.vertical, 8)
                        }
                        // In a group, the first of an agent's run says who wrote it.
                        let sender = group && !message.mine && (previous?.mine != false || previous?.agent != message.agent)
                            ? agents.first { $0.id == message.agent }?.name ?? L("Agent") : nil
                        Bubble(chats: chats, message: message, sender: sender, tail: next?.mine != message.mine || next?.agent != message.agent,
                               viewport: outer.size.height,
                               held: held.contains(message.id), reply: message.mine ? nil : { replying = message; focus += 1 },
                               openGallery: openGallery, tags: group ? agents.map { ChatTag(name: $0.name, provider: $0.providerID) } : [])
                            .padding(.top, previous?.mine == message.mine && previous?.agent == message.agent ? 2 : 8)
                        if message.id == held.last { forceSend(to: holding) }
                    }
                    if typing { TypingBubble().padding(.top, 8) }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            .coordinateSpace(name: Bubble.viewport)
            // Opens on the newest message and follows each new one, the user's own too.
            .defaultScrollAnchor(.bottom)
            .onChange(of: messages.last?.id) { withAnimation(.smooth) { reader.scrollTo("end", anchor: .bottom) } }
            .onChange(of: typing) { if typing { withAnimation(.smooth) { reader.scrollTo("end", anchor: .bottom) } } }
        } }
        .frame(maxHeight: .infinity)
    }

    /// Under the last held message: delivers what waits behind the agents' terminals now.
    private func forceSend(to agents: [UUID]) -> some View {
        Button { for agent in agents { chats.agentStore(of: id)?.send(.deliverHeld(agent)) } } label: {
            Text(L("Force send")).font(Theme.Font.label).foregroundStyle(Theme.onAccent)
                .padding(.horizontal, 12).frame(height: 26)
                .background(Theme.accent, in: Capsule())
        }
        .buttonStyle(.plain)
        .help(L("Messages wait while you have text typed in the agent's terminal. Sends them now; your typed text goes with the first one."))
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.top, 4)
    }

    /// `agent` carries the attachments' progress and notices: the group's first.
    private func composer(to agent: UUID, agents: [AgentRecord]) -> some View {
        let group = agents.count > 1
        let names = group ? query.map { ChatMention.matches($0, in: agents.map(\.name)) } ?? [] : []
        return VStack(alignment: .leading, spacing: 4) {
            if !names.isEmpty { mentions(names) }
            if let quoted = replying { replyBar(quoted, to: group ? agents.first(where: { $0.id == quoted.agent })?.name : nil) }
            if !attached.isEmpty { chips }
            if let notice = notice ?? chats.agentStore(of: id)?.composerNotices[agent] {
                Text(notice).font(Theme.Font.caption).foregroundStyle(Theme.danger).lineLimit(2)
            }
            HStack(alignment: .bottom, spacing: 6) {
                Button { attach(to: agent) } label: { Round(symbol: "paperclip", on: false) }
                    .buttonStyle(.plain)
                    .help(L("Attaches pictures, videos or other files to the message."))
                    .accessibilityLabel(L("Attach"))
                ChatField(text: $draft, query: $query, placeholder: group ? L("Message everyone, or @ to name one") : L("Message"),
                          tags: group ? agents.map { ChatTag(name: $0.name, provider: $0.providerID) } : [],
                          submit: send, paste: { add($0, for: agent) }, focus: focus, pick: $pick)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
                    .onChange(of: draft) { notice = nil }
                let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attached.isEmpty
                Button { send() } label: { Round(symbol: "arrow.up", on: !empty) }
                    .buttonStyle(.plain).disabled(empty)
                    .help(L("Sends the message to the agent (↩). Shift-Return breaks the line."))
                    .accessibilityLabel(L("Send"))
            }
        }
        .padding(10)
        .dropDestination(for: URL.self) { urls, _ in
            add(urls.map(ImageSource.file), for: agent)
            return true
        }
    }

    /// The group's agents that fit the `@` being typed: one picked completes its name.
    private func mentions(_ names: [String]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(names, id: \.self) { name in
                    Button {
                        pick = name
                        focus += 1
                    } label: {
                        Text("@" + name).font(Theme.Font.label).foregroundStyle(Theme.ink).lineLimit(1)
                            .padding(.horizontal, 10).frame(height: 26)
                            .background(Theme.surfaceDeep, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(L("Sends the message to this agent only."))
                }
            }
        }
    }

    /// The message being answered, above the field, with a button to drop it. `name`, in a group:
    /// its author, the only agent the reply goes to.
    private func replyBar(_ quoted: ChatMessage, to name: String?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrowshape.turn.up.left").font(Theme.Font.caption).foregroundStyle(Theme.accentText)
            VStack(alignment: .leading, spacing: 2) {
                if let name {
                    Text(L("To \(name) only")).font(Theme.Font.caption.weight(.semibold)).foregroundStyle(Theme.accentText).lineLimit(1)
                }
                Text(ChatQuote.split(quoted.text).body).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { replying = nil } label: {
                Image(systemName: "xmark").font(Theme.Font.label).foregroundStyle(Theme.ink)
                    .frame(width: 24, height: 24)
                    .background(Theme.surface, in: Circle())
            }
            .buttonStyle(.plain)
            .help(L("Sends the next message without the quote, to everyone in the chat."))
            .accessibilityLabel(L("Cancel reply"))
        }
        .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, 6)
        .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
    }

    /// The files going with the next message, each with a button to leave it out.
    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(attached, id: \.self) { path in
                    let name = (path as NSString).lastPathComponent
                    HStack(spacing: 6) {
                        Image(systemName: "doc").font(Theme.Font.caption)
                        Text(name).font(Theme.Font.caption).lineLimit(1)
                        Button { withAnimation(.snappy) { attached.removeAll { $0 == path } } } label: {
                            Image(systemName: "xmark").font(Theme.Font.caption)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L("Remove \(name)"))
                    }
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 10).frame(height: 26)
                    .background(Theme.surfaceDeep, in: Capsule())
                    .help(path)
                }
            }
        }
    }

    private func send() {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty || !attached.isEmpty else { return }
        let quoted = replying.map { ChatQuote.split($0.text).body }
        if let reason = chats.send(quoted.map { ChatQuote.compose(typed, quoting: $0) } ?? typed, files: attached, from: id, replyingTo: replying) {
            return notice = reason
        }
        draft = ""
        attached = []
        replying = nil
        focus += 1
    }

    private func attach(to agent: UUID) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        add(panel.urls.map(ImageSource.file), for: agent)
    }

    /// What Command-V attaches: copied files, else a picture when there is no text to paste.
    static func pasted(from pasteboard: NSPasteboard) -> [ImageSource]? {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return urls.map(ImageSource.file) }
        if pasteboard.string(forType: .string) != nil { return nil }
        return ImageSource.read(from: pasteboard).map { [$0] }
    }

    /// Files go in as their paths on the agent's machine, copied to its host first, shown as chips until sent.
    private func add(_ sources: [ImageSource], for agent: UUID) {
        guard let store = chats.agentStore(of: id), !sources.isEmpty else { return }
        Task {
            let paths = await store.attachmentPaths(sources, for: agent)
            withAnimation(.snappy) { attached += paths.filter { !attached.contains($0) } }
        }
    }
}

/// A round button face: filled with the accent when it can act.
private struct Round: View {
    let symbol: String
    let on: Bool

    var body: some View {
        Image(systemName: symbol).font(Theme.Font.label).foregroundStyle(on ? Theme.onAccent : Theme.ink)
            .frame(width: 34, height: 34)
            .background(on ? Theme.accent : Theme.surfaceDeep, in: Circle())
    }
}

/// The agent's program mark in a round well, as chat apps show a contact.
private struct Avatar: View {
    let provider: String
    @Environment(\.displayScale) private var scale

    var body: some View {
        Group {
            if let image = CardFrame.agentIcon(provider: provider).image(size: 16, scale: scale) {
                Image(decorative: image, scale: scale)
            }
        }
        .frame(width: 30, height: 30)
        .background(Theme.surface, in: Circle())
    }
}

/// A day's first message gets the day above it, in a small centered chip.
private struct DayChip: View {
    let date: Date

    var body: some View {
        Group {
            if Calendar.current.isDateInToday(date) { Text(L("Today")) }
            else if Calendar.current.isDateInYesterday(date) { Text(L("Yesterday")) }
            else { Text(date, format: .dateTime.day().month(.abbreviated)) }
        }
        .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
        .padding(.horizontal, 10).frame(height: 22)
        .background(Theme.surfaceDeep, in: Capsule())
        .frame(maxWidth: .infinity)
    }
}

/// Three dots pulsing in an agent bubble while it hasn't answered yet.
private struct TypingBubble: View {
    @State private var on = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3) { index in
                Circle().fill(Theme.inkMuted).frame(width: 6, height: 6)
                    .opacity(on ? 1 : 0.3)
                    .animation(.smooth(duration: 0.6).repeatForever().delay(Double(index) * 0.2), value: on)
            }
        }
        .padding(.horizontal, 14).frame(height: 32)
        .background(Theme.surfaceDeep, in: Capsule())
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { on = true }
    }
}

/// One message: the user's on the right in accent, the agent's on the left on the well; the
/// last of a run points at its side, and the time sits in its corner.
private struct Bubble: View {
    let chats: ChatStore
    let message: ChatMessage
    /// Who wrote it, shown on top in a group.
    let sender: String?
    let tail: Bool
    /// The conversation's visible height: the copy button keeps near its bottom.
    let viewport: CGFloat
    /// The core holds it behind text the user typed in the agent's terminal.
    let held: Bool
    /// Answers the message (the agent's only).
    let reply: (() -> Void)?
    let openGallery: (UUID) -> Void
    /// The group's agents, shown as tags where the message names them.
    let tags: [ChatTag]
    static let viewport = "chat-viewport"
    @State private var hover = false
    @State private var copied = false
    /// Pictures and PDFs the text names, found and loaded once: not in `body`, which runs at every key typed in the field.
    @State private var previews: [(path: String, image: NSImage)] = []

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message.text, forType: .string)
        withAnimation(.snappy) { copied = true }
    }

    var body: some View {
        let mine = message.mine
        let round = Theme.Radius.dialog, point = tail ? Theme.Radius.thumb / 2 : Theme.Radius.dialog
        let parts = ChatQuote.split(message.text)
        VStack(alignment: .trailing, spacing: 3) {
            VStack(alignment: .leading, spacing: 6) {
                if let sender { Text(sender).font(Theme.Font.label).foregroundStyle(Theme.accentText).lineLimit(1) }
                if let quote = parts.quote {
                    Text(quote).font(Theme.Font.caption).foregroundStyle(mine ? Theme.onAccent : Theme.inkMuted).lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(Theme.surface.opacity(mine ? 0.35 : 1), in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                }
                if !parts.body.isEmpty { MarkdownBlocks(text: parts.body, mine: mine, tags: tags) }
                let files = Array((message.files ?? []).enumerated())
                let pictures = files.filter { ChatFile.isPicture($0.element) }
                if !pictures.isEmpty {
                    ChatPictures(paths: pictures.map(\.element)) { index in
                        await chats.localFile(pictures[index].element, index: pictures[index].offset, of: message)
                    } open: { urls in
                        if let gallery = await chats.gallery(urls, of: message) { openGallery(gallery) }
                    }
                }
                ForEach(files.filter { !ChatFile.isPicture($0.element) }, id: \.offset) { index, path in
                    ChatFile(path: path) { await chats.localFile(path, index: index, of: message) }
                }
                ForEach(previews, id: \.path) { path, image in
                    Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 240, maxHeight: 180)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                        .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                        .help(path)
                }
            }
            HStack(spacing: 4) {
                if held { Image(systemName: "clock").accessibilityLabel(L("Sending")) }
                Text(message.time, format: .dateTime.hour().minute())
            }
            .font(Theme.Font.caption).foregroundStyle(mine ? Theme.onAccent : Theme.inkMuted)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(mine ? Theme.accent : Theme.surfaceDeep,
                    in: UnevenRoundedRectangle(topLeadingRadius: round, bottomLeadingRadius: mine ? round : point,
                                               bottomTrailingRadius: mine ? point : round, topTrailingRadius: round, style: .continuous))
        .contextMenu {
            Button(L("Copy")) { copy() }
            if let reply { Button(L("Reply")) { reply() } }
        }
        .frame(maxWidth: 460, alignment: mine ? .trailing : .leading)
        .padding(mine ? .leading : .trailing, mine ? 0 : 40)
        // The agent's message: a copy button beside it stays near the bottom of what is visible,
        // within the message, like a sticky footer.
        .overlay(alignment: .topTrailing) {
            if !mine, hover {
                GeometryReader { box in
                    let top = box.frame(in: .named(Self.viewport)).minY
                    VStack(spacing: 4) {
                        if let reply {
                            Button { reply() } label: {
                                Image(systemName: "arrowshape.turn.up.left").font(Theme.Font.label).foregroundStyle(Theme.ink)
                                    .frame(width: 28, height: 28)
                                    .background(Theme.surfaceDeep, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .help(L("Answers this message; it goes with yours as a quote."))
                            .accessibilityLabel(L("Reply"))
                        }
                        Button { copy() } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc").font(Theme.Font.label).foregroundStyle(Theme.ink)
                                .frame(width: 28, height: 28)
                                .background(Theme.surfaceDeep, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help(L("Copies the message."))
                        .accessibilityLabel(L("Copy"))
                    }
                    .position(x: box.size.width - 18, y: max(min(viewport - 38 - top, box.size.height - 30), 30))
                }
            }
        }
        .contentShape(Rectangle())
        .task(id: message.text) {
            let text = message.text
            let paths = await Task.detached { Self.previewPaths(in: text) }.value
            previews = paths.compactMap { path in Self.preview(of: path).map { (path, $0) } }
        }
        .onHover { inside in
            hover = inside
            if !inside { copied = false }
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        .padding(mine ? .leading : .trailing, mine ? 40 : 0)
        .environment(\.openURL, OpenURLAction { url in
            NSWorkspace.shared.open(url)
            return .handled
        })
    }

    /// Paths of pictures and PDFs the text names that exist on this Mac.
    // shortcut: files on another host show as their path only; fetch them over the host link to preview.
    nonisolated static func previewPaths(in text: String) -> [String] {
        var seen = Set<String>()
        return MarkdownBlocks.localFiles(in: text).map(\.path).filter { path in
            ["png", "jpg", "jpeg", "gif", "webp", "heic", "tif", "tiff", "pdf"].contains((path as NSString).pathExtension.lowercased())
                && seen.insert(path).inserted
        }
    }

    /// A picture as it is; a PDF as its first page.
    static func preview(of path: String) -> NSImage? {
        guard path.lowercased().hasSuffix(".pdf") else { return NSImage(contentsOfFile: path) }
        return PDFDocument(url: URL(fileURLWithPath: path))?.page(at: 0)?.thumbnail(of: CGSize(width: 480, height: 360), for: .mediaBox)
    }
}

/// Markdown laid out as blocks: headings, lists, quotes, code and paragraphs, with inline
/// emphasis, code and links (bare addresses too).
struct MarkdownBlocks: View {
    let text: String
    let mine: Bool
    /// The group's agents: `@Name` shows as a tag, their mark and name.
    var tags: [ChatTag] = []
    @Environment(\.displayScale) private var scale

    enum Block: Hashable {
        case heading(String), paragraph(String), bullet(String, marker: String, depth: Int = 0), quote(String), code(String)
        case table([[String]])
    }

    var body: some View {
        // One text for the whole message, so a selection runs across its blocks.
        Self.tagged(Self.attributed(text, mine: mine), tags: tags, mine: mine, scale: scale).font(Theme.Font.reading)
            .foregroundStyle(mine ? Theme.onAccent : Theme.ink)
            .tint(mine ? Theme.onAccent : Theme.accentText)
            .lineSpacing(2)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// `attributed` as one text, each agent it names as a tag: the agent's mark, then its name on a soft fill.
    static func tagged(_ attributed: AttributedString, tags: [ChatTag], mine: Bool, scale: CGFloat) -> Text {
        let plain = String(attributed.characters)
        let parts = ChatMention.segments(plain, names: tags.map(\.name))
        guard parts.contains(where: { $0.name != nil }) else { return Text(attributed) }
        var result = Text(verbatim: "")
        var offset = plain.startIndex
        for part in parts {
            let end = plain.index(offset, offsetBy: part.text.count)
            guard let lower = AttributedString.Index(offset, within: attributed),
                  let upper = AttributedString.Index(end, within: attributed) else { return Text(attributed) }
            offset = end
            guard let name = part.name, let tag = tags.first(where: { $0.name == name }) else {
                result = Text("\(result)\(AttributedString(attributed[lower..<upper]))")
                continue
            }
            if let icon = CardFrame.agentIcon(provider: tag.provider).image(size: 13, scale: scale) {
                result = Text("\(result)\(Image(decorative: icon, scale: scale)) ")
            }
            var label = AttributedString(tag.name)
            label.font = .system(size: Theme.Font.readingSize, weight: .semibold)
            label.backgroundColor = mine ? Theme.accentText.opacity(0.35) : Theme.accentSoft
            result = Text("\(result)\(label)")
        }
        return result
    }

    static func attributed(_ text: String, mine: Bool) -> AttributedString {
        var out = AttributedString()
        var last: Block?
        for block in blocks(text) {
            if let last {
                let listed = { (b: Block) in if case .bullet = b { true } else { false } }
                out += AttributedString(listed(last) && listed(block) ? "\n" : "\n\n")
            }
            var part: AttributedString
            switch block {
            case .heading(let line):
                part = inline(line)
                part.font = .system(size: Theme.Font.readingSize, weight: .bold)
            case .paragraph(let line):
                part = inline(line)
            case .bullet(let line, let marker, let depth):
                var mark = AttributedString(String(repeating: "    ", count: depth) + marker + " ")
                mark.foregroundColor = mine ? Theme.onAccent : Theme.inkMuted
                part = mark + inline(line)
            case .quote(let line):
                part = AttributedString("▎ ") + inline(line)
                part.foregroundColor = mine ? Theme.onAccent : Theme.inkMuted
            case .code(let code):
                part = AttributedString(code)
                part.font = .system(size: Theme.Font.bodySize, design: .monospaced)
                part.foregroundColor = Theme.ink
                part.backgroundColor = Theme.surface
            case .table(let rows):
                part = table(rows, mine: mine)
            }
            out += part
            last = block
        }
        return out
    }

    static func blocks(_ text: String) -> [Block] {
        var blocks: [Block] = [], paragraph: [String] = [], code: [String]?, rows: [[String]] = []
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            if !rows.isEmpty { blocks.append(.table(rows)) }
            paragraph = []; rows = []
        }
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if let open = code { blocks.append(.code(open.joined(separator: "\n"))); code = nil } else { flush(); code = [] }
                continue
            }
            if code != nil { code?.append(raw); continue }
            if line.isEmpty { flush(); continue }
            let depth = raw.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2
            if line.hasPrefix("|") {
                if !paragraph.isEmpty { flush() }
                let cells = line.trimmingCharacters(in: CharacterSet(charactersIn: "|")).components(separatedBy: "|")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                // The |---|:--:| row under the header only sets alignment.
                if !cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy("-:".contains) }) { rows.append(cells) }
                continue
            }
            if !rows.isEmpty { flush() }
            if line.count >= 3, let first = line.first, "-*_".contains(first), line.allSatisfy({ $0 == first || $0 == " " }) {
                flush()
                continue
            }
            if line.hasPrefix("#") {
                flush()
                blocks.append(.heading(String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)))
            } else if let rest = ["- ", "* ", "+ "].first(where: line.hasPrefix).map({ _ in String(line.dropFirst(2)) }) {
                flush()
                if rest.hasPrefix("[ ] ") { blocks.append(.bullet(String(rest.dropFirst(4)), marker: "☐", depth: depth)) }
                else if rest.lowercased().hasPrefix("[x] ") { blocks.append(.bullet(String(rest.dropFirst(4)), marker: "☑", depth: depth)) }
                else { blocks.append(.bullet(rest, marker: depth == 0 ? "•" : "◦", depth: depth)) }
            } else if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty,
                      line[line.index(after: dot)...].hasPrefix(" ") {
                flush()
                blocks.append(.bullet(String(line[line.index(dot, offsetBy: 2)...]), marker: String(line[...dot]), depth: depth))
            } else if line.hasPrefix(">") {
                flush()
                blocks.append(.quote(String(line.dropFirst()).trimmingCharacters(in: .whitespaces)))
            } else {
                paragraph.append(line)
            }
        }
        if let open = code { blocks.append(.code(open.joined(separator: "\n"))) }
        flush()
        return blocks
    }

    /// A table as monospaced columns padded to their widest cell, the header in bold.
    static func table(_ rows: [[String]], mine: Bool) -> AttributedString {
        let cells = rows.map { $0.map(inline) }
        let columns = cells.map(\.count).max() ?? 0
        let widths = (0..<columns).map { c in cells.map { $0.indices.contains(c) ? $0[c].characters.count : 0 }.max() ?? 0 }
        var out = AttributedString()
        for (r, row) in cells.enumerated() {
            if r > 0 { out += AttributedString("\n") }
            for c in 0..<columns {
                var cell = row.indices.contains(c) ? row[c] : AttributedString()
                cell += AttributedString(String(repeating: " ", count: widths[c] - cell.characters.count + (c < columns - 1 ? 3 : 0)))
                cell.font = .system(size: Theme.Font.bodySize, weight: r == 0 && rows.count > 1 ? .bold : .regular, design: .monospaced)
                out += cell
            }
        }
        return out
    }

    /// Inline markdown, with bare web addresses made links too.
    static func inline(_ text: String) -> AttributedString {
        var result = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
        for run in result.runs where run.inlinePresentationIntent?.contains(.code) == true {
            result[run.range].font = .system(size: Theme.Font.bodySize, design: .monospaced)
        }
        let plain = String(result.characters)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return result }
        for match in detector.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
            guard let url = match.url, let range = Range(match.range, in: plain),
                  let lower = AttributedString.Index(range.lowerBound, within: result),
                  let upper = AttributedString.Index(range.upperBound, within: result),
                  result[lower..<upper].link == nil else { continue }
            result[lower..<upper].link = url
        }
        // Paths of files on this Mac open in their default app.
        let current = String(result.characters)
        for file in localFiles(in: current) {
            guard let lower = AttributedString.Index(file.range.lowerBound, within: result),
                  let upper = AttributedString.Index(file.range.upperBound, within: result),
                  result[lower..<upper].link == nil else { continue }
            result[lower..<upper].link = URL(fileURLWithPath: file.path)
        }
        return result
    }

    /// Absolute paths in `text`, shell-escaped or not, of files that exist on this Mac.
    nonisolated static func localFiles(in text: String) -> [(range: Range<String.Index>, path: String)] {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![\w.])/(?:\\.|[^\s'"`()\[\]<>*])+"#) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            var path = String(text[range]).replacingOccurrences(of: #"\\(.)"#, with: "$1", options: .regularExpression)
            // A sentence's closing punctuation isn't part of the path.
            while let last = path.last, ".,:;!?".contains(last), !FileManager.default.fileExists(atPath: path) { path.removeLast() }
            var folder: ObjCBool = false
            guard path.count > 1, FileManager.default.fileExists(atPath: path, isDirectory: &folder), !folder.boolValue else { return nil }
            return (range, path)
        }
    }
}
