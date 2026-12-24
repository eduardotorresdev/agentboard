import AppKit
import ChatMarkup
import ComposerKit
import Orchestration
import PDFKit
import SwiftUI

/// An agent a chat message can name: its name and its program's mark.
struct ChatTag: Hashable {
    let name: String
    let provider: String
}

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
    /// The user asked to clear the conversation, and the confirmation is open.
    @State private var clearing = false
    /// The user asked to compact the agents, and the confirmation is open; why it couldn't be done.
    @State private var compacting = false
    @State private var compactNotice: String?
    /// The conversation is at its end, give or take what the composer grows at once.
    @State private var atEnd = true
    /// What the composer covers of the conversation.
    @State private var composerHeight: CGFloat = 0
    /// The agent's message the next one answers: it goes ahead of the text as a quote.
    @State private var replying: ChatMessage?
    /// The messages laid out: a long chat's newest, and older ones as the user scrolls up.
    @State private var window = ChatWindow()
    @State private var jumps = ChatJumps()
    /// Bumped to put the caret in the field.
    @State private var focus = 0

    var body: some View {
        let agents = chats.connectedAgents(of: id)
        VStack(spacing: 0) {
            if !agents.isEmpty {
                header(agents)
                // The conversation runs on behind the composer's glass. Not a safe area: the scroll
                // view takes a new one late, and following the composer's growth stopped a line short.
                conversation(agents).overlay(alignment: .bottom) {
                    composer(agents).onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
                }
            } else {
                Text(L("Connect agents to this card to talk to them here."))
                    .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Theme.surfaceDeep, in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .animation(.snappy, value: replying)
        .onChange(of: focus) { ComposerDrafts.focus(id) }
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
        let ids = messages.map(\.id)
        let typing = agents.contains { isTyping($0.id) }
        let group = agents.count > 1
        // The core holds the newest ones while the user has text typed in an agent's terminal.
        let holding = agents.filter { (chats.agentStore(of: id)?.heldMessages[$0.id] ?? 0) > 0 }.map(\.id)
        let heldIDs = Set(holding.flatMap { agent in
            messages.filter { $0.mine && $0.reached(agent) }.suffix(chats.agentStore(of: id)?.heldMessages[agent] ?? 0).map(\.id)
        })
        let held = messages.filter { heldIDs.contains($0.id) }.map(\.id)
        return GeometryReader { outer in ScrollViewReader { reader in
            let visible = outer.size.height - composerHeight
            ScrollView {
                // Not lazy: a LazyVStack measures rows as they scroll in and moves the content
                // when they differ from its guess, so a scroll down jumped up now and then. `window`
                // bounds what is laid out instead.
                VStack(spacing: 0) {
                    Color.clear.frame(height: 1)
                        .onGeometryChange(for: Bool.self) { $0.frame(in: .named(Bubble.viewport)).maxY >= 0 } action: { top in
                            guard top, let kept = window.reachedStart(of: ids) else { return }
                            // Once the older ones are laid out above it.
                            Task { jumps.placing(); reader.scrollTo(kept, anchor: .top) }
                        }
                    ForEach(Array(messages.enumerated()).suffix(from: window.start(in: ids)), id: \.element.id) { index, message in
                        let previous = index > 0 ? messages[index - 1] : nil
                        let next = index + 1 < messages.count ? messages[index + 1] : nil
                        if previous.map({ Calendar.current.isDate($0.time, inSameDayAs: message.time) }) != true {
                            DayChip(date: message.time).padding(.vertical, 8)
                        }
                        // In a group, the first of an agent's run says who wrote it.
                        let sender = group && !message.mine && (previous?.mine != false || previous?.agent != message.agent)
                            ? agents.first { $0.id == message.agent }?.name ?? L("Agent") : nil
                        Bubble(chats: chats, message: message, sender: sender, tail: next?.mine != message.mine || next?.agent != message.agent,
                               viewport: visible,
                               held: held.contains(message.id), reply: message.mine ? nil : { replying = message; focus += 1 },
                               openGallery: openGallery, tags: group ? agents.map { ChatTag(name: $0.name, provider: $0.providerID) } : [])
                            .swipeToReply(message.mine ? nil : { replying = message; focus += 1 })
                            .padding(.top, previous?.mine == message.mine && previous?.agent == message.agent ? 2 : 8)
                            .onGeometryChange(for: Bool.self) { $0.frame(in: .named(Bubble.viewport)).minY < -1 } action: { jumps.set(message.id, above: $0) }
                        if message.id == held.last { forceSend(to: holding) }
                    }
                    if typing { TypingBubble().padding(.top, 8) }
                    Color.clear.frame(height: 1).id("end")
                        .onGeometryChange(for: Bool.self) { $0.frame(in: .named(Bubble.viewport)).maxY <= visible + 1 } action: { end in
                            if end, window.reachedEnd(of: ids) { Task { reader.scrollTo("end", anchor: .bottom) } }
                        }
                        .onGeometryChange(for: Bool.self) { $0.frame(in: .named(Bubble.viewport)).maxY <= visible + 120 } action: { atEnd = $0 }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Bubble.viewport)) } action: { jumps.moved(above: -$0.minY, below: $0.maxY - visible) }
            }
            .contentMargins(.bottom, composerHeight)
            .coordinateSpace(name: Bubble.viewport)
            // Opens on the newest message and follows each new one, the user's own too.
            .defaultScrollAnchor(.bottom)
            // Never in `withAnimation`: AppKit's scroll animation can fail to end when the content changes
            // under it, and then holds the conversation where it was going, against every scroll.
            .onChange(of: messages.last?.id) { Task { reader.scrollTo("end", anchor: .bottom) } }
            // The composer grew or shrank: the newest message stays above it.
            // Once the messages are laid out: earlier, a chat that is opening stops short of its end.
            .onChange(of: visible) { if atEnd { Task { reader.scrollTo("end", anchor: .bottom) } } }
            .onChange(of: typing) { if typing, atEnd { Task { reader.scrollTo("end", anchor: .bottom) } } }
            .overlay(alignment: .bottom) {
                JumpButton(jumps: jumps) { target in
                    let shown = ids.suffix(from: window.start(in: ids))
                    if target == .latest { reader.scrollTo("end", anchor: .bottom) }
                    else if let previous = shown.last(where: jumps.above.contains) ?? shown.first { reader.scrollTo(previous, anchor: .top) }
                }
                .padding(.bottom, composerHeight)
            }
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

    private func target(_ agents: [AgentRecord], in store: AgentStore, worktree: String) -> ComposerTarget {
        var target = store.composerTarget(id, in: worktree, placeholder: agents.count > 1 ? L("Message everyone, or @ to name one") : L("Message")) {
            send($0, files: $1, now: $2, to: agents, in: worktree)
        }
        target.members = agents.map(\.id)
        target.working = agents.contains { store.workingAgents.contains($0.id) }
        if replying == nil, let message = ChatMessage.suggesting(chats.messages[id] ?? []) {
            // To the agent that asked alone; the others in a group didn't.
            target.suggestions = .init(id: message.id, texts: message.suggestions ?? []) { chats.send($0, from: id, replyingTo: message) }
        }
        return target
    }

    @ViewBuilder private func composer(_ agents: [AgentRecord]) -> some View {
        if let store = chats.agentStore(of: id), let record = chats.record(id) {
            let group = agents.count > 1
            let target = target(agents, in: store, worktree: record.worktree)
            Composer(target: target) { AttachButton(target: target) } header: {
                let tokens = ChatLength.tokens(in: (chats.messages[id] ?? []).lazy.map(\.text))
                if let quoted = replying {
                    replyBar(quoted, to: group ? agents.first(where: { $0.id == quoted.agent })?.name : nil)
                } else if tokens >= ChatLength.long {
                    longBar(tokens)
                }
            }
            .padding(10)
        }
    }

    /// A long chat, above the field: how much it holds, and a button to compact it.
    private func longBar(_ tokens: Int) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Long chat: about \(tokens / 1000)k tokens")).font(Theme.Font.caption).foregroundStyle(Theme.ink).lineLimit(1)
                if let compactNotice { Text(compactNotice).font(Theme.Font.caption).foregroundStyle(Theme.danger).lineLimit(2) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { compacting = true } label: {
                Text(L("Compact")).font(Theme.Font.label).foregroundStyle(Theme.onAccent)
                    .padding(.horizontal, 12).frame(height: 24)
                    .background(Theme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .help(L("The agents summarize their conversations, and this chat is cleared."))
        }
        .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 6)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .padding(.top, 5)
        .alert(L("Compact this chat?"), isPresented: $compacting) {
            Button(L("Compact"), role: .destructive) { compactNotice = chats.compact(id) }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("The agents summarize their conversations, and every message leaves this card. This can't be undone."))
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
                MarkdownBlocks(text: ChatQuote.split(quoted.text).body, mine: false, quote: true).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { replying = nil } label: {
                Image(systemName: "xmark").font(Theme.Font.label).foregroundStyle(Theme.ink)
                    .frame(width: 24, height: 24)
                    .background(Theme.surfaceDeep, in: Circle())
            }
            .buttonStyle(.plain)
            .help(L("Sends the next message without the quote, to everyone in the chat."))
            .accessibilityLabel(L("Cancel reply"))
        }
        .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, 6)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .padding(.top, 5)
    }

    /// Why it couldn't go, or nil. Agents of other worktrees it mentions (`@@`) are connected to those
    /// it is for, who can then reach them.
    private func send(_ draft: NSAttributedString, files: [String], now: Bool, to agents: [AgentRecord], in worktree: String) -> String? {
        let members = agents.map(\.id)
        let typed = BoardMention.serialize(draft, naming: members).trimmingCharacters(in: .whitespacesAndNewlines)
        let quoted = replying.map { ChatQuote.split($0.text).body }
        if let reason = chats.send(quoted.map { ChatQuote.compose(typed, quoting: $0) } ?? typed, files: files, from: id, replyingTo: replying, now: now) {
            return reason
        }
        if let store = chats.agentStore(of: id) {
            let named = BoardMention.mentions(in: draft).map(\.id).filter(members.contains)
            for target in store.remoteTargets(of: draft, in: worktree) {
                for agent in replying.map({ [$0.agent] }) ?? (named.isEmpty ? members : named) {
                    store.agentLinks?.link(agent, in: store, with: target.id, in: target.store)
                }
            }
        }
        replying = nil
        return nil
    }
}

/// What the conversation's scrolling offers. Apart from `ChatView`, whose body would lay every message
/// out again at each step of a scroll.
@MainActor @Observable private final class ChatJumps {
    private(set) var target: ChatJump.Target?
    /// Messages that start above what is visible.
    @ObservationIgnored private(set) var above: Set<UUID> = []
    @ObservationIgnored private var jump = ChatJump()
    @ObservationIgnored private var hiding: Task<Void, Never>?

    func set(_ message: UUID, above isAbove: Bool) {
        if isAbove { above.insert(message) } else { above.remove(message) }
    }

    func placing() { jump.placing() }

    func moved(above: CGFloat, below: CGFloat) {
        let scrolled = jump.moved(above: above, below: below)
        if target != jump.target { target = jump.target }
        guard scrolled else { return }
        hiding?.cancel()
        guard target != nil else { return }
        hiding = Task {
            guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            jump.hide()
            target = nil
        }
    }
}

/// Over the conversation's end while it scrolls, and two seconds more.
private struct JumpButton: View {
    let jumps: ChatJumps
    let jump: (ChatJump.Target) -> Void

    var body: some View {
        ZStack {
            if let target = jumps.target {
                let up = target == .previous
                Button { jump(target) } label: {
                    Label(up ? L("Previous message") : L("Latest message"), systemImage: up ? "arrow.up" : "arrow.down")
                        .font(Theme.Font.label).foregroundStyle(Theme.deep)
                        .padding(.horizontal, 12).frame(height: 28)
                        .background(Theme.accentTint, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            }
        }
        .animation(.snappy, value: jumps.target)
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
                    MarkdownBlocks(text: quote, mine: mine, tags: tags, quote: true).lineLimit(3)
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

/// A message's text, markdown and HTML alike, as `ChatMarkup` lays it out (the phone shows the same),
/// with the paths of files on this Mac as links.
struct MarkdownBlocks: View {
    let text: String
    let mine: Bool
    /// The group's agents: `@Name` shows as a tag, their mark and name, as the elements it mentions do.
    var tags: [ChatTag] = []
    /// The message a reply answers: small, muted and tight.
    var quote = false
    @Environment(\.displayScale) private var scale

    var body: some View {
        let style = ChatMarkup.Style(muted: mine ? Theme.onAccent : Theme.inkMuted, code: Theme.ink, codeFill: Theme.surface,
                                     tagFill: mine ? Theme.accentText.opacity(0.35) : Theme.accentSoft,
                                     size: quote ? Theme.Font.captionSize : Theme.Font.readingSize,
                                     codeSize: quote ? Theme.Font.captionSize : Theme.Font.bodySize, compact: quote)
        let (shown, mentions) = BoardMention.shown(text)
        ChatMarkup.tagged(Self.linkingFiles(ChatMarkup.attributed(shown, style: style)), names: tags.map(\.name) + mentions.map(\.name), style: style) { name in
            let icon = tags.first { $0.name == name }.map { CardFrame.agentIcon(provider: $0.provider) }
                ?? mentions.first { $0.name == name }.map { PickerItem.mention($0).cardIcon }
            return icon?.image(size: 13, scale: scale).map { Image(decorative: $0, scale: scale) }
        }
        .font(.system(size: style.size))
        .foregroundStyle(mine ? Theme.onAccent : quote ? Theme.inkMuted : Theme.ink)
        .tint(mine ? Theme.onAccent : Theme.accentText)
        .lineSpacing(2)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// `text` with the paths of files on this Mac as links: they open in their default app.
    static func linkingFiles(_ text: AttributedString) -> AttributedString {
        var result = text
        for file in localFiles(in: String(text.characters)) {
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
