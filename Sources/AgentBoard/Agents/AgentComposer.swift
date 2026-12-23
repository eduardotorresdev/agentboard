import AgentRuntime
import AppKit
import ComposerKit
import Connections
import Orchestration
import SwiftUI

extension AgentStore {
    /// Every element on a worktree's board except `id`, the one that writes: cards, post-its,
    /// images and whatever else the board lists (browsers, file trees…).
    func mentionables(in worktree: String, except id: UUID) -> [BoardMention] {
        let cards = agents(in: worktree).map {
            BoardMention(name: $0.name, type: $0.runner == nil ? "agent" : "runner", id: $0.id, provider: $0.runner == nil ? $0.providerID : nil)
        }
        let notes = postIts(in: worktree).map { BoardMention(name: $0.name, type: "postit", id: $0.id) }
        let pictures = images(in: worktree).map { BoardMention(name: $0.name, type: $0.isVideo ? "video" : "image", id: $0.id) }
        let others = elements().filter { $0.worktree == worktree && ($0.organization ?? organizationID) == organizationID }.map { BoardMention(name: $0.name, type: $0.kind, id: $0.id) }
        return (cards + notes + pictures + others).filter { $0.id != id }
    }

    /// The organization's agents outside this store's worktree `here`, for `@@`.
    /// Every host's agents in use, theirs named; this one's alone without the app's links.
    func remoteAgents(outside here: String) -> [RemoteAgent] {
        guard let projects = projectTools?.projects else { return [] }
        let stores = agentLinks?.stores() ?? [self]
        var found: [RemoteAgent] = []
        for store in stores {
            let hostName: String? = store.host?.id == host?.id ? nil : store.host?.name ?? Foundation.Host.current().localizedName
            for record in store.agents where record.organizationID == organizationID && record.runner == nil {
                if store === self && record.worktree == here { continue }
                let place = projects.place(ofPath: record.worktree)
                let mention = BoardMention(name: record.name, type: "agent", id: record.id, provider: record.providerID)
                found.append(RemoteAgent(project: place.project ?? RemoteAgent.project(ofFolder: record.worktree), worktree: place.worktree,
                                         isBoard: LooseWorkspace.contains(record.worktree), agent: mention, host: hostName,
                                         path: record.worktree, hostID: store.host?.id))
            }
        }
        return found.sorted { $0.shown.localizedStandardCompare($1.shown) == .orderedAscending }
    }

    /// The `@@` list for `query`: the agents of the composer's project by its workspaces, then
    /// the rest (see `RemoteAgent.grouped`). In a loose workspace, the rest alone.
    func remoteItems(in here: String, matching query: String) -> [PickerItem] {
        let agents = remoteAgents(outside: here).filter { $0.matches(query) }
        guard let projects = projectTools?.projects,
              let project = projects.project(ofPath: here) else { return agents.map(PickerItem.remote) }
        let places = (projects.worktrees[project.id] ?? []).map {
            RemoteGroup(title: projects.displayName(of: $0), path: $0.path, host: $0.host)
        }
        return RemoteAgent.grouped(agents, places: places, project: project.name)
    }

    /// The agents of the draft outside this store's worktree `here`, with their stores.
    func remoteTargets(of draft: NSAttributedString, in here: String) -> [(id: UUID, store: AgentStore)] {
        BoardMention.mentions(in: draft).compactMap { mention in
            guard mention.type == "agent", let store = agentLinks?.store(of: mention.id) ?? (record(mention.id) == nil ? nil : self),
                  let target = store.record(mention.id), store !== self || target.worktree != here else { return nil }
            return (target.id, store)
        }
    }

    /// Sends the draft of agent `id`'s composer: as its prompt, or to the agents of other worktrees
    /// it mentions (`@@`). Answers why it can't go; nil when it went.
    func send(_ draft: NSAttributedString, files: [String], now: Bool, to id: UUID, in worktree: String) -> String? {
        let text = (BoardMention.serialize(draft) + " " + ComposerDrafts.typed(files)).trimmingCharacters(in: .whitespacesAndNewlines)
        let targets = remoteTargets(of: draft, in: worktree)
        if !targets.isEmpty { return sendElsewhere(text, to: targets, from: id) }
        return prompt(id, text: text, now: now) ? nil : promptBlocker(id) ?? ""
    }

    /// Sends the draft to the agents of other worktrees or hosts it mentions, links each with
    /// agent `id`, and tells `id` so; the reason when one can't take it (and nothing is sent).
    func sendElsewhere(_ text: String, to targets: [(id: UUID, store: AgentStore)], from id: UUID) -> String? {
        if let blocker = targets.lazy.compactMap({ $0.store.promptBlocker($0.id) }).first { return blocker }
        var names: [String] = []
        for target in targets {
            _ = target.store.prompt(target.id, text: text)
            guard let links = agentLinks, let link = links.link(id, in: self, with: target.id, in: target.store),
                  let end = link.ends.first(where: { $0.agent == id }) else { continue }
            names.append(BoardName.quoted(links.relayName(on: end, in: link)))
        }
        if !names.isEmpty, promptBlocker(id) == nil { _ = prompt(id, text: Self.linkNotice(names: names, text: text)) }
        return nil
    }

    /// What the agent whose composer sent a `@@` message is told: by the board, short.
    nonisolated static func linkNotice(names: [String], text: String) -> String {
        let them = names.joined(separator: ", ")
        return "[Board] The user sent the message below to \(them), in another worktree, and connected you: "
            + "reach \(names.count == 1 ? "it" : "them") with send_message to \(them); replies arrive here as messages.\n\n\(text)"
    }

    /// Sends what the user wrote in the agent's composer as their prompt; false (and the draft
    /// stays) when the agent can't take it, with `promptBlocker` saying why.
    func prompt(_ id: UUID, text: String, now: Bool = false) -> Bool {
        guard promptBlocker(id) == nil else { return false }
        send(.prompt(id: id, text: text, now: now ? true : nil))
        return true
    }

    /// Why the agent can't take a prompt now, or nil.
    func promptBlocker(_ id: UUID) -> String? {
        guard coreTakesPrompts else { return L("The running core is older than this board; reopen the app to send from here.") }
        if attention.contains(where: { $0.id == id && $0.needsUser }) { return L("It is waiting for your answer.") }
        switch sessions[id]?.state {
        case .running: return nil
        case .starting: return L("It is still starting.")
        case .exited, .stopped: return L("It exited. Click the card to restart it.")
        case .failed(let reason): return reason
        case nil: return L("It hasn't started yet.")
        }
    }
}

/// At the bottom of an agent card: the composer, apart from the terminal, so a message arriving
/// from another agent never mixes with a half-written draft. `/` commands go to the agent as typed.
struct AgentComposer: View {
    let store: AgentStore
    let id: UUID

    var body: some View {
        if let record = store.record(id) {
            Composer(target: target(record), maxLines: CardMetrics.composerLines(in: record.frame)) {
                AttachButton(target: target(record))
            } header: {
                if let held = store.heldMessages[id] {
                    Button { store.send(.deliverHeld(id)) } label: {
                        Text(held == 1 ? L("1 message waiting · Deliver now") : L("\(held) messages waiting · Deliver now"))
                            .font(Theme.Font.label).foregroundStyle(Theme.ink).lineLimit(1)
                            .padding(.horizontal, 10).frame(height: 24)
                            .background(Theme.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(L("Messages wait while you have text typed in the terminal. Delivers them now; your typed text is submitted with the first one."))
                    .padding(.top, 6)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }

    private func target(_ record: AgentRecord) -> ComposerTarget {
        let blocker = store.promptBlocker(id)
        var target = store.composerTarget(id, in: record.worktree, placeholder: blocker ?? L("Message \(record.name)")) {
            store.send($0, files: $1, now: $2, to: id, in: record.worktree)
        }
        target.blocker = blocker
        target.working = store.workingAgents.contains(id)
        target.commands = { record.provider?.commands(in: record.worktree) ?? [] }
        // It may open a menu in the agent's terminal: keys go there, the board being first responder for the focused card.
        target.sentCommand = { view in
            if let board = sequence(first: view, next: { $0.superview }).first(where: { $0 is BoardView }) { view.window?.makeFirstResponder(board) }
        }
        return target
    }
}

/// Picks files for the next message.
struct AttachButton: View {
    let target: ComposerTarget

    var body: some View {
        Button {
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = false
            if panel.runModal() == .OK { target.attachFiles(panel.urls) }
        } label: { ComposerButton(symbol: "paperclip") }
            .buttonStyle(.plain)
    }
}

extension AgentStore {
    /// What a composer on `worktree`'s board gets from this store, whether it writes to an agent or a chat.
    func composerTarget(_ id: UUID, in worktree: String, placeholder: String,
                        send: @escaping (NSAttributedString, [String], Bool) -> String?) -> ComposerTarget {
        var target = ComposerTarget(id: id, placeholder: placeholder, send: send)
        let attach = { (sources: [ImageSource]) in
            guard !sources.isEmpty else { return }
            let files = ComposerDrafts.attach(sources.map(Self.attachmentName), sending: self.host != nil, to: id)
            Task {
                var missed: [String] = []
                for (source, file) in zip(sources, files) {
                    let path = await self.attachmentPath(source) { ComposerDrafts.progress($0, of: file, in: id) }
                    ComposerDrafts.attached(file, at: path, in: id)
                    if path == nil { missed.append(Self.attachmentName(source)) }
                }
                if !missed.isEmpty { self.composerNotices[id] = L("Couldn't attach \(missed.joined(separator: ", ")).") }
            }
        }
        target.notice = composerNotices[id]
        target.clearNotice = { self.composerNotices[id] = nil }
        target.uploads = uploads[id] ?? []
        target.elements = { self.mentionables(in: worktree, except: id) }
        target.remote = { self.remoteItems(in: worktree, matching: $0) }
        target.takes = { Self.takesAttachment(from: $0) }
        target.attach = { attach(Self.attachments(on: $0)) }
        target.attachFiles = { attach($0.map(ImageSource.file)) }
        return target
    }
}

extension ComposerStyle {
    /// The board's look, set as the app starts.
    static var board: ComposerStyle {
        var style = ComposerStyle()
        (style.ink, style.muted, style.caret) = (Theme.ink, Theme.inkMuted, Theme.accentText)
        (style.accent, style.onAccent, style.accentSoft, style.pill) = (Theme.accent, Theme.onAccent, Theme.accentSoft, Theme.accentTint)
        (style.well, style.control) = (Theme.surfaceDeep, Theme.surface)
        (style.body, style.label, style.caption) = (Theme.Font.body, Theme.Font.label, Theme.Font.caption)
        (style.textSize, style.pillSize) = (Theme.Font.readingSize, Theme.Font.bodySize)
        (style.radius, style.listRadius, style.rowRadius) = (Theme.Radius.dialog, Theme.Radius.card, Theme.Radius.control)
        style.icon = { item, size, scale in item.cardIcon.image(size: size, scale: scale) }
        style.tile = { AnyView(ProjectTile(name: $0).scaleEffect(0.8).frame(width: 16, height: 16)) }
        style.text = { L($0) }
        return style
    }
}

extension PickerItem {
    /// The same icons the board's cards show.
    var cardIcon: CardIcon {
        if let provider = agentProvider { CardFrame.agentIcon(provider: provider) } else { .symbol(symbol, color: Theme.Hex.inkMuted) }
    }
}

/// The agent composer's place on the board. It is as tall as the composer can grow, over the
/// terminal: clicks above what shows go through to the board.
final class ComposerOverlay: ZoomedView {
    private let id: UUID

    init(store: AgentStore, id: UUID) {
        self.id = id
        super.init(content: AgentComposer(store: store, id: id))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard convert(point, from: superview).y <= ComposerDrafts.model(id).height * zoom else { return nil }
        return super.hitTest(point)
    }
}

extension RemoteAgent {
    /// The project a folder git no longer lists under any project belongs to, by the
    /// `<project>-worktrees/<branch>` layout new worktrees get; else the folder itself.
    static func project(ofFolder path: String) -> String? {
        guard !LooseWorkspace.contains(path) else { return nil }
        let parent = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        return parent.hasSuffix("-worktrees") ? String(parent.dropLast("-worktrees".count)) : (path as NSString).lastPathComponent
    }
}
