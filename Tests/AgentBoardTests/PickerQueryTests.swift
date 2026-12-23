@testable import ComposerKit
import AppKit
import Foundation
import Testing
@testable import AgentBoard
@testable import AgentRuntime

struct PickerQueryTests {
    @Test func slashStartingTheDraftAsksForCommands() {
        #expect(PickerQuery.parse("/") == .command(""))
        #expect(PickerQuery.parse("/MoD") == .command("mod"))
        // Only before the first space, and only at the start of the draft.
        #expect(PickerQuery.parse("/model x") == nil)
        #expect(PickerQuery.parse("run /model") == nil)
    }

    @Test func atStartingAWordAsksForElements() {
        #expect(PickerQuery.parse("@") == .mention(at: 0, ""))
        #expect(PickerQuery.parse("see @Spec") == .mention(at: 4, "spec"))
        #expect(PickerQuery.parse("mail@host") == nil)
        #expect(PickerQuery.parse("@spec done") == nil)
    }

    @Test func doubleAtAsksForOtherProjects() {
        #expect(PickerQuery.parse("@@") == .place(at: 0, ""))
        #expect(PickerQuery.parse("ask @@Front") == .place(at: 4, "front"))
        #expect(PickerQuery.parse("@@@") == nil)
        #expect(PickerQuery.parse("x@@a") == nil)
    }

    @MainActor @Test func doubleAtEntersAModeWithAFreeQuery() {
        let view = ComposerTextView()
        view.insertText("ask @", replacementRange: view.selectedRange())
        view.insertText("@", replacementRange: view.selectedRange())
        #expect(view.chipRange != nil)
        #expect(view.otherProjectsQuery == "")
        view.insertText("front end", replacementRange: view.selectedRange())
        #expect(view.otherProjectsQuery == "front end")
        // Neither the chip nor the mode is sent: only the text.
        #expect(BoardMention.serialize(view.textStorage!) == "ask front end")
    }

    /// A mention is one character: a backspace takes it whole, and it goes as the core reads it.
    @MainActor @Test func aMentionIsOnePiece() {
        let id = UUID()
        let mention = BoardMention(name: "Claude 2", type: "agent", id: id)
        let view = ComposerTextView()
        view.insertText("ask ", replacementRange: view.selectedRange())
        view.textStorage?.append(ComposerTextView.token(mention))
        #expect(view.string.utf16.count == 5)
        #expect(BoardMention.mentions(in: view.textStorage!) == [mention])
        #expect(BoardMention.serialize(view.textStorage!) == "ask @[Claude 2](agent:\(id.uuidString))")
        // A chat's own agent goes by its name, which tells whom the message is for.
        #expect(BoardMention.serialize(view.textStorage!, naming: [id]) == "ask @Claude 2")
        view.setSelectedRange(NSRange(location: 5, length: 0))
        view.deleteBackward(nil)
        #expect(view.string == "ask ")
    }

    /// Dictation puts several words in at once: the name they end with still becomes a mention.
    @MainActor @Test func textThatComesAtOnceStillCompletes() {
        let mention = BoardMention(name: "Plan", type: "postit", id: UUID())
        let view = ComposerTextView()
        var target = ComposerTarget(id: UUID(), placeholder: "") { _, _, _ in nil }
        target.elements = { [mention] }
        view.target = target
        defer { ComposerDrafts.forget(target.id) }
        view.insertText("read @plan ", replacementRange: view.selectedRange())
        #expect(BoardMention.serialize(view.textStorage!) == "read \(mention.serialized) ")
        view.insertText("@@", replacementRange: view.selectedRange())
        #expect(view.chipRange != nil)
    }

    /// In a chat `@` names its agents alone, the whole name is enough, and the rest of the board comes after `@@`.
    @MainActor @Test func aChatNamesItsOwnAgents() {
        let agent = { BoardMention(name: $0, type: "agent", id: UUID()) }
        let (po, dev, dev2, plan) = (agent("po"), agent("dev"), agent("dev 2"), BoardMention(name: "Plan", type: "postit", id: UUID()))
        let far = PickerItem.remote(RemoteAgent(project: "Shop", worktree: "Main", isBoard: false, agent: agent("far")))
        var target = ComposerTarget(id: UUID(), placeholder: "") { _, _, _ in nil }
        target.elements = { [plan, po, dev, dev2] }
        target.remote = { _ in [far] }
        #expect(target.mentionables.count == 4)
        #expect(target.beyond("") == [far])
        target.members = [po.id, dev.id, dev2.id]
        #expect(target.mentionables == [po, dev, dev2])
        #expect(target.beyond("") == [.header("This board"), .mention(plan), .header("Other projects"), far])
        #expect(target.beyond("nothing here") == [far])

        let view = ComposerTextView()
        view.target = target
        defer { ComposerDrafts.forget(target.id) }
        for key in "ask @po" { view.insertText(String(key), replacementRange: view.selectedRange()) }
        #expect(BoardMention.mentions(in: view.textStorage!) == [po])
        // No space of its own: the one typed next is the only one.
        view.insertText(" ", replacementRange: view.selectedRange())
        #expect(BoardMention.serialize(view.textStorage!, naming: [po.id]) == "ask @po ")
        // “dev 2” can still follow.
        for key in "@dev" { view.insertText(String(key), replacementRange: view.selectedRange()) }
        #expect(BoardMention.mentions(in: view.textStorage!) == [po])
        for key in " 2" { view.insertText(String(key), replacementRange: view.selectedRange()) }
        #expect(BoardMention.mentions(in: view.textStorage!) == [po, dev2])
    }

    @MainActor @Test func aWholeNameBecomesAMentionUnlessALongerOneCanFollow() {
        let mentions = ["Claude", "Claude 2", "Plan"].map { BoardMention(name: $0, type: "agent", id: UUID()) }
        #expect(ComposerTextView.finished("see @plan", in: mentions)?.mention == mentions[2])
        #expect(ComposerTextView.finished("see @plan", in: mentions)?.start == 4)
        #expect(ComposerTextView.finished("@Claude", in: mentions) == nil)
        #expect(ComposerTextView.finished("@Claude 2", in: mentions)?.mention == mentions[1])
        #expect(ComposerTextView.finished("me@plan", in: mentions) == nil)
    }

    /// The field is as tall as its lines, the empty one a break just made included, whatever is on
    /// them; it holds still while they fit and follows the caret once they don't.
    @MainActor @Test func theFieldGrowsByLinesThenScrolls() {
        let view = ComposerTextView()
        let scroll = ComposerScrollView(view)
        view.maxHeight = ComposerTextView.height(lines: 3)
        scroll.frame = CGRect(x: 0, y: 0, width: 300, height: ComposerTextView.height(lines: 1))
        view.frame.size.width = 300
        for lines in 1...3 {
            view.insertText("line 🙂", replacementRange: view.selectedRange())
            #expect(view.textHeight == ComposerTextView.height(lines: lines))
            #expect(view.frame.height == view.textHeight)
            // Before the field has grown to it.
            #expect(scroll.contentView.bounds.minY == 0)
            view.insertText("\n", replacementRange: view.selectedRange())
            #expect(view.textHeight == ComposerTextView.height(lines: lines + 1))
        }
        scroll.frame.size.height = view.maxHeight
        view.insertText("\n", replacementRange: view.selectedRange())
        #expect(!view.fits)
        #expect(scroll.contentView.bounds.maxY == view.frame.height)
    }

    @Test func aFolderGitNoLongerListsStillNamesItsProject() {
        #expect(RemoteAgent.project(ofFolder: "/Users/me/pbs-worktrees/fix-bugs") == "pbs")
        #expect(RemoteAgent.project(ofFolder: "/Users/me/iandara") == "iandara")
    }

    @Test func remoteAgentsMatchEveryWordAcrossTheirNames() {
        let agent = RemoteAgent(project: "Shop", worktree: "Checkout flow", isBoard: false,
                                agent: BoardMention(name: "Claude 2", type: "agent", id: UUID()))
        #expect(agent.matches(""))
        #expect(agent.matches("claude shop"))
        #expect(agent.matches("flow  2 sho"))
        #expect(!agent.matches("shop billing"))
        #expect(agent.shown == "Shop › Checkout flow › Claude 2")
    }

    /// `@@` shows the composer's project first, by place, then everyone else.
    @Test func otherProjectsGroupTheProjectsAgentsByWorkspace() {
        let host = UUID()
        func agent(_ name: String, _ project: String?, _ worktree: String, _ path: String, host: UUID? = nil, isBoard: Bool = false) -> RemoteAgent {
            RemoteAgent(project: project, worktree: worktree, isBoard: isBoard, agent: BoardMention(name: name, type: "agent", id: UUID()),
                        host: host == nil ? nil : "Linux box", path: path, hostID: host)
        }
        let board = agent("On board", "Shop", "Board", "/data/projects/1/board")
        let checkout = agent("In checkout", "Shop", "Checkout flow", "/src/shop-worktrees/checkout")
        let nested = agent("Nested", "Shop", "Agent fix", "/src/shop-worktrees/checkout/.claude/worktrees/agent-1")
        let remote = agent("On host", "Shop", "Checkout flow", "/src/shop-worktrees/checkout", host: host)
        let own = agent("Own", "Shop", "Quick fix", "/src/shop-worktrees/quick-fix")
        let other = agent("Elsewhere", "Blog", "Posts", "/src/blog-worktrees/posts")
        let mine = agent("Mine", nil, "My Board", "/data/board", isBoard: true)
        let places = [RemoteGroup(title: "Board", path: "/data/projects/1/board", host: nil),
                      RemoteGroup(title: "Checkout flow", path: "/src/shop-worktrees/checkout", host: nil),
                      RemoteGroup(title: "Checkout flow", path: "/src/shop-worktrees/checkout", host: host),
                      RemoteGroup(title: "Billing", path: "/src/shop-worktrees/billing", host: nil)]
        let items = RemoteAgent.grouped([board, checkout, nested, remote, own, other, mine], places: places, project: "Shop")
        #expect(items == [
            .header("Board"), .member(board, detail: ""),
            .header("Checkout flow"), .member(checkout, detail: ""), .member(nested, detail: "Agent fix"),
            .header("Checkout flow · Linux box"), .member(remote, detail: ""),
            // Billing has no agents; an agent's own worktree gets its own group.
            .header("Quick fix"), .member(own, detail: ""),
            .header(ComposerKit.L("Other projects")), .remote(other), .remote(mine),
        ])
        // Filtered down to other projects, no project header is left.
        #expect(RemoteAgent.grouped([other, mine], places: places, project: "Shop") == [.remote(other), .remote(mine)])
    }

    @MainActor @Test func pickerArrowsSkipHeaders() {
        let model = MentionPickerModel()
        let row = PickerItem.remote(RemoteAgent(project: nil, worktree: "W", isBoard: false, agent: BoardMention(name: "A", type: "agent", id: UUID())))
        model.matches = [.header("A"), row, .header("B"), .header("C"), row]
        model.selected = 1
        model.move(by: 1)
        #expect(model.selected == 4)
        model.move(by: 1)
        #expect(model.selected == 4)
        model.move(by: -1)
        #expect(model.selected == 1)
        model.move(by: -1)
        #expect(model.selected == 1)
    }

    /// Commands hand the keys to the terminal; a path at the start of a message isn't one.
    @Test func commandsAreTellFromPaths() {
        #expect(ComposerTextView.isCommand("/model"))
        #expect(ComposerTextView.isCommand("/review 42"))
        #expect(!ComposerTextView.isCommand("/Users/me/file.txt look"))
        #expect(!ComposerTextView.isCommand("/"))
        #expect(!ComposerTextView.isCommand("fix /model"))
    }

    @Test func commandKindComesFromWhereItIsDefined() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let skill = "skill-\(UUID().uuidString.prefix(8))", command = "command-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".claude/skills/\(skill)"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".claude/commands"), withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent(".claude/commands/\(command).md"))
        let commands = ClaudeCode().commands(in: folder.path)
        #expect(commands.first { $0.name == "model" }?.kind == .builtin)
        #expect(commands.first { $0.name == skill }?.kind == .skill)
        #expect(commands.first { $0.name == command }?.kind == .command)
        #expect(PickerItem.command(commands.first { $0.name == skill }!).cardIcon == .symbol("sparkles", color: Theme.Hex.inkMuted))
    }
}

@MainActor
struct ComposerPasteTests {
    private func pasteboard(_ fill: (NSPasteboard) -> Void) -> NSPasteboard {
        let board = NSPasteboard(name: .init("test-\(UUID().uuidString)"))
        board.clearContents()
        fill(board)
        return board
    }

    @Test func aPictureAloneIsAttached() {
        let board = pasteboard { $0.setData(Data([0x89, 0x50, 0x4E, 0x47]), forType: .png) }
        #expect(AgentStore.attachments(on: board) == [.data(Data([0x89, 0x50, 0x4E, 0x47]))])
        #expect(AgentStore.takesAttachment(from: board))
    }

    @Test func copiedFilesAreAttachedEvenWithTheirNames() {
        let url = URL(fileURLWithPath: "/tmp/shot.png")
        let board = pasteboard { $0.writeObjects([url as NSURL]); $0.setString("shot.png", forType: .string) }
        #expect(AgentStore.attachments(on: board) == [.file(url)])
        #expect(AgentStore.takesAttachment(from: board))
    }

    @Test func textStaysText() {
        #expect(!AgentStore.takesAttachment(from: pasteboard { $0.setString("hello", forType: .string) }))
        // A picture copied with its text (a web page) pastes the text.
        let both = pasteboard { $0.setData(Data([1]), forType: .png); $0.setString("caption", forType: .string) }
        #expect(!AgentStore.takesAttachment(from: both))
    }
}
