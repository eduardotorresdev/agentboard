import AppKit
import Orchestration
import SwiftUI

/// A chat card's content: a tab per connected agent, its conversation as bubbles, and the
/// agent's composer to write to it.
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
        VStack(spacing: 8) {
            if agents.isEmpty {
                Text(L("Connect agents to this card to talk to them here."))
                    .font(Theme.Font.body).foregroundStyle(Theme.inkMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if agents.count > 1 { tabs(agents, current: current?.id) }
                conversation
                if let current, let store = chats.agentStore(of: id) {
                    AgentComposer(store: store, id: current.id)
                        .frame(height: CardMetrics.composerHeight(of: current.id))
                }
            }
        }
        .padding(10)
        .onReceive(NotificationCenter.default.publisher(for: ComposerDrafts.linesChanged)) { _ in composerLines += 1 }
        .task(id: current.map { [$0.id, $0.conversation] }) {
            messages = []
            guard let current else { return }
            var file: URL?
            while !Task.isCancelled {
                let agent = current
                file = await Task.detached { file ?? ChatTranscript.file(of: agent) }.value
                if let url = file {
                    let read = await Task.detached { ChatTranscript.messages(ChatTranscript.tail(of: url)) }.value
                    if read != messages { withAnimation(.smooth) { messages = read } }
                }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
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
                            .background(on ? Theme.accent : Theme.surfaceDeep,
                                        in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(L("Shows this agent's conversation and sends to it."))
                }
            }
        }
        .frame(height: 26)
    }

    private var conversation: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(Array(messages.enumerated()), id: \.offset) { index, message in
                        Bubble(message: message).id(index)
                    }
                }
                .padding(.vertical, 4)
            }
            .onChange(of: messages.count, initial: true) { _, count in
                if count > 0 { reader.scrollTo(count - 1, anchor: .bottom) }
            }
        }
        .frame(maxHeight: .infinity)
    }
}

/// One message: the user's on the right in accent, the agent's on the left on the well.
private struct Bubble: View {
    let message: ChatMessage

    var body: some View {
        let mine = message.role == .user
        VStack(alignment: .leading, spacing: 6) {
            Text(Self.rendered(message.text)).font(Theme.Font.body)
                .foregroundStyle(mine ? Theme.onAccent : Theme.ink)
                .tint(mine ? Theme.onAccent : Theme.accentText)
                .textSelection(.enabled)
            ForEach(ChatTranscript.imagePaths(in: message.text), id: \.self) { path in
                if let image = NSImage(contentsOfFile: path) {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 240, maxHeight: 180)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                        .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                        .help(path)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(mine ? Theme.accent : Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .frame(maxWidth: 420, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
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
