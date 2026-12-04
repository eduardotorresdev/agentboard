import SwiftUI

/// One message of a chat card, as the Mac's `ChatMessage` encodes it (Sources/AgentBoard/Chats).
struct ChatMessage: Codable, Hashable, Identifiable {
    var id = UUID()
    let agent: UUID
    let mine: Bool
    let text: String
    var time = Date()
}

/// A chat card's messages, kept in the host's data folder (`chats/<id>.json`) by the Mac board
/// that has the card. The phone reads that file and writes the user's messages into it, then
/// posts the notification the Mac's ChatStore merges on.
// shortcut: only chats of a Mac's own board (the Mac is the phone's host); a chat a Mac keeps for
// another host's board lives on that Mac, out of the phone's reach, until chats move to the core.
enum ChatFile {
    static let changed = "dev.agentboard.chats"

    static func read(_ chat: UUID, on link: HostLink) async -> [ChatMessage]? {
        let script = #"f=$(agentboard data-folder 2>/dev/null) || exit 3; cat "${f%/}/chats/$1.json" 2>/dev/null || printf '[]'"#
        guard let ran = await link.run("sh", ["-c", script, "sh", chat.uuidString]), ran.status == 0 else { return nil }
        return try? JSONDecoder().decode([ChatMessage].self, from: ran.output)
    }

    static func write(_ messages: [ChatMessage], of chat: UUID, on link: HostLink) async -> Bool {
        guard let data = try? JSONEncoder().encode(messages) else { return false }
        let script = #"""
        f=$(agentboard data-folder 2>/dev/null) || exit 3; d="${f%/}/chats"; mkdir -p "$d" || exit 4
        printf %s "$2" | base64 -d > "$d/.$1.json" && mv "$d/.$1.json" "$d/$1.json" || exit 5
        notifyutil -p dev.agentboard.chats 2>/dev/null; true
        """#
        return await link.run("sh", ["-c", script, "sh", chat.uuidString, data.base64EncodedString()])?.status == 0
    }

    /// The prompt the agent gets, word for word as the Mac's `ChatStore.send` writes it.
    static func prompt(_ text: String, chat name: String) -> String {
        "Message from chat “\(name)” (answer with chat_send):\n\n\(text)"
    }
}

/// A chat card, full screen: one tab per agent a line joins to the card, the conversation with
/// the selected one, and a field to write to it. The agent answers with `chat_send`.
struct ChatPage: View {
    let link: HostLink
    let element: Element
    @State private var messages: [ChatMessage] = []
    @State private var selected: UUID?
    @State private var draft = ""
    @State private var notice: String?
    @State private var sending = false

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
                tabs
                conversation
                composer
            }
        }
        .background(Theme.canvas)
        .navigationTitle(element.name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: element.id) {
            // The agent's answers land in the file on the Mac: look again every couple of seconds.
            while !Task.isCancelled {
                if !sending, let read = await ChatFile.read(element.id, on: link), read != messages {
                    withAnimation(.smooth) { messages = read }
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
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
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .background(Theme.surfaceDeep)
    }

    private var conversation: some View {
        let shown = messages.filter { $0.agent == current?.id }
        let waiting = shown.last?.mine == true
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(shown) { message in bubble(message) }
                if waiting {
                    Text("typing…").font(Theme.Font.caption).foregroundStyle(Theme.accentText).padding(.leading, 4)
                }
            }
            .padding(16)
        }
        // Opens on the newest message and stays there as new ones come.
        .defaultScrollAnchor(.bottom)
    }

    private func bubble(_ message: ChatMessage) -> some View {
        HStack {
            if message.mine { Spacer(minLength: 48) }
            VStack(alignment: .trailing, spacing: 4) {
                Text(LocalizedStringKey(message.text)).font(Theme.Font.body)
                    .foregroundStyle(message.mine ? Theme.onAccent : Theme.ink)
                    .tint(message.mine ? Theme.onAccent : Theme.accentText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                Text(message.time, format: .dateTime.hour().minute()).font(Theme.Font.caption)
                    .foregroundStyle(message.mine ? Theme.onAccent : Theme.inkMuted)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(message.mine ? Theme.accent : Theme.surfaceDeep,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
            .fixedSize(horizontal: false, vertical: true)
            if !message.mine { Spacer(minLength: 48) }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let notice { Text(notice).font(Theme.Font.caption).foregroundStyle(Theme.danger) }
            HStack(alignment: .bottom, spacing: 8) {
                TextField(current.map { "Message \($0.name)" } ?? "Message", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .textFieldStyle(.plain).font(Theme.Font.body).foregroundStyle(Theme.ink)
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
                let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button { send() } label: {
                    Image(systemName: "arrow.up").font(Theme.Font.label).foregroundStyle(empty ? Theme.ink : Theme.onAccent)
                        .frame(width: 44, height: 44)
                        .background(empty ? Theme.surfaceDeep : Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(empty || sending)
                .accessibilityLabel("Send")
            }
        }
        .padding(12)
        .background(Theme.surface)
    }

    private func send() {
        guard let agent = current else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        sending = true
        notice = nil
        link.send(BoardSay.prompt(agent.id, ChatFile.prompt(text, chat: element.name)))
        let message = ChatMessage(agent: agent.id, mine: true, text: text)
        withAnimation(.smooth) { messages.append(message) }
        draft = ""
        Task {
            // Written over what is there now, so an answer that came meanwhile stays.
            var latest = await ChatFile.read(element.id, on: link) ?? []
            if !latest.contains(where: { $0.id == message.id }) { latest.append(message) }
            if await !ChatFile.write(latest, of: element.id, on: link) { notice = "Sent, but the card on the Mac couldn't keep it." }
            sending = false
        }
    }
}
