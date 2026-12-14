import AgentRuntime
import PhotosUI
import SwiftUI
import TerminalCore
import UIKit

/// The keys a phone keyboard lacks, as the bytes the program asked for.
enum ExtraKey: String, CaseIterable, Identifiable {
    case escape = "Esc", tab = "Tab", control = "Ctrl", up = "↑", down = "↓", left = "←", right = "→"
    var id: String { rawValue }

    var key: TerminalKey? {
        switch self {
        case .escape: .escape
        case .tab: .tab
        case .control: nil
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        }
    }

    /// What typing `text` sends with Ctrl held: a letter becomes its control code.
    static func controlled(_ text: String) -> [UInt8] {
        text.utf8.map { byte in
            let upper = byte & 0xDF
            if upper >= 0x40, upper <= 0x5F { return upper - 0x40 }
            return byte == 0x20 ? 0 : byte
        }
    }
}

/// A full-screen agent terminal: the screen, the system keyboard straight into it, the keys it
/// lacks, and a composer that sends a whole prompt.
struct TerminalPage: View {
    let link: HostLink
    let card: Card
    @Environment(\.dismiss) private var dismiss
    @State private var control = false
    @State private var photo: PhotosPickerItem?
    @State private var attaching = false
    /// Where the caret sits in the composer, for the `@` list.
    @State private var selection: TextSelection?
    @State private var typing = false

    /// From the core's statuses, which `HostLink` observes: no session yet counts as stopped.
    private var stopped: Bool { ![.running, .starting].contains(link.statuses[card.id]?.state ?? .stopped) }

    var body: some View {
        VStack(spacing: 0) {
            if card.runner != nil { RunnerStrip(link: link, card: card) }
            MetalTerminal(session: link.session(card.id), showsCursor: true, scrolls: true, fits: true)
                .padding(12)  // the Mac card's inset
                .background(Theme.surface)  // the dark terminal theme's own background
                .contentShape(Rectangle())
                .onTapGesture { typing.toggle() }
                .background(KeyCatcher(active: $typing) { text in
                    let bytes = control ? ExtraKey.controlled(text) : text == "\n" ? encode(.enter) : Array(text.utf8)
                    control = false
                    link.type(bytes, to: card.id)
                } backspace: { link.type(encode(.backspace), to: card.id) })
            keys
            composer
        }
        .background(Theme.canvas)
        .navigationTitle(card.name)
        .toolbar {
            if card.runner != nil {
                // As the Mac's runner title bar: start or stop, and restart.
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { link.send(stopped ? BoardSay.startRunner(card.id) : BoardSay.stopRunner(card.id)) } label: {
                        Image(systemName: stopped ? "play.fill" : "stop.fill")
                    }
                    .accessibilityLabel(stopped ? "Start" : "Stop")
                    .accessibilityHint(stopped ? "Runs the command." : "Stops the command and everything it started.")
                    Button { link.send(BoardSay.restart(card.id)) } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("Restart")
                        .accessibilityHint("Stops the command if it runs and starts it again.")
                }
            } else if stopped {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Start") { link.send(BoardSay.restart(card.id)) }
                        .accessibilityHint("Runs the agent's program again.")
                }
            }
        }
        .animation(.smooth, value: stopped)
        .onAppear { WaitingBanner.viewing = card.id }
        .onDisappear { if WaitingBanner.viewing == card.id { WaitingBanner.viewing = nil } }
        .task { link.open(card.id) }
        #if DEBUG
        // `-typeText <text>`: typed into the terminal once it showed (started first if stopped), then Enter.
        .task {
            guard let text = DebugLaunch.value("typeText"), !DebugOnce.typed else { return }
            DebugOnce.typed = true
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            // An agent not running is started first, as tapping Start would.
            if ![.running, .starting].contains(link.session(card.id).state) {
                link.send(BoardSay.restart(card.id))
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
            // `-answerFirst YES`: Down, Enter first (a fresh test folder's trust question).
            if UserDefaults.standard.bool(forKey: "answerFirst") {
                link.type(encode(.down), to: card.id)
                try? await Task.sleep(nanoseconds: 500_000_000)
                link.type(encode(.enter), to: card.id)
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
            // Enter apart: in one write with the text, an agent's prompt takes it as pasted.
            link.type(Array(text.utf8), to: card.id)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            link.type(encode(.enter), to: card.id)
            // `-leaveAfterTyping YES`: back to the board, so what the agent does next finds the user elsewhere.
            if UserDefaults.standard.bool(forKey: "leaveAfterTyping") {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                dismiss()
            }
        }
        #endif
        .navigationBarTitleDisplayMode(.inline)
    }

    /// What `key` sends, as the program asked for it (application cursor keys and so on).
    private func encode(_ key: TerminalKey) -> [UInt8] { link.session(card.id).withTerminal { $0.encode(key) } }

    private var keys: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(ExtraKey.allCases) { key in
                    Button(key.rawValue) {
                        if let code = key.key { link.type(encode(code), to: card.id) } else { control.toggle() }
                    }
                    .buttonStyle(SolidButton(fill: key == .control && control ? Theme.accent : Theme.surfaceDeep,
                                             text: key == .control && control ? Theme.onAccent : Theme.ink))
                    .accessibilityLabel(key == .control ? "Control" : key.rawValue)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
        }
        .background(Theme.surface)
    }

    private var draft: ComposerDraft { link.drafts[card.id] ?? ComposerDraft() }

    private var cursor: String.Index {
        if case .selection(let range)? = selection?.indices { return min(range.upperBound, draft.text.endIndex) }
        return draft.text.endIndex
    }

    /// The elements the `@word` before the caret asks for; none outside one.
    private var matches: [BoardMention] {
        guard let query = draft.query(before: cursor) else { return [] }
        return ComposerDraft.matches(query.word, in: link.mentionables(for: card.id))
    }

    /// The agents of other worktrees on this host, with where each is, for `@@`.
    // shortcut: this host's agents only; the Mac's list spans every host of the organization.
    private var remoteAgents: [(mention: BoardMention, place: String)] {
        link.cards.filter { $0.runner == nil && $0.worktree != card.worktree }
            .map { (BoardMention(name: $0.name, type: "agent", id: $0.id), ($0.worktree as NSString).lastPathComponent) }
    }

    /// The `@@` list: agents elsewhere the query before the caret names.
    private var remoteMatches: [(mention: BoardMention, place: String)] {
        guard let query = draft.remoteQuery(before: cursor) else { return [] }
        return ComposerDraft.remoteMatches(query.word, in: remoteAgents)
    }

    /// Sends the draft: to the agents of other worktrees it mentions, when it does (as the Mac's
    /// `@@`), otherwise to this agent.
    // shortcut: the Mac also connects the two agents and tells this one; the phone only sends.
    private func send(now: Bool = false) {
        let targets = draft.remoteTargets { id in link.cards.contains { $0.id == id && $0.worktree != card.worktree } }
        if targets.isEmpty {
            link.prompt(card.id, now: now)
        } else {
            let text = draft.serialized.trimmingCharacters(in: .whitespacesAndNewlines)
            for target in targets { link.send(BoardSay.prompt(target, text)) }
            let names = targets.compactMap { id in link.cards.first { $0.id == id }?.name }
            link.drafts[card.id] = nil
            link.composerNotices[card.id] = "Sent to \(names.joined(separator: ", "))."
        }
        selection = nil
    }

    /// Copies the picture to the host's `attachments` folder, named by its content as the Mac
    /// does, and puts its path in the draft.
    private func attach(_ item: PhotosPickerItem) async {
        attaching = true
        defer { attaching = false; photo = nil }
        guard let data = try? await item.loadTransferable(type: Data.self), data.count <= 16 * 1024 * 1024 else {
            link.composerNotices[card.id] = "Couldn't attach the picture."
            return
        }
        let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
        let path: String
        do {
            path = try await link.uploadAttachment(data, named: "picture.\(ext)")
        } catch {
            link.composerNotices[card.id] = "Couldn't attach the picture: \(error.localizedDescription)"
            return
        }
        var changed = draft
        changed.text += (changed.text.isEmpty || changed.text.hasSuffix(" ") ? "" : " ") + ComposerDraft.typed(path)
        link.drafts[card.id] = changed
    }

    private func pickRemote(_ mention: BoardMention) {
        var changed = draft
        guard let caret = changed.pickRemote(mention, before: cursor) else { return }
        link.drafts[card.id] = changed
        selection = TextSelection(insertionPoint: caret)
    }

    private func pick(_ mention: BoardMention) {
        var changed = draft
        guard let caret = changed.pick(mention, before: cursor) else { return }
        link.drafts[card.id] = changed
        selection = TextSelection(insertionPoint: caret)
    }

    /// Typing changes the draft; Return while the `@` list shows picks its top row, as on the Mac.
    private var text: Binding<String> {
        Binding(get: { draft.text }, set: { typed in
            let before = draft.text
            link.composerNotices[card.id] = nil
            if typed.count == before.count + 1,
               case let changes = typed.difference(from: before), changes.count == 1,
               case .insert(_, "\n", _)? = changes.first {
                if let top = matches.first { return pick(top) }
                if let top = remoteMatches.first { return pickRemote(top.mention) }
            }
            var changed = draft
            changed.text = typed
            link.drafts[card.id] = changed
        })
    }

    private var composer: some View {
        let matches = matches
        return VStack(alignment: .leading, spacing: 6) {
            if !matches.isEmpty { MentionList(matches: matches, pick: pick).transition(.opacity) }
            let remote = remoteMatches
            if !remote.isEmpty {
                MentionList(matches: remote.map(\.mention), places: Dictionary(remote.map { ($0.mention.id, $0.place) }, uniquingKeysWith: { a, _ in a }),
                            pick: pickRemote).transition(.opacity)
            }
            if let notice = link.composerNotices[card.id] {
                Text(notice).font(Theme.Font.caption).foregroundStyle(Theme.ink).padding(.horizontal, 8)
            }
            if let held = link.heldMessages[card.id] {
                Button(held == 1 ? "1 message waiting · Deliver now" : "\(held) messages waiting · Deliver now") {
                    link.send(BoardSay.deliverHeld(card.id))
                }
                .buttonStyle(SolidButton(fill: Theme.accentSoft, text: Theme.ink))
                .accessibilityHint("Messages wait while you have text typed in the terminal. Delivers them now; your typed text is submitted with the first one.")
            }
            HStack(spacing: 8) {
                PhotosPicker(selection: $photo, matching: .images) {
                    Image(systemName: attaching ? "ellipsis" : "paperclip").font(Theme.Font.label).foregroundStyle(Theme.ink)
                        .frame(width: 36, height: 36)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                }
                .disabled(attaching)
                .accessibilityLabel("Attach a picture")
                .onChange(of: photo) { _, item in if let item { Task { await attach(item) } } }
                TextField("Write to the agent; @ mentions a card, @@ another worktree's agent", text: text, selection: $selection, axis: .vertical)
                    .font(Theme.Font.body).foregroundStyle(Theme.ink)
                    .lineLimit(1...4)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                // While the agent works, Send now joins Send: it interrupts; Send waits for its turn.
                if !draft.isEmpty && link.workingAgents.contains(card.id) {
                    Button { send(now: true) } label: { Text("Send now").lineLimit(1) }
                        .buttonStyle(SolidButton(fill: Theme.accentSoft, text: Theme.ink))
                        .accessibilityHint("The agent is working. Interrupts it so it reads this now.")
                        .transition(.opacity)
                }
                Button { send() } label: { Image(systemName: "arrow.up") }
                    .buttonStyle(SolidButton())
                    .disabled(draft.isEmpty)
                    .opacity(draft.isEmpty ? 0.5 : 1)
                    .accessibilityLabel("Send")
            }
            .padding(6)
            .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        }
        .animation(.smooth, value: matches.isEmpty)
        .animation(.smooth, value: remoteMatches.isEmpty)
        .animation(.smooth, value: link.heldMessages[card.id])
        .animation(.smooth, value: link.composerNotices[card.id])
        .padding(.horizontal, 12).padding(.bottom, 8)
    }
}

/// An invisible first responder: the system keyboard, typing straight into the terminal.
struct KeyCatcher: UIViewRepresentable {
    @Binding var active: Bool
    let insert: (String) -> Void
    let backspace: () -> Void

    final class Field: UIView, UIKeyInput {
        var insert: (String) -> Void = { _ in }
        var backspace: () -> Void = {}
        override var canBecomeFirstResponder: Bool { true }
        var hasText: Bool { true }
        func insertText(_ text: String) { insert(text) }
        func deleteBackward() { backspace() }
        var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
        var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
        var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
        var smartDashesType: UITextSmartDashesType { get { .no } set {} }
    }

    func makeUIView(context: Context) -> Field { Field() }

    func updateUIView(_ field: Field, context: Context) {
        field.insert = insert
        field.backspace = backspace
        DispatchQueue.main.async {
            if active, !field.isFirstResponder { field.becomeFirstResponder() }
            if !active, field.isFirstResponder { field.resignFirstResponder() }
        }
    }
}
