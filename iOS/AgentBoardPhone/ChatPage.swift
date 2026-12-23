import ChatMarkup
import PhotosUI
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

    /// Whether it went to `agent`: the user's to it, or another agent's naming it.
    func reached(_ agent: UUID) -> Bool { to?.contains(agent) ?? (mine && self.agent == agent) }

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
    var tags: [ChatTag] = []
    /// The message a reply answers: small and tight.
    var quote = false

    var body: some View {
        let style = ChatMarkup.Style(muted: mine ? Theme.onAccent : Theme.inkMuted, code: Theme.ink, codeFill: Theme.surface,
                                     tagFill: mine ? Theme.accentText.opacity(0.35) : Theme.accentSoft,
                                     size: quote ? Theme.Font.captionSize : Theme.Font.bodySize,
                                     codeSize: quote ? Theme.Font.captionSize : Theme.Font.labelSize, compact: quote)
        ChatMarkup.tagged(ChatMarkup.attributed(text, style: style), names: tags.map(\.name), style: style) { name in
            tags.first { $0.name == name }?.icon.map { Image(uiImage: $0) }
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
    @State private var draft = ""
    /// What follows the `@` being typed in the field.
    @State private var query: String?
    /// A suggestion tapped: the field makes it a tag.
    @State private var pick: String?
    @State private var replying: ChatMessage?
    /// The messages laid out: a long chat's newest, and older ones as the user scrolls up.
    @State private var window = ChatWindow()
    /// The user asked to compact the agents, and the confirmation is open.
    @State private var compacting = false
    @State private var attachments: [PendingAttachment] = []
    @State private var photo: PhotosPickerItem?
    @State private var choosing: Choice?
    @State private var sending = false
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
    private var tags: [ChatTag] { group ? agents.map { ChatTag(name: $0.name, providerID: $0.providerID) } : [] }

    var body: some View {
        VStack(spacing: 0) {
            if agents.isEmpty {
                Spacer()
                Text("Connect agents to this card to talk to them here.")
                    .font(Theme.Font.body).foregroundStyle(Theme.inkMuted).multilineTextAlignment(.center).padding(24)
                Spacer()
            } else {
                conversation
                composer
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
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(shown.enumerated()).suffix(from: window.start(in: ids)), id: \.element.id) { index, message in
                        let previous = index > 0 ? shown[index - 1] : nil
                        // In a group, the first of an agent's run says who wrote it.
                        let sender = group && !message.mine && (previous?.mine != false || previous?.agent != message.agent)
                            ? agents.first { $0.id == message.agent }?.name ?? "Agent" : nil
                        bubble(message, sender: sender, held: held.contains(message.id), forcing: message.id == lastHeld ? holding : [])
                    }
                    Color.clear.frame(height: 1).id(Self.bottom)
                }
                .padding(16)
            }
            // Opens on the newest message and follows each new one, the user's own too.
            .defaultScrollAnchor(.bottom)
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top <= 0 } action: { _, top in
                guard top, let kept = window.reachedStart(of: ids) else { return }
                // Once the older ones are laid out above it.
                Task { proxy.scrollTo(kept, anchor: .top) }
            }
            .onScrollGeometryChange(for: Bool.self) {
                $0.contentOffset.y + $0.containerSize.height - $0.contentInsets.bottom >= $0.contentSize.height - 1
            } action: { _, end in
                if end, window.reachedEnd(of: ids) { Task { proxy.scrollTo(Self.bottom, anchor: .bottom) } }
            }
            .onChange(of: shown.last?.id) { withAnimation(.smooth) { proxy.scrollTo(Self.bottom, anchor: .bottom) } }
        }
    }

    private static let bottom = "bottom"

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
        VStack(alignment: .leading, spacing: 6) {
            if let quoted = replying {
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
            let tokens = ChatLength.tokens(in: link.chatMessages.lazy.filter { $0.chat == element.id }.map(\.text))
            if replying == nil, tokens >= ChatLength.long { longBar(tokens) }
            if !attachments.isEmpty { chips }
            if group, let query {
                let names = ChatMention.matches(query, in: agents.map(\.name))
                if !names.isEmpty { mentions(names) }
            }
            if let notice = link.composerNotices[element.id] { Text(notice).font(Theme.Font.caption).foregroundStyle(Theme.danger) }
            HStack(alignment: .bottom, spacing: 8) {
                attachMenu
                ChatField(text: $draft, query: $query,
                          placeholder: group ? String(localized: "Message everyone, or @ to name one") : String(localized: "Message \(agents.first?.name ?? "")"),
                          tags: tags, pick: $pick)
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
                let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty || sending
                // While an agent it reaches works, Send now joins Send: it interrupts; Send waits for its turn.
                if !empty && agents.contains(where: { link.workingAgents.contains($0.id) }) {
                    Button { send(now: true) } label: {
                        Text("Send now").font(Theme.Font.label).foregroundStyle(Theme.ink).lineLimit(1)
                            .padding(.horizontal, 14).frame(height: 44)
                            .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("An agent is working. Interrupts it so it reads this now.")
                    .transition(.opacity)
                }
                Button { send() } label: {
                    Image(systemName: "arrow.up").font(Theme.Font.label).foregroundStyle(empty ? Theme.ink : Theme.onAccent)
                        .frame(width: 44, height: 44)
                        .background(empty ? Theme.surfaceDeep : Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(empty)
                .accessibilityLabel("Send")
            }
        }
        .padding(12)
        // Down behind the keyboard, so its rounded top corners show no gap.
        .background(Theme.surface.ignoresSafeArea(edges: .bottom))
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

    private enum Choice: Identifiable { case file, photo, camera; var id: Self { self } }

    private var attachMenu: some View {
        Menu {
            Button { add(PendingAttachment.pasted()) } label: { Label("Paste", systemImage: "doc.on.clipboard") }
            Button { choosing = .file } label: { Label("File", systemImage: "doc") }
            Button { choosing = .photo } label: { Label("Photo", systemImage: "photo") }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button { choosing = .camera } label: { Label("Camera", systemImage: "camera") }
            }
        } label: {
            Image(systemName: "paperclip").font(Theme.Font.label).foregroundStyle(Theme.ink)
                .frame(width: 44, height: 44)
                .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        }
        .accessibilityLabel("Attach")
        .fileImporter(isPresented: Binding { choosing == .file } set: { if !$0 { choosing = nil } }, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            let urls = (try? result.get()) ?? []
            add(urls.compactMap { url in
                let opened = url.startAccessingSecurityScopedResource()
                defer { if opened { url.stopAccessingSecurityScopedResource() } }
                return (try? Data(contentsOf: url)).map { PendingAttachment(name: url.lastPathComponent, data: $0) }
            })
        }
        .photosPicker(isPresented: Binding { choosing == .photo } set: { if !$0 { choosing = nil } }, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task {
                let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                if let data = try? await item.loadTransferable(type: Data.self) { add([PendingAttachment(name: "picture.\(ext)", data: data)]) }
                photo = nil
            }
        }
        .fullScreenCover(item: $gallery) { ImageMarksPage(link: link, item: $0) }
        .fullScreenCover(isPresented: Binding { choosing == .camera } set: { if !$0 { choosing = nil } }) {
            CameraPicker { image in
                if let data = image.jpegData(compressionQuality: 0.85) { add([PendingAttachment(name: "photo.jpg", data: data)]) }
            }
            .ignoresSafeArea()
        }
    }

    /// The group's agents that fit the `@` being typed: one tapped completes its name.
    private func mentions(_ names: [String]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(names, id: \.self) { name in
                    Button { pick = name } label: {
                        Text("@" + name).font(Theme.Font.label).foregroundStyle(Theme.ink).lineLimit(1)
                            .padding(.horizontal, 12).frame(minHeight: 36)
                            .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(attachments) { item in
                    HStack(spacing: 6) {
                        Image(systemName: "doc").font(Theme.Font.caption)
                        Text(item.name).font(Theme.Font.caption).lineLimit(1)
                        Button { withAnimation(.snappy) { attachments.removeAll { $0.id == item.id } } } label: {
                            Image(systemName: "xmark").font(Theme.Font.caption)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(item.name)")
                    }
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 10).frame(minHeight: 32)
                    .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                }
            }
        }
    }

    private func add(_ items: [PendingAttachment]) {
        let fits = items.filter { $0.data.count <= PendingAttachment.limit }
        if fits.count < items.count { link.composerNotices[element.id] = "Files over 16 MB were left out." }
        withAnimation(.snappy) { attachments += fits }
    }

    private func send(now: Bool = false) {
        guard let agent = agents.first else { return }
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty || !attachments.isEmpty, !sending else { return }
        link.composerNotices[element.id] = nil
        let quoted = replying.map { ChatQuote.split($0.text).body }
        // A reply goes to the agent that wrote the message alone, not to the whole group.
        let answered = replying.flatMap { $0.mine ? nil : $0 }
        let files = attachments
        sending = true
        Task {
            defer { sending = false }
            // The files go to the host first; their paths reach the agent in the message.
            var paths: [String] = []
            for file in files {
                do { paths.append(try await link.uploadAttachment(file.data, named: file.name)) } catch {
                    link.composerNotices[element.id] = "Couldn't attach \(file.name): \(error.localizedDescription)"
                    return
                }
            }
            // The core keeps it and sends it back to every board, this one too.
            link.send(BoardSay.sendChat(element.id, to: answered?.agent ?? agent.id, quoted.map { ChatQuote.compose(typed, quoting: $0) } ?? typed,
                                        files: paths, replyTo: answered?.id, now: now))
            draft = ""
            attachments = []
            replying = nil
        }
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
            Image(systemName: Self.symbol(for: type)).font(Theme.Font.heading).foregroundStyle(Theme.accentText)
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

    private static func symbol(for type: UTType?) -> String {
        guard let type else { return "doc" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .sourceCode) || type.conforms(to: .text) { return "doc.text" }
        return "doc"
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
