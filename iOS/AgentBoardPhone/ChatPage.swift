import ChatMarkup
import ComposerKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// One message of a chat card, as the core keeps it (`ChatMessage`, Sources/Orchestration/Chat.swift).
/// `agent` wrote it; for the user's, the first agent it reached.
/// An agent writing an answer in a chat, as the core tells (the Mac's `ChatTyping`).
struct ChatTyping: Codable, Hashable {
    let chat: UUID
    let agent: UUID
}

struct ChatMessage: Codable, Hashable, Identifiable {
    let id: UUID
    let chat: UUID
    let agent: UUID
    let mine: Bool
    let text: String
    let time: Date
    /// Files sent with it, as paths on the host.
    var files: [String]? = nil
    /// The agents it reached; nil in messages from before groups.
    var to: [UUID]? = nil
    /// Short answers its agent offers the user, one tap each.
    var suggestions: [String]? = nil

    /// Whether it went to `agent`: the user's to it, or another agent's naming it.
    func reached(_ agent: UUID) -> Bool { to?.contains(agent) ?? (mine && self.agent == agent) }

    /// The newest message of a chat (`messages`) with answers to offer; none once the user wrote after it.
    static func suggesting(_ messages: [ChatMessage]) -> ChatMessage? {
        messages.reversed().prefix { !$0.mine }.first { $0.suggestions?.isEmpty == false }
    }

    /// Whether the agent hasn't answered the last message that reached it in this chat yet.
    static func waiting(_ messages: [ChatMessage], chat: UUID, agent: UUID) -> Bool {
        messages.last { $0.chat == chat && ($0.reached(agent) || (!$0.mine && $0.agent == agent)) }?.reached(agent) == true
    }
}

/// A message's text, markdown and HTML alike, as `ChatMarkup` lays it out (the Mac shows the same),
/// each agent it names as a tag. Its own view, so typing in the field doesn't lay every message out again.
private struct ChatText: View {
    let text: String
    let mine: Bool
    /// The group's agents: `@Name` shows as a tag, their mark and name.
    var tags: [BoardMention] = []
    /// The message a reply answers: small and tight.
    var quote = false

    var body: some View {
        let style = ChatMarkup.Style(muted: mine ? Theme.onAccent : Theme.inkMuted, code: Theme.ink, codeFill: Theme.surface,
                                     tagFill: mine ? Theme.accentText.opacity(0.35) : Theme.accentSoft,
                                     size: quote ? Theme.Font.captionSize : Theme.Font.bodySize,
                                     codeSize: quote ? Theme.Font.captionSize : Theme.Font.labelSize, compact: quote)
        let (shown, mentions) = BoardMention.shown(text)
        let named = tags + mentions
        ChatMarkup.tagged(ChatMarkup.attributed(shown, style: style), names: named.map(\.name), style: style) { name in
            named.first { $0.name == name }.flatMap { PickerItem.mention($0).icon(size: 14) }.map { Image(decorative: $0, scale: 3) }
        }
        .font(.system(size: style.size))
        .foregroundStyle(mine ? Theme.onAccent : Theme.ink)
        .tint(mine ? Theme.onAccent : Theme.accentText)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A chat card, full screen: the agents a line joins to the card, the conversation, and a field
/// to write. Agents answer with `chat_send`. With more than one agent it is a group: a message goes
/// to all of them, or to those it names with `@`, and they name each other the same way.
struct ChatPage: View {
    let link: HostLink
    let element: Element
    @State private var replying: ChatMessage?
    /// The messages laid out: a long chat's newest, and older ones as the user scrolls up.
    @State private var window = ChatWindow()
    /// The user asked to compact the agents, and the confirmation is open.
    @State private var compacting = false
    /// The composer's height: the conversation ends above it.
    @State private var composerHeight: CGFloat = 0
    @State private var swipe: (id: UUID, x: CGFloat)?
    /// A message's file the system shows full screen (Quick Look), to read, share or open elsewhere.
    @State private var opened: URL?
    /// A message's HTML page open full screen, live.
    @State private var page: URL?
    /// A message's pictures opened large, to zoom, move and mark.
    @State private var gallery: Media?

    private var agents: [Card] {
        let peers = Set(link.lines.compactMap { $0.a == element.id ? $0.b : $0.b == element.id ? $0.a : nil })
        return link.cards.filter { peers.contains($0.id) && $0.runner == nil }
    }

    private var group: Bool { agents.count > 1 }

    /// The group's agents: `@Name` in a message or the field shows as their tag.
    private var tags: [BoardMention] { group ? agents.map { BoardMention(name: $0.name, type: "agent", id: $0.id, provider: $0.providerID) } : [] }

    var body: some View {
        VStack(spacing: 0) {
            if agents.isEmpty {
                Spacer()
                Text("Connect agents to this card to talk to them here.")
                    .font(Theme.Font.body).foregroundStyle(Theme.inkMuted).multilineTextAlignment(.center).padding(24)
                Spacer()
            } else {
                // The conversation runs on behind the composer's glass.
                conversation.overlay(alignment: .bottom) {
                    composer.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
                }
            }
        }
        .background(Theme.canvas)
        .navigationBarTitleDisplayMode(.inline)
        // Who the conversation is with sits in the back button's row, in place of a title.
        .toolbar { if !agents.isEmpty { ToolbarItem(placement: .principal) { title } } }
        .animation(.smooth, value: link.chatMessages)
        .animation(.snappy, value: replying)
        .quickLookPreview($opened)
        .navigationDestination(item: $page) { url in
            ChatWebPage(url: url).ignoresSafeArea(edges: .bottom).background(Theme.canvas)
                .navigationTitle(url.lastPathComponent).navigationBarTitleDisplayMode(.inline)
        }
    }

    private var title: some View {
        // The core says who writes an answer; an older core: whoever hasn't answered yet.
        let typing = agents.filter { agent in
            (link.chatTyping.map { $0.contains(ChatTyping(chat: element.id, agent: agent.id)) }
                ?? ChatMessage.waiting(link.chatMessages, chat: element.id, agent: agent.id)) && (link.heldMessages[agent.id] ?? 0) == 0
        }
        return VStack(spacing: 1) {
            HStack(spacing: 6) {
                ForEach(agents.prefix(4)) { AgentIcon(providerID: $0.providerID).frame(width: 14, height: 14) }
                Text(group ? element.name : agents[0].name).font(Theme.Font.label).foregroundStyle(Theme.ink).lineLimit(1)
            }
            if !typing.isEmpty {
                Text(group ? "\(typing.map(\.name).joined(separator: ", ")) typing…" : "typing…")
                    .font(Theme.Font.caption).foregroundStyle(Theme.accentText).lineLimit(1)
            } else if group {
                Text(agents.map(\.name).joined(separator: ", ")).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).lineLimit(1)
            }
        }
    }

    private var conversation: some View {
        let shown = link.chatMessages.filter { $0.chat == element.id }
        let ids = shown.map(\.id)
        // The core holds the newest ones while the user types in an agent's terminal.
        let holding = agents.filter { (link.heldMessages[$0.id] ?? 0) > 0 }.map(\.id)
        let held = Set(holding.flatMap { agent in shown.filter { $0.mine && $0.reached(agent) }.suffix(link.heldMessages[agent] ?? 0).map(\.id) })
        let lastHeld = shown.last { held.contains($0.id) }?.id
        return ScrollViewReader { proxy in
            ScrollView {
                // Not lazy: a LazyVStack under a bottom anchor drew nothing on every other resize
                // of the scroll view (the composer growing a line), its visible range computed
                // against the old height. `window` bounds what is laid out instead.
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(shown.enumerated()).suffix(from: window.start(in: ids)), id: \.element.id) { index, message in
                            let previous = index > 0 ? shown[index - 1] : nil
                            // In a group, the first of an agent's run says who wrote it.
                            let sender = group && !message.mine && (previous?.mine != false || previous?.agent != message.agent)
                                ? agents.first { $0.id == message.agent }?.name ?? "Agent" : nil
                            bubble(message, sender: sender, held: held.contains(message.id), forcing: message.id == lastHeld ? holding : [])
                        }
                    }
                    .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 8)
                    Color.clear.frame(height: 1).id(Self.bottom)
                }
            }
            .contentMargins(.bottom, composerHeight)
            // Opens on the newest message and follows each new one, the user's own too.
            .defaultScrollAnchor(.bottom)
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top <= 0 } action: { _, top in
                guard top, let kept = window.reachedStart(of: ids) else { return }
                // Once the older ones are laid out above it.
                Task { proxy.scrollTo(kept, anchor: .top) }
            }
            .onScrollGeometryChange(for: Bottom.self) {
                let room = $0.containerSize.height - $0.contentInsets.bottom
                return Bottom(room: room, below: $0.contentSize.height - $0.contentOffset.y - room)
            } action: { old, new in
                // The composer or the keyboard took room, or gave it back: the newest message stays above them.
                let moved = old.room != new.room && min(old.below, new.below) < 120
                if moved || (new.below <= 1 && old.below > 1 && window.reachedEnd(of: ids)) { Task { proxy.scrollTo(Self.bottom, anchor: .bottom) } }
            }
            .onChange(of: shown.last?.id) { withAnimation(.smooth) { proxy.scrollTo(Self.bottom, anchor: .bottom) } }
        }
    }

    private static let bottom = "bottom"

    /// The height the conversation shows in, above the composer, and how much of it is further down.
    private struct Bottom: Equatable {
        let room: CGFloat
        let below: CGFloat
    }

    /// `forcing`: under the last held message, the agents whose held messages Force send delivers.
    private func bubble(_ message: ChatMessage, sender: String?, held: Bool, forcing: [UUID]) -> some View {
        let parts = ChatQuote.split(message.text)
        return VStack(alignment: .trailing, spacing: 6) { HStack {
            if message.mine { Spacer(minLength: 48) }
            VStack(alignment: .trailing, spacing: 4) {
                if let sender {
                    Text(sender).font(Theme.Font.label).foregroundStyle(Theme.accentText).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let quote = parts.quote {
                    ChatText(text: quote, mine: message.mine, tags: tags, quote: true).lineLimit(3)
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(Theme.surface.opacity(message.mine ? 0.35 : 1), in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                }
                let files = Array((message.files ?? []).enumerated())
                let pictures = files.filter { ChatPictures.isPicture($0.element) }.map { (index: $0.offset, path: $0.element) }
                if !pictures.isEmpty {
                    ChatPictures(link: link, message: message, pictures: pictures) { urls in
                        let name = message.mine ? String(localized: "Your pictures") : link.cards.first { $0.id == message.agent }?.name ?? String(localized: "Agent")
                        gallery = link.chatGallery(urls, of: message, named: name, in: element.worktree)
                    }
                }
                ForEach(files.filter { !ChatPictures.isPicture($0.element) }, id: \.offset) { index, path in
                    ChatFile(link: link, path: path, copy: ChatFile.copy(of: message, index: index, path: path)) { url in
                        if ChatFile.isPage(path) { page = url } else { opened = url }
                    }
                }
                if !parts.body.isEmpty { ChatText(text: parts.body, mine: message.mine, tags: tags) }
                HStack(spacing: 4) {
                    if held { Image(systemName: "clock").accessibilityLabel("Sending") }
                    Text(message.time, format: .dateTime.hour().minute())
                }
                .font(Theme.Font.caption).foregroundStyle(message.mine ? Theme.onAccent : Theme.inkMuted)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(message.mine ? Theme.accent : Theme.surfaceDeep,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
            .fixedSize(horizontal: false, vertical: true)
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
            .contextMenu {
                Button { UIPasteboard.general.string = message.text } label: { Label("Copy", systemImage: "doc.on.doc") }
                if !message.mine { Button { replying = message } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") } }
            }
            if !message.mine { Spacer(minLength: 48) }
        }
        if !forcing.isEmpty {
            Button { for agent in forcing { link.send(BoardSay.deliverHeld(agent)) } } label: {
                Text("Force send").font(Theme.Font.label).foregroundStyle(Theme.onAccent)
                    .padding(.horizontal, 12).frame(minHeight: 32)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        }
        .offset(x: swipe?.id == message.id ? swipe!.x : 0)
        .simultaneousGesture(DragGesture(minimumDistance: 20)
            .onChanged { drag in
                guard !message.mine, drag.translation.width > abs(drag.translation.height) else { return }
                swipe = (message.id, min(drag.translation.width, 80))
            }
            .onEnded { drag in
                if !message.mine && drag.translation.width > 60 && drag.translation.width > abs(drag.translation.height) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    replying = message
                }
                withAnimation(.snappy) { swipe = nil }
            })
    }

    private var composer: some View {
        Composer(target: target) { AttachMenu(link: link, id: element.id) } header: {
            let tokens = ChatLength.tokens(in: link.chatMessages.lazy.filter { $0.chat == element.id }.map(\.text))
            if let quoted = replying { replyBar(quoted) } else if tokens >= ChatLength.long { longBar(tokens) }
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
    }

    private var target: ComposerTarget {
        var target = link.composerTarget(element.id, in: element.worktree,
                                         placeholder: group ? String(localized: "Message everyone, or @ to name one") : String(localized: "Message \(agents.first?.name ?? "")"),
                                         send: { send($0, files: $1, now: $2) })
        target.members = agents.map(\.id)
        target.working = agents.contains { link.workingAgents.contains($0.id) }
        if replying == nil, let message = ChatMessage.suggesting(link.chatMessages.filter { $0.chat == element.id }) {
            // To the agent that asked alone; the others in a group didn't.
            target.suggestions = .init(id: message.id, texts: message.suggestions ?? []) {
                link.send(BoardSay.sendChat(element.id, to: message.agent, $0, replyTo: message.id))
                return nil
            }
        }
        return target
    }

    /// The message being answered, above the field, with a button to drop it.
    private func replyBar(_ quoted: ChatMessage) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                // In a group the reply goes to its author alone.
                if group, let name = agents.first(where: { $0.id == quoted.agent })?.name {
                    Text("To \(name) only").font(Theme.Font.caption.weight(.semibold)).foregroundStyle(Theme.accentText).lineLimit(1)
                }
                ChatText(text: ChatQuote.split(quoted.text).body, mine: false, quote: true).foregroundStyle(Theme.inkMuted).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { withAnimation(.snappy) { replying = nil } } label: {
                Image(systemName: "xmark").font(Theme.Font.label).foregroundStyle(Theme.ink)
                    .frame(width: 32, height: 32)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel reply")
        }
        .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 6)
        .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
    }

    /// A long chat, above the field: how much it holds, and a button to compact it.
    private func longBar(_ tokens: Int) -> some View {
        HStack(spacing: 8) {
            Text("Long chat: about \(tokens / 1000)k tokens").font(Theme.Font.caption).foregroundStyle(Theme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { compacting = true } label: {
                Text("Compact").font(Theme.Font.label).foregroundStyle(Theme.onAccent)
                    .padding(.horizontal, 12).frame(minHeight: 32)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 6)
        .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
        .alert("Compact this chat?", isPresented: $compacting) {
            Button("Compact", role: .destructive) { compact() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The agents summarize their conversations, and every message leaves this card. This can't be undone.")
        }
    }

    /// Has every agent summarize its own conversation, and clears the chat; neither when one can't take it now.
    private func compact() {
        if let busy = agents.first(where: { link.status(of: $0) != .running }) {
            link.composerNotices[element.id] = "\(busy.name): \(link.status(of: busy).label)"
            return
        }
        link.composerNotices[element.id] = nil
        for agent in agents { link.send(BoardSay.prompt(agent.id, "/compact")) }
        for agent in Set(link.chatMessages.filter { $0.chat == element.id }.map(\.agent)) { link.send(BoardSay.clearChat(element.id, agent: agent)) }
    }

    private func send(_ draft: NSAttributedString, files: [String], now: Bool) -> String? {
        guard let agent = agents.first else { return nil }
        let typed = BoardMention.serialize(draft, naming: agents.map(\.id)).trimmingCharacters(in: .whitespacesAndNewlines)
        let quoted = replying.map { ChatQuote.split($0.text).body }
        // A reply goes to the agent that wrote the message alone, not to the whole group.
        let answered = replying.flatMap { $0.mine ? nil : $0 }
        // The core keeps it and sends it back to every board, this one too.
        link.send(BoardSay.sendChat(element.id, to: answered?.agent ?? agent.id, quoted.map { ChatQuote.compose(typed, quoting: $0) } ?? typed,
                                    files: files, replyTo: answered?.id, now: now))
        replying = nil
        return nil
    }
}

/// A file in a chat message, as messaging apps show one: a picture as a preview, any other file
/// as a row with its icon, name, kind and size. A tap brings it from the host (once) and shows it
/// in Quick Look, where the share button opens it in another app. An HTML page shows live, as the
/// agent wrote it (`ChatWebPage`, the Mac's too), and a tap opens it full screen, to scroll and use.
struct ChatFile: View {
    let link: HostLink
    let path: String
    /// Where the phone keeps its copy.
    let copy: URL
    let open: (URL) -> Void
    @State private var picture: UIImage?
    @State private var loading = false
    @State private var missing = false
    @State private var size: Int?
    /// The page's copy on the phone, and how tall it lays out; the message shows it up to `pageLimit`.
    @State private var page: URL?
    @State private var pageHeight: CGFloat = 160
    private static let pageLimit: CGFloat = 360

    /// An HTML page: shown live in the message, and opened as a page rather than in Quick Look.
    static func isPage(_ path: String) -> Bool {
        UTType(filenameExtension: (path as NSString).pathExtension)?.conforms(to: .html) == true
    }

    /// The largest file brought from the host.
    static let limit = 256 * 1024 * 1024
    /// The most one `fs.read` answers with (the core's `READ_LIMIT`).
    private static let piece = 16 * 1024 * 1024

    static func copy(of message: ChatMessage, index: Int, path: String) -> URL {
        URL.cachesDirectory.appending(path: "chat-files/\(message.id.uuidString)/\(index)/\((path as NSString).lastPathComponent)")
    }

    private var name: String { (path as NSString).lastPathComponent }
    private var type: UTType? { UTType(filenameExtension: (path as NSString).pathExtension) }
    private var isPicture: Bool { type?.conforms(to: .image) == true }

    var body: some View {
        Button { Task { if let url = await fetch() { open(url) } } } label: {
            if let picture {
                Image(uiImage: picture).resizable().scaledToFill()
                    .frame(width: 220, height: min(220, 220 * picture.size.height / max(picture.size.width, 1)))
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            } else if let page {
                // Not for the finger: the conversation scrolls over it, and a tap opens it.
                VStack(spacing: 0) {
                    ChatWebPage(url: page, height: $pageHeight).frame(height: min(pageHeight, Self.pageLimit)).allowsHitTesting(false)
                    row
                }
                .frame(width: 240)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            } else {
                row
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .task(id: path) {
            if FileManager.default.fileExists(atPath: copy.path) { size = Self.size(of: copy) }
            // A picture or a page shows what it holds, so it comes at once; other files on a tap.
            guard isPicture || Self.isPage(path), let url = await fetch() else { return }
            if isPicture { picture = UIImage(contentsOfFile: url.path) } else { page = url }
        }
    }

    private var row: some View {
        HStack(spacing: 10) {
            Image(systemName: Attachment.symbol(for: name)).font(Theme.Font.heading).foregroundStyle(Theme.accentText)
                .frame(width: 36, height: 36)
                .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(Theme.Font.label).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle)
                Text(detail).font(Theme.Font.caption).foregroundStyle(missing ? Theme.danger : Theme.inkMuted).lineLimit(1)
            }
            Spacer(minLength: 0)
            if loading { ProgressView().tint(Theme.inkMuted) }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(width: 240, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }

    /// Kind and size, as "PDF · 1.2 MB".
    private var detail: String {
        if missing { return String(localized: "Unavailable") }
        let kind = (path as NSString).pathExtension.uppercased()
        let shown = size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
        return [kind.isEmpty ? nil : kind, shown].compactMap { $0 }.joined(separator: " · ")
    }

    private static func size(of url: URL) -> Int? { try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize }

    /// The phone's copy, read from the host in pieces the first time.
    private func fetch() async -> URL? {
        if FileManager.default.fileExists(atPath: copy.path) { return copy }
        guard !loading else { return nil }
        loading = true
        defer { loading = false }
        let url = await Self.bring(path, to: copy, link: link)
        missing = url == nil
        if let url { size = Self.size(of: url) }
        return url
    }

    /// `path` on the host as the phone's copy at `copy`, read in pieces the first time; nil when it can't come.
    static func bring(_ path: String, to copy: URL, link: HostLink) async -> URL? {
        if FileManager.default.fileExists(atPath: copy.path) { return copy }
        var data = Data()
        while data.count <= limit {
            guard let read = try? await link.ask("fs.read", ["path": path, "range": ["offset": data.count, "length": piece]]) else { return nil }
            let part = (read["data"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
            data += part
            if part.count < piece { break }
        }
        guard data.count <= limit else { return nil }
        try? FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? data.write(to: copy, options: .atomic)) != nil ? copy : nil
    }
}
