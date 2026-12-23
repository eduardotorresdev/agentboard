import AgentRuntime
import AppKit
import Connections
import Orchestration
import SwiftUI

/// A board element the user can mention in a prompt. `type` is its `ElementKind.rawValue` and
/// `id` the one the board tools accept, so the agent can find it with `list_peers`.
struct BoardMention: Hashable {
    let name: String
    let type: String
    let id: UUID
    /// An agent's provider, for its mark in the picker; never serialized.
    var provider: String? = nil

    /// `@[Name](type:id)`, on one line; brackets in the name would end it early, so they become
    /// parentheses.
    var serialized: String {
        let safe = (BoardName.clean(name) ?? type).replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
        return "@[\(safe)](\(type):\(id.uuidString))"
    }

    /// The type as people read it; the raw `type` stays in the serialized mention.
    var typeLabel: String {
        switch type {
        case "agent": L("Agent")
        case "runner": L("Runner")
        case "postit": L("Post-it")
        case "image": L("Image")
        case "video": L("Video")
        case "browser": L("Browser")
        case "simulator": L("Simulator")
        case "filetree": L("File tree")
        default: type.capitalized
        }
    }

    static let attribute = NSAttributedString.Key("boardMention")

    /// The draft's plain text, with each mention token replaced by its serialized form; an agent of
    /// `named` goes as `@Name`, which is how a chat tells whom a message is for.
    static func serialize(_ draft: NSAttributedString, naming named: [UUID] = []) -> String {
        var text = ""
        draft.enumerateAttributes(in: NSRange(location: 0, length: draft.length)) { attributes, range, _ in
            // The `@@` chip only marks the picker's mode: nothing of it is sent or kept.
            guard attributes[ComposerTextView.chip] == nil else { return }
            guard let mention = attributes[attribute] as? BoardMention else { return text += draft.attributedSubstring(from: range).string }
            text += named.contains(mention.id) ? "@" + mention.name : mention.serialized
        }
        return text
    }

    /// The elements the draft mentions, in order.
    static func mentions(in draft: NSAttributedString) -> [BoardMention] {
        var found: [BoardMention] = []
        draft.enumerateAttribute(attribute, in: NSRange(location: 0, length: draft.length)) { value, _, _ in
            if let mention = value as? BoardMention, !found.contains(mention) { found.append(mention) }
        }
        return found
    }

    /// `serialize` read back: the text, with a mention wherever `@[Name](type:id)` stood.
    static func parse(_ text: String) -> [Either] {
        var parts: [Either] = []
        var rest = Substring(text)
        while let match = rest.firstMatch(of: pattern) {
            if match.range.lowerBound > rest.startIndex { parts.append(.text(String(rest[..<match.range.lowerBound]))) }
            if let id = UUID(uuidString: String(match.output.3)) {
                parts.append(.mention(BoardMention(name: String(match.output.1), type: String(match.output.2), id: id)))
            } else {
                parts.append(.text(String(rest[match.range])))
            }
            rest = rest[match.range.upperBound...]
        }
        if !rest.isEmpty { parts.append(.text(String(rest))) }
        return parts
    }

    enum Either: Equatable {
        case text(String)
        case mention(BoardMention)
    }

    nonisolated(unsafe) private static let pattern = #/@\[([^\]\n]*)\]\(([a-z]+):([0-9A-Fa-f-]{36})\)/#
}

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
        let text = (BoardMention.serialize(draft) + " " + Self.typed(files)).trimmingCharacters(in: .whitespacesAndNewlines)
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
            let blocker = store.promptBlocker(id)
            Composer(target: ComposerTarget(
                id: id, store: store, worktree: record.worktree,
                placeholder: blocker ?? L("Write to the agent; @ mentions a card"),
                blocker: blocker, working: store.workingAgents.contains(id),
                send: { store.send($0, files: $1, now: $2, to: id, in: record.worktree) }
            ), maxLines: CardMetrics.composerLines(in: record.frame)) {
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

/// What the text before the cursor asks the picker for: a `/command` that starts the draft, or
/// a word starting with `@@` (a worktree) or `@` (a board element), with where it starts.
enum PickerQuery: Equatable {
    case command(String)
    case mention(at: Int, String)
    case place(at: Int, String)

    static func parse(_ before: String) -> PickerQuery? {
        if before.hasPrefix("/"), !before.contains(where: \.isWhitespace) { return .command(before.dropFirst().lowercased()) }
        guard let at = before.range(of: "@", options: .backwards),
              !before[at.upperBound...].contains(where: \.isWhitespace) else { return nil }
        let query = before[at.upperBound...].lowercased()
        let startsWord = { (i: String.Index) in i == before.startIndex || before[before.index(before: i)].isWhitespace }
        let offset = { (i: String.Index) in before.utf16.distance(from: before.startIndex, to: i) }
        if startsWord(at.lowerBound) { return .mention(at: offset(at.lowerBound), query) }
        let first = before.index(before: at.lowerBound)
        return before[first] == "@" && startsWord(first) ? .place(at: offset(first), query) : nil
    }
}

/// An agent of another worktree, offered after `@@`.
struct RemoteAgent: Hashable {
    /// Nil in a loose workspace, which no project holds.
    let project: String?
    let worktree: String
    let isBoard: Bool
    let agent: BoardMention
    /// The host it runs on, when not the composer's.
    var host: String? = nil
    /// Its worktree's folder, and the host that is on (nil: this Mac), to group it by place.
    var path = ""
    var hostID: UUID? = nil

    /// The project a folder git no longer lists under any project belongs to, by the
    /// `<project>-worktrees/<branch>` layout new worktrees get; else the folder itself.
    static func project(ofFolder path: String) -> String? {
        guard !LooseWorkspace.contains(path) else { return nil }
        let parent = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        return parent.hasSuffix("-worktrees") ? String(parent.dropLast("-worktrees".count)) : (path as NSString).lastPathComponent
    }

    /// Compact, for its token: Project › Worktree › Agent.
    var shown: String { [project, worktree, agent.name].compactMap(\.self).joined(separator: " › ") }

    /// Every word of `query` is in one of the three names, in any order.
    func matches(_ query: String) -> Bool {
        let names = [project ?? "", worktree, agent.name, host ?? ""].joined(separator: " ").lowercased()
        return query.lowercased().split(whereSeparator: \.isWhitespace).allSatisfy { names.contains($0) }
    }
}

/// A place of the composer's project in the `@@` list: its board or a workspace, by folder.
struct RemoteGroup: Equatable {
    var title: String
    var path: String
    /// Nil: this Mac.
    var host: UUID?

    /// The agent works here, or in a worktree made inside this folder.
    func holds(_ agent: RemoteAgent) -> Bool {
        agent.hostID == host && (agent.path == path || agent.path.hasPrefix(path + "/"))
    }
}

extension RemoteAgent {
    /// `agents`, in their order, as the `@@` list shows them: first `project`'s, under a header
    /// per place (`places` in order, then each other worktree of the project by its title), then
    /// everyone else under "Other projects". A place without agents is left out.
    static func grouped(_ agents: [RemoteAgent], places: [RemoteGroup], project: String) -> [PickerItem] {
        var groups = places.map { (place: $0, agents: [RemoteAgent]()) }
        var rest: [RemoteAgent] = []
        for agent in agents {
            if let index = groups.firstIndex(where: { $0.place.holds(agent) }) {
                groups[index].agents.append(agent)
            } else if agent.project == project, !agent.isBoard {
                // A worktree of the project that isn't a workspace (an agent made it): a group of its own.
                groups.append((RemoteGroup(title: agent.worktree, path: agent.path, host: agent.hostID), [agent]))
            } else {
                rest.append(agent)
            }
        }
        var items: [PickerItem] = []
        for group in groups where !group.agents.isEmpty {
            items.append(.header([group.place.title, group.agents[0].host].compactMap(\.self).joined(separator: " · ")))
            // A worktree inside the workspace names itself on its row.
            items += group.agents.map { .member($0, detail: $0.path == group.place.path ? "" : $0.worktree) }
        }
        if !items.isEmpty, !rest.isEmpty { items.append(.header(L("Other projects"))) }
        return items + rest.map(PickerItem.remote)
    }
}

/// A row of the composer's picker: a board element after `@`, the agent's command after `/`, or
/// another worktree's agent after `@@`: of the composer's project under its place's header, else
/// with its project and worktree.
enum PickerItem: Hashable {
    case mention(BoardMention)
    case command(AgentCommand)
    case remote(RemoteAgent)
    case member(RemoteAgent, detail: String)
    /// Names the rows below it; never picked.
    case header(String)

    var isHeader: Bool { if case .header = self { true } else { false } }

    var title: String {
        switch self {
        case .mention(let mention): BoardName.clean(mention.name) ?? mention.type
        case .command(let command): "/" + command.name
        case .remote(let remote): remote.shown
        case .member(let remote, _): BoardName.clean(remote.agent.name) ?? remote.agent.name
        case .header(let title): title
        }
    }

    var detail: String {
        switch self {
        case .mention(let mention): mention.typeLabel
        case .command(let command): command.summary
        case .member(_, let detail): detail
        case .remote, .header: ""
        }
    }

    /// The same icons the board's cards show; commands by where they come from.
    var icon: CardIcon {
        let symbol: String
        switch self {
        case .mention(let mention):
            if mention.type == "agent" { return CardFrame.agentIcon(provider: mention.provider) }
            symbol = Self.elementSymbols[mention.type] ?? "square.dashed"
        case .command(let command):
            symbol = switch command.kind {
            case .builtin: "command"
            case .skill: "sparkles"
            case .command: "doc.text"
            }
        case .remote(let remote), .member(let remote, _): return CardFrame.agentIcon(provider: remote.agent.provider)
        case .header: symbol = "square.dashed"
        }
        return .symbol(symbol, color: Theme.Hex.inkMuted)
    }

    private static let elementSymbols = ["runner": "play.rectangle", "postit": "note.text", "image": "photo", "video": "film",
                                         "browser": "globe", "simulator": "iphone", "filetree": "folder"]
}

@MainActor
@Observable
final class MentionPickerModel {
    var matches: [PickerItem] = []
    var selected = 0
    /// The list sits over the field, its last row next to it.
    var above = false

    /// To the next row up or down that can be picked, past headers; stays at the ends.
    func move(by step: Int) {
        var index = selected + step
        while matches.indices.contains(index), matches[index].isHeader { index += step }
        if matches.indices.contains(index) { selected = index }
    }
}

/// The `@` list, in a borderless panel of its own under the composer (over it when the screen ends
/// there), so the card's view doesn't clip it. It never takes focus: typing stays in the composer.
@MainActor
final class MentionPanel {
    let model = MentionPickerModel()
    private let pick: (PickerItem) -> Void
    private var panel: NSPanel?

    init(pick: @escaping (PickerItem) -> Void) {
        self.pick = pick
    }

    var isShown: Bool { panel?.isVisible == true }

    func show(beside field: CGRect, in window: NSWindow) {
        let panel = self.panel ?? makePanel()
        let size = CGSize(width: MentionPicker.width + MentionPicker.margin * 2, height: MentionPicker.maxHeight + MentionPicker.margin * 2)
        model.above = field.minY - size.height - 2 < (window.screen?.visibleFrame.minY ?? -.infinity)
        panel.setFrame(CGRect(origin: CGPoint(x: field.minX - MentionPicker.margin, y: model.above ? field.maxY + 2 : field.minY - size.height - 2), size: size),
                       display: true)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    func close() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentView = NSHostingView(rootView: MentionPicker(model: model, pick: pick))
        self.panel = panel
        return panel
    }
}

/// Each element with its type; the chosen row follows the arrow keys into view.
struct MentionPicker: View {
    static let width: CGFloat = 380
    static let maxHeight: CGFloat = 232
    /// Room between the list and the panel's edge.
    static let margin: CGFloat = 4
    private static let row: CGFloat = 28

    let model: MentionPickerModel
    let pick: (PickerItem) -> Void
    @Environment(\.displayScale) private var scale

    @ViewBuilder private func glyph(_ icon: CardIcon) -> some View {
        if let image = icon.image(size: 13, scale: scale) { Image(decorative: image, scale: scale).frame(width: 16) }
    }

    var body: some View {
        VStack {
            if model.above { Spacer(minLength: 0) }
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        // By position: two places can share a title.
                        ForEach(Array(model.matches.enumerated()), id: \.offset) { index, item in
                            if case .header(let title) = item {
                                Text(title).font(Theme.Font.caption.weight(.semibold)).foregroundStyle(Theme.inkMuted).lineLimit(1)
                                    .padding(.horizontal, 8)
                                    .frame(height: Self.row - 2, alignment: .bottomLeading)
                                    .id(index)
                            } else {
                            Button { pick(item) } label: {
                                HStack {
                                    if case .remote(let remote) = item {
                                        RemoteAgentRow(remote: remote, agentIcon: glyph(item.icon))
                                    } else {
                                        glyph(item.icon)
                                        Text(item.title).font(Theme.Font.body).foregroundStyle(Theme.ink)
                                            .lineLimit(1)
                                        Spacer()
                                        Text(item.detail).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).lineLimit(1)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .frame(height: Self.row - 2)
                                .contentShape(.rect)
                                .background(index == model.selected ? Theme.accentSoft : .clear,
                                            in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .id(index)
                            }
                        }
                    }
                    .padding(6)
                }
                .onChange(of: model.selected) { _, selected in
                    withAnimation(.snappy) { reader.scrollTo(selected) }
                }
            }
            .frame(width: Self.width, height: min(CGFloat(model.matches.count) * Self.row + 12, Self.maxHeight))
            .paperSurface(radius: Theme.Radius.card)
            if !model.above { Spacer(minLength: 0) }
        }
        .padding(Self.margin)
        .frame(width: Self.width + Self.margin * 2, height: Self.maxHeight + Self.margin * 2, alignment: .top)
    }
}

/// `{project tile} Project  {worktree glyph} Worktree  {agent icon} Agent`, each name shrinking
/// before the next.
private struct RemoteAgentRow<Icon: View>: View {
    let remote: RemoteAgent
    let agentIcon: Icon

    var body: some View {
        HStack(spacing: 6) {
            if let project = remote.project {
                ProjectTile(name: project).scaleEffect(0.8).frame(width: 16, height: 16)
                name(project)
            }
            Image(systemName: remote.isBoard ? LooseWorkspace.symbol : "arrow.triangle.branch")
                .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).frame(width: 16)
            name(remote.host.map { "\(remote.worktree) · \($0)" } ?? remote.worktree)
            agentIcon
            Text(BoardName.clean(remote.agent.name) ?? remote.agent.name).font(Theme.Font.body.weight(.semibold))
                .foregroundStyle(Theme.ink).lineLimit(1).layoutPriority(1)
            Spacer(minLength: 0)
        }
    }

    private func name(_ text: String) -> some View {
        Text(text).font(Theme.Font.body).foregroundStyle(Theme.inkMuted).lineLimit(1)
    }
}
