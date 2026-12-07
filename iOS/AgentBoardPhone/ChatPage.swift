import SwiftUI

/// One message of a chat card, as the core keeps it (`ChatMessage`, Sources/Orchestration/Chat.swift).
struct ChatMessage: Codable, Hashable, Identifiable {
    let id: UUID
    let chat: UUID
    let agent: UUID
    let mine: Bool
    let text: String
    let time: Date
}

/// A chat card, full screen: one tab per agent a line joins to the card, the conversation with
/// the selected one, and a field to write to it. The agent answers with `chat_send`.
struct ChatPage: View {
    let link: HostLink
    let element: Element
    @State private var selected: UUID?
    @State private var draft = ""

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
        .animation(.smooth, value: link.chatMessages)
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
        let shown = link.chatMessages.filter { $0.chat == element.id && $0.agent == current?.id }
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
            if let notice = link.composerNotices[element.id] { Text(notice).font(Theme.Font.caption).foregroundStyle(Theme.danger) }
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
                .disabled(empty)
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
        link.composerNotices[element.id] = nil
        // The core keeps it and sends it back to every board, this one too.
        link.send(BoardSay.sendChat(element.id, to: agent.id, text))
        draft = ""
    }
}
