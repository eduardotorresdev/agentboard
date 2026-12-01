import AppKit
import Orchestration
import SwiftUI

/// A chat card's content, laid out like a messaging app: who you talk to on top, the
/// conversation as bubbles, and the agent's composer with an attach button below.
struct ChatView: View {
    let chats: ChatStore
    let id: UUID
    @State private var selected: UUID?
    @State private var messages: [ChatMessage] = []
    /// Bumped when a composer grows or shrinks, to read its height again.
    @State private var composerLines = 0

    var body: some View {
        let agents = chats.connectedAgents(of: id)
        let current = agents.first { $0.id == selected } ?? agents.first
        let _ = composerLines
        VStack(spacing: 0) {
            if agents.isEmpty {
                Text(L("Connect agents to this card to talk to them here."))
                    .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Theme.surfaceDeep, in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let current {
                header(current, agents: agents)
                conversation
                if let store = chats.agentStore(of: id) {
                    HStack(alignment: .bottom, spacing: 6) {
                        Button { attach(to: current.id) } label: {
                            Image(systemName: "paperclip").font(Theme.Font.label).foregroundStyle(Theme.ink)
                                .frame(width: 32, height: 32)
                                .background(Theme.surfaceDeep, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help(L("Attaches pictures, videos or other files to the message."))
                        .accessibilityLabel(L("Attach"))
                        AgentComposer(store: store, id: current.id)
                            .frame(height: CardMetrics.composerHeight(of: current.id))
                    }
                    .padding(10)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ComposerDrafts.linesChanged)) { _ in composerLines += 1 }
        .task(id: current.map { [$0.id, $0.conversation] }) {
            messages = []
            guard let current, let store = chats.agentStore(of: id) else { return }
            var file: URL?, remote: String?
            while !Task.isCancelled {
                let agent = current
                var read: [ChatMessage]?
                if store.host != nil {
                    if let tail = await ChatTranscript.remoteTail(of: agent, known: remote, on: store) {
                        remote = tail.path
                        read = await Task.detached { ChatTranscript.messages(tail.text) }.value
                    }
                } else {
                    file = await Task.detached { file ?? ChatTranscript.file(of: agent) }.value
                    if let url = file { read = await Task.detached { ChatTranscript.messages(ChatTranscript.tail(of: url)) }.value }
                }
                if let read, read != messages { withAnimation(.smooth) { messages = read } }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    /// Who the conversation is with, and the other connected agents to switch to.
    private func header(_ current: AgentRecord, agents: [AgentRecord]) -> some View {
        HStack(spacing: 8) {
            Avatar(provider: current.providerID)
            Text(current.name).font(Theme.Font.heading).foregroundStyle(Theme.ink).lineLimit(1)
            Spacer(minLength: 8)
            if agents.count > 1 { tabs(agents, current: current.id) }
        }
        .padding(.horizontal, 12).frame(height: 46)
        .background(Theme.surfaceDeep)
    }

    private func attach(to agent: UUID) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        ComposerDrafts.attach(panel.urls, to: agent)
    }

    private func tabs(_ agents: [AgentRecord], current: UUID?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(agents) { agent in
                    let on = agent.id == current
                    Button { withAnimation(.snappy) { selected = agent.id } } label: {
                        Text(agent.name).font(Theme.Font.label).lineLimit(1)
                            .foregroundStyle(on ? Theme.onAccent : Theme.ink)
                            .padding(.horizontal, 10).frame(height: 26)
                            .background(on ? Theme.accent : Theme.surface, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(L("Shows this agent's conversation and sends to it."))
                }
            }
        }
        .frame(height: 26).fixedSize(horizontal: false, vertical: true)
    }

    private var conversation: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(messages.enumerated()), id: \.offset) { index, message in
                        let previous = index > 0 ? messages[index - 1] : nil
                        let next = index + 1 < messages.count ? messages[index + 1] : nil
                        if let time = message.time, previous?.time.map({ Calendar.current.isDate($0, inSameDayAs: time) }) != true {
                            DayChip(date: time).padding(.vertical, 8)
                        }
                        Bubble(message: message, tail: next?.role != message.role)
                            .padding(.top, previous?.role == message.role ? 2 : 8)
                            .id(index)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            .onChange(of: messages.count, initial: true) { _, count in
                if count > 0 { reader.scrollTo(count - 1, anchor: .bottom) }
            }
        }
        .frame(maxHeight: .infinity)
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

/// One message: the user's on the right in accent, the agent's on the left on the well; the
/// last of a run points at its side, and the time sits in its corner.
private struct Bubble: View {
    let message: ChatMessage
    let tail: Bool

    var body: some View {
        let mine = message.role == .user
        let round = Theme.Radius.dialog, point = tail ? Theme.Radius.thumb / 2 : Theme.Radius.dialog
        VStack(alignment: .trailing, spacing: 3) {
            VStack(alignment: .leading, spacing: 6) {
                Text(Self.rendered(message.text)).font(Theme.Font.body)
                    .foregroundStyle(mine ? Theme.onAccent : Theme.ink)
                    .tint(mine ? Theme.onAccent : Theme.accentText)
                    .textSelection(.enabled)
                ForEach(ChatTranscript.imagePaths(in: message.text), id: \.self) { path in
                    if let image = NSImage(contentsOfFile: path) {
                        Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 240, maxHeight: 180)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                            .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                            .help(path)
                    }
                }
            }
            if let time = message.time {
                Text(time, format: .dateTime.hour().minute()).font(Theme.Font.caption)
                    .foregroundStyle(mine ? Theme.onAccent : Theme.inkMuted)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(mine ? Theme.accent : Theme.surfaceDeep,
                    in: UnevenRoundedRectangle(topLeadingRadius: round, bottomLeadingRadius: mine ? round : point,
                                               bottomTrailingRadius: mine ? point : round, topTrailingRadius: round, style: .continuous))
        .frame(maxWidth: 420, alignment: mine ? .trailing : .leading)
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        .padding(mine ? .leading : .trailing, 40)
        .environment(\.openURL, OpenURLAction { url in
            NSWorkspace.shared.open(url)
            return .handled
        })
    }

    /// Inline markdown, with bare web addresses made links too.
    static func rendered(_ text: String) -> AttributedString {
        var result = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
        let plain = String(result.characters)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return result }
        for match in detector.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
            guard let url = match.url, let range = Range(match.range, in: plain),
                  let lower = AttributedString.Index(range.lowerBound, within: result),
                  let upper = AttributedString.Index(range.upperBound, within: result),
                  result[lower..<upper].link == nil else { continue }
            result[lower..<upper].link = url
        }
        return result
    }
}
