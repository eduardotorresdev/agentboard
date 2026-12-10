import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// One message of a chat card, as the core keeps it (`ChatMessage`, Sources/Orchestration/Chat.swift).
struct ChatMessage: Codable, Hashable, Identifiable {
    let id: UUID
    let chat: UUID
    let agent: UUID
    let mine: Bool
    let text: String
    let time: Date
}

/// A reply carries the message it answers as a markdown quote ahead of the text, so the agent
/// reads it too; the bubble shows it apart.
enum ChatQuote {
    static func compose(_ text: String, quoting quoted: String) -> String {
        let short = quoted.count > 300 ? String(quoted.prefix(300)) + "…" : quoted
        return short.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n") + "\n\n" + text
    }

    /// The leading quote, if any, and the rest.
    static func split(_ text: String) -> (quote: String?, body: String) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let quoted = lines.prefix { $0.hasPrefix(">") }
        guard !quoted.isEmpty, quoted.count < lines.count else { return (nil, text) }
        let quote = quoted.map { line in line.dropFirst().drop(while: { $0 == " " }) }.joined(separator: "\n")
        let body = lines.dropFirst(quoted.count).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (quote, body)
    }
}

/// A chat card, full screen: one tab per agent a line joins to the card, the conversation with
/// the selected one, and a field to write to it. The agent answers with `chat_send`.
struct ChatPage: View {
    let link: HostLink
    let element: Element
    @State private var selected: UUID?
    @State private var draft = ""
    @State private var replying: ChatMessage?
    @State private var attachments: [PendingAttachment] = []
    @State private var photo: PhotosPickerItem?
    @State private var choosing: Choice?
    @State private var sending = false
    @State private var swipe: (id: UUID, x: CGFloat)?

    private var agents: [Card] {
        let peers = Set(link.lines.compactMap { $0.a == element.id ? $0.b : $0.b == element.id ? $0.a : nil })
        return link.cards.filter { peers.contains($0.id) && $0.runner == nil }
    }

    private var current: Card? { agents.first { $0.id == selected } ?? agents.first }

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
        // The agents sit in the back button's row, in place of a title.
        .toolbar { if !agents.isEmpty { ToolbarItem(placement: .principal) { tabs } } }
        .animation(.smooth, value: link.chatMessages)
        .animation(.snappy, value: replying)
        .onChange(of: selected) { replying = nil }
    }

    private var tabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(agents) { agent in
                    let on = agent.id == current?.id
                    Button { withAnimation(.snappy) { selected = agent.id } } label: {
                        HStack(spacing: 6) {
                            AgentIcon(providerID: agent.providerID).frame(width: 14, height: 14)
                            Text(agent.name).font(Theme.Font.label).lineLimit(1)
                                .foregroundStyle(on ? Theme.onAccent : Theme.ink)
                        }
                        .padding(.horizontal, 12).frame(minHeight: 36)
                        .background(on ? Theme.accent : Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
    }

    private var conversation: some View {
        let shown = link.chatMessages.filter { $0.chat == element.id && $0.agent == current?.id }
        let waiting = shown.last?.mine == true
        // The core holds the newest ones while the user types in the agent's terminal.
        let held = Set(shown.filter(\.mine).suffix(current.flatMap { link.heldMessages[$0.id] } ?? 0).map(\.id))
        return ScrollViewReader { proxy in
            ScrollView {
                // Not lazy: a LazyVStack under a bottom anchor drew nothing on every other resize
                // of the scroll view (the composer growing a line), its visible range computed
                // against the old height.
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(shown) { message in bubble(message, held: held.contains(message.id)) }
                    if waiting && held.isEmpty {
                        Text("typing…").font(Theme.Font.caption).foregroundStyle(Theme.accentText).padding(.leading, 4)
                    }
                    Color.clear.frame(height: 1).id(Self.bottom)
                }
                .padding(16)
            }
            // Opens on the newest message and follows each new one, the user's own too.
            .defaultScrollAnchor(.bottom)
            .onChange(of: shown.last?.id) { withAnimation(.smooth) { proxy.scrollTo(Self.bottom, anchor: .bottom) } }
        }
    }

    private static let bottom = "bottom"

    private func bubble(_ message: ChatMessage, held: Bool) -> some View {
        let parts = ChatQuote.split(message.text)
        let ink = message.mine ? Theme.onAccent : Theme.ink
        return VStack(alignment: .trailing, spacing: 6) { HStack {
            if message.mine { Spacer(minLength: 48) }
            VStack(alignment: .trailing, spacing: 4) {
                if let quote = parts.quote {
                    Text(quote).font(Theme.Font.caption).foregroundStyle(ink).lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(Theme.surface.opacity(message.mine ? 0.35 : 1), in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                }
                Text(LocalizedStringKey(parts.body)).font(Theme.Font.body)
                    .foregroundStyle(ink)
                    .tint(message.mine ? Theme.onAccent : Theme.accentText)
                    .frame(maxWidth: .infinity, alignment: .leading)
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
        if held, let agent = current {
            Button { link.send(BoardSay.deliverHeld(agent.id)) } label: {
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
                    Text(ChatQuote.split(quoted.text).body).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).lineLimit(2)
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
            if !attachments.isEmpty { chips }
            if let notice = link.composerNotices[element.id] { Text(notice).font(Theme.Font.caption).foregroundStyle(Theme.danger) }
            HStack(alignment: .bottom, spacing: 8) {
                attachMenu
                TextField(current.map { "Message \($0.name)" } ?? "Message", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .textFieldStyle(.plain).font(Theme.Font.body).foregroundStyle(Theme.ink)
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
                let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty || sending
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
        .fullScreenCover(isPresented: Binding { choosing == .camera } set: { if !$0 { choosing = nil } }) {
            CameraPicker { image in
                if let data = image.jpegData(compressionQuality: 0.85) { add([PendingAttachment(name: "photo.jpg", data: data)]) }
            }
            .ignoresSafeArea()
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

    private func send() {
        guard let agent = current else { return }
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty || !attachments.isEmpty, !sending else { return }
        link.composerNotices[element.id] = nil
        let quoted = replying.map { ChatQuote.split($0.text).body }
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
            let text = (typed + " " + paths.map(ComposerDraft.typed).joined()).trimmingCharacters(in: .whitespacesAndNewlines)
            // The core keeps it and sends it back to every board, this one too.
            link.send(BoardSay.sendChat(element.id, to: agent.id, quoted.map { ChatQuote.compose(text, quoting: $0) } ?? text))
            draft = ""
            attachments = []
            replying = nil
        }
    }
}
