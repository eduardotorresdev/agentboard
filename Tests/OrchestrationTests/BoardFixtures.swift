import AgentRuntime
import Connections
import Foundation
import Testing
@testable import Orchestration

/// Writes the JSON of this module's wire types, and a database written by `CardDatabase`, to
/// `core/fixtures/orchestration`, where the Rust core's tests check that it decodes and encodes
/// them the same way (docs/hosts.md).
struct BoardFixtures {
    private static let ids = (1...9).map { UUID(uuidString: "0000000\($0)-ABCD-4EF0-8A1B-00000000000\($0)")! }
    private static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("core/fixtures/orchestration")
    /// One request per intent in docs/bus.md (steps 1 and 2), with the arguments it reads.
    static let intents: [(intent: String, args: IntentArgs)] = [
        ("worktree.list", IntentArgs(project: "/Users/me/shop", origin: "git@github.com:me/shop.git")),
        ("worktree.check", IntentArgs(project: "/Users/me/shop", name: "Fix login", branch: "fix-login")),
        ("worktree.create", IntentArgs(project: "/Users/me/shop", origin: "git@github.com:me/shop.git", branch: "fix-login", base: "main")),
        ("worktree.remove", IntentArgs(project: "/Users/me/shop", worktree: "/Users/me/shop-fix", force: true)),
        ("worktree.pendingWork", IntentArgs(worktree: "/Users/me/shop-fix")),
        ("git.status", IntentArgs(worktree: "/Users/me/shop", files: true)),
        ("git.pull", IntentArgs(worktree: "/Users/me/shop")),
        ("git.commitAndPush", IntentArgs(worktree: "/Users/me/shop", message: "Fix the login")),
        ("fs.list", IntentArgs(path: "/Users/me/shop", depth: 1)),
        ("fs.stat", IntentArgs(paths: ["/Users/me/shop/a.txt", "/Users/me/shop/gone"])),
        ("fs.read", IntentArgs(path: "/Users/me/shop/a.txt", range: IntentRange(offset: 4, length: 8))),
        ("fs.write", IntentArgs(path: "/Users/me/shop/a.txt", data: Data("hi".utf8))),
        ("fs.index", IntentArgs(path: "/Users/me/shop")),
        ("media.get", IntentArgs(hash: "a.png")),
    ]

    private static let date = Date(timeIntervalSinceReferenceDate: 784_111_222.5)

    private static var agent: AgentRecord {
        AgentRecord(id: ids[0], worktree: "/work/tree", providerID: "claude", name: "Ada", frame: CGRect(x: 12.5, y: -40, width: 640, height: 420),
                    organization: ids[7], orchestrates: true, conversation: ids[8])
    }
    private static var runner: AgentRecord {
        AgentRecord(id: ids[1], worktree: "/work/tree", providerID: AgentRecord.runnerProviderID, name: "web",
                    frame: CGRect(x: 716.5, y: -40, width: 600, height: 340),
                    runner: RunnerSpec(command: "npm run dev", directory: "/work/tree/app", owner: ids[0]))
    }
    private static var plain: AgentRecord {
        AgentRecord(id: ids[2], worktree: "/work/tree", providerID: "codex", name: "Bob", frame: CGRect(x: 0, y: 500, width: 640, height: 420))
    }
    private static var sketch: SketchItem {
        SketchItem(id: ids[6], worktree: "/work/tree", kind: .arrow, points: [CGPoint(x: 10.5, y: -4), CGPoint(x: 300, y: 120)], color: "accent",
                   width: 3, text: "next “step”", z: 2, organization: ids[7], rotation: 0.5, fill: "semi", dash: "dashed", start: ids[0],
                   end: ids[3], group: ids[8], locked: true)
    }
    private static var stroke: SketchItem {
        SketchItem(id: ids[5], worktree: "/work/tree", kind: .pen, points: [CGPoint(x: 0, y: 0), CGPoint(x: 4.25, y: 2), CGPoint(x: 9, y: 7)])
    }
    private static var postIt: PostItRecord {
        PostItRecord(id: ids[3], worktree: "/work/tree", name: "Plan", frame: CGRect(x: 10, y: 20, width: 340, height: 320),
                     text: "# Plan\n\n- “first”\n- second ✅", editor: ids[0], editorName: "Ada", edited: date, organization: ids[7])
    }
    private static var emptyPostIt: PostItRecord {
        PostItRecord(id: ids[4], worktree: "/work/tree", name: "Post-it", frame: CGRect(x: 400, y: 20, width: 340, height: 320))
    }
    private static var image: ImageRecord {
        ImageRecord(id: ids[5], worktree: "/work/tree", name: "Login screen", frame: CGRect(x: 1, y: 2, width: 480, height: 302),
                    file: "0000000A-ABCD-4EF0-8A1B-00000000000A.png", pixelSize: CGSize(width: 1280, height: 720), organization: ids[7])
    }
    private static var video: ImageRecord {
        ImageRecord(id: ids[6], worktree: "/work/tree", name: "Signup flow", frame: CGRect(x: 1, y: 400, width: 480, height: 302),
                    file: "0000000B-ABCD-4EF0-8A1B-00000000000B.mp4", pixelSize: CGSize(width: 1920, height: 1080), duration: 12.25)
    }
    private static var fileTree: FileTreeRecord {
        FileTreeRecord(id: ids[8], worktree: "/work/tree", name: "Files", frame: CGRect(x: -1100, y: 0.5, width: 1040, height: 680), organization: ids[7])
    }
    private static var bareFileTree: FileTreeRecord {
        FileTreeRecord(id: ids[6], worktree: "/work/tree", name: "Files 2", frame: CGRect(x: 0, y: 800, width: 1040, height: 680))
    }
    private static var chat: ChatRecord {
        ChatRecord(id: ids[3], worktree: "/work/tree", name: "Chat", frame: CGRect(x: 0, y: 900.5, width: 560, height: 680), organization: ids[7])
    }
    private static var chatMessage: ChatMessage {
        ChatMessage(id: ids[4], chat: ids[3], agent: ids[0], mine: false, text: "Done: “all” tests pass ✅", time: date, suggestions: ["Ship it", "Wait"])
    }
    private static var eventSource: EventSourceRecord {
        let rule = EventRule(instruction: "Note “urgent” ones", action: .notify, windowStart: 540, windowEnd: 1080, perHour: 3)
        var source = EventSourceRecord(id: ids[3], worktree: "/work/tree", name: "Inbox", frame: CGRect(x: 20, y: -300.5, width: 380, height: 340),
                                       organization: ids[7], secret: "whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw",
                                       channels: [EventChannel(id: ids[4], key: "general", title: "General", rules: [ids[0]: rule])],
                                       history: [EventLogEntry(date: date, channel: "General", summary: "lunch at noon?", deliveredTo: ["Ada"],
                                                               error: "Bob isn't running; it gets the event once it is.")],
                                       todayCount: 4)
        source.url = "http://127.0.0.1:4242/hooks/00000004-abcd-4ef0-8a1b-000000000004"
        source.rules = [ids[2]: EventRule()]
        source.countDay = "2025-11-07"
        source.lastEvent = date
        source.lastError = "The signature doesn't match."
        return source
    }
    private static var bareEventSource: EventSourceRecord {
        EventSourceRecord(id: ids[5], worktree: "/work/tree", name: "Events", frame: CGRect(x: 0, y: 0, width: 380, height: 340))
    }
    private static var deletedEventSource: EventSourceRecord {
        var source = EventSourceRecord(id: ids[6], worktree: "/work/tree", name: "Old", frame: .zero)
        source.deleted = true
        return source
    }
    private static var lines: [Connection] {
        [Connection(id: ids[7], a: ids[0], b: ids[1], aSide: .right, bSide: .left), Connection(id: ids[8], a: ids[0], b: ids[3], ties: [tie])]
    }
    private static var tie: CableTie { CableTie(id: ids[6], at: CGPoint(x: 640, y: -20)) }
    private static var attention: [AttentionRequest] {
        let questions = [
            AgentQuestion(question: "Which layout?", header: "Layout",
                          options: [.init(label: "Grid", description: "Rows and columns"), .init(label: "List")], multiSelect: true),
            AgentQuestion(question: "Ship it?", options: []),
        ]
        return [
            AttentionRequest(id: ids[0], reason: .turnEnded, since: date, context: "Done:\nall tests pass."),
            AttentionRequest(id: ids[2], reason: .said("Claude needs your permission to use Bash"), since: date, orchestrators: ["Ada"]),
            AttentionRequest(id: ids[1], reason: .waiting, since: date, questions: questions),
        ]
    }
    private static var decisions: [Decision] {
        [
            Decision(id: ids[4], agent: ids[0], worktree: "/work/tree", organization: ids[7], family: "surface", framing: "Validate the invite screen",
                     cards: [Decision.Card(claim: "The screen ended up like this", evidence: .image(before: ids[5], after: ids[6]),
                                           pins: [Decision.Pin(x: 0.25, y: 1, question: "Here?")]),
                             Decision.Card(claim: "Only after", evidence: .image(before: nil, after: ids[6]), reference: "Against the old one")],
                     ask: .validation(question: "Can it stay?"), verified: ["Opened it"], since: date),
            Decision(id: ids[5], agent: ids[0], worktree: "/work/tree", family: "foundation", framing: "Choose the path",
                     cards: [Decision.Card(claim: "The path", evidence: .diagram(svg: "<svg viewBox=\"0 0 9 9\"/>"), reference: "Before")],
                     ask: .choice(question: "Which?", variants: [Decision.Variant(letter: "A", name: "Core", detail: "Through the core"),
                                                                 Decision.Variant(letter: "B", name: "Direct")]),
                     verified: ["Drew it", "Checked it"], blocking: true, final: true, state: .awaitingEcho, since: date, answer: .useRecommended),
            Decision(id: ids[6], agent: ids[2], worktree: "/work/tree", family: "flow", framing: "Walk the signup",
                     cards: [Decision.Card(claim: "The page", evidence: .browser(id: ids[4]), reference: "r"),
                             Decision.Card(claim: "The clip", evidence: .video(id: ids[6]), reference: "r")],
                     ask: .validation(question: "Good?"), verified: ["Ran it"], state: .closed, since: date,
                     answer: .redirect("Make it shorter"), echo: "Cut a step"),
        ]
    }
    private static var runners: RunnerReport {
        var report = RunnerReport()
        report.stats = [ids[1]: RunnerStats(cpu: 12.5, memory: 104_857_600, processes: 3,
                                            ports: [ListeningPort(port: 3000, exposed: true), ListeningPort(port: 9229, exposed: false)])]
        report.starts = [ids[1]: date]
        report.networkAddress = "192.168.1.20"
        return report
    }

    @Test func writesWireSamples() throws {
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        func write(_ value: some Encodable, _ name: String) throws {
            try encoder.encode(value).write(to: Self.folder.appendingPathComponent(name + ".json"))
        }
        let ids = Self.ids
        let result = ToolResult([.text("Opened “page”"), .image(Data([0, 1, 2, 250, 255]), mimeType: "image/png")], isError: false)
        let element = ElementInfo(id: ids[4], name: "Desktop", kind: "browser", detail: "desktop, 1280 × 720", worktree: "/work/tree",
                                  frame: CGRect(x: 5, y: 6, width: 700, height: 500), organization: ids[7])
        let bare = ElementInfo(id: ids[5], name: "Files", kind: "filetree", detail: nil, worktree: "/work/tree",
                               frame: CGRect(x: 0, y: 0, width: 300, height: 500))
        let group = ImageGroup(id: ids[6], name: "Screens", direction: .vertical, color: "amber", origin: CGPoint(x: 40.5, y: -12), extent: 320, members: [ids[5], ids[4]])
        let requests: [(String, BoardRequest)] = [
            ("addCard", .addCard(Self.agent)),
            ("updateCard", .updateCard(Self.runner)),
            ("removeCard", .removeCard(ids[0])),
            ("connect", .connect(Self.lines[0])),
            ("setTie", .setTie(tie: Self.tie, lines: [ids[7], ids[8]])),
            ("disconnect", .disconnect(ids[7])),
            ("elements", .elements([element, bare])),
            ("open", .open(id: ids[0], cols: 120, rows: 40, start: true)),
            ("restart", .restart(id: ids[1], command: "npm run build")),
            ("restart_as_it_is", .restart(id: ids[1], command: nil)),
            ("startRunner", .startRunner(ids[1])),
            ("stopRunner", .stopRunner(ids[1])),
            ("toolResult", .toolResult(call: ids[8], result: WireToolResult(result))),
            ("toolResult_error", .toolResult(call: ids[8], result: WireToolResult(.error("No browser is connected to you.")))),
            ("addPostIt", .addPostIt(Self.postIt)),
            ("updatePostIt", .updatePostIt(Self.emptyPostIt)),
            ("removePostIt", .removePostIt(ids[3])),
            ("writePostIt", .writePostIt(id: ids[3], text: "rewritten\nby the user")),
            ("addImage", .addImage(Self.image)),
            ("updateImage", .updateImage(Self.video)),
            ("removeImage", .removeImage(ids[5])),
            ("dismissAttention", .dismissAttention(ids[0])),
            ("answerQuestions", .answerQuestions(id: ids[0], answers: ["Which layout?": "Grid"])),
            ("answerQuestions_in_the_terminal", .answerQuestions(id: ids[0], answers: nil)),
            ("deliver", .deliver(from: ids[4], text: "src/main.rs:12 rename this")),
            ("prompt", .prompt(id: ids[0], text: "run the tests")),
            ("deliverHeld", .deliverHeld(ids[0])),
            ("deliver_to_one", .deliver(from: ids[4], text: "1. Area 48, 486, 408, 132", to: ids[0])),
            ("answerDecision_ok", .answerDecision(id: ids[4], answer: .ok)),
            ("answerDecision_option", .answerDecision(id: ids[5], answer: .option("B"))),
            ("answerDecision_useRecommended", .answerDecision(id: ids[5], answer: .useRecommended)),
            ("answerDecision_redirect", .answerDecision(id: ids[6], answer: .redirect("Make it shorter"))),
            ("createProject", .createProject(request: ids[7], name: "shop", clone: nil)),
            ("createProject_clone", .createProject(request: ids[7], name: nil, clone: "git@github.com:owner/shop.git")),
            ("createWorktree", .createWorktree(request: ids[8], project: "/Users/me/agentboard/projects/shop", branch: "fix/login")),
            ("addFileTree", .addFileTree(Self.fileTree)),
            ("updateFileTree", .updateFileTree(Self.bareFileTree)),
            ("removeFileTree", .removeFileTree(ids[8])),
            ("addChat", .addChat(Self.chat)),
            ("updateChat", .updateChat(Self.chat)),
            ("removeChat", .removeChat(ids[3])),
            ("sendChat", .sendChat(chat: ids[3], agent: ids[0], text: "run the tests", files: ["/tmp/log.txt"], group: true, replyTo: ids[4])),
            ("clearChat", .clearChat(chat: ids[3], agent: ids[0])),
            ("importChats", .importChats(chats: [Self.chat], messages: [Self.chatMessage])),
            ("addEventSource", .addEventSource(Self.bareEventSource)),
            ("updateEventSource", .updateEventSource(Self.eventSource)),
            ("removeEventSource", .removeEventSource(ids[3])),
            ("regenerateEventSecret", .regenerateEventSecret(ids[3])),
            ("setEventRule", .setEventRule(source: ids[3], channel: ids[4], agent: ids[0], rule: EventRule(instruction: "Only the boss", perHour: 10))),
            ("setImageGroup", .setImageGroup(group)),
            ("setImageGroup_new", .setImageGroup(ImageGroup(id: ids[6], direction: .horizontal, members: [ids[5]]))),
            ("removeImageGroup", .removeImageGroup(ids[6])),
            ("setSketch", .setSketch(Self.sketch)),
            ("removeSketches", .removeSketches([ids[6], ids[5]])),
            ("watchRunners", .watchRunners([ids[1], ids[3]])),
            ("wantMedia", .wantMedia(["a.png"])),
            ("intent_fs.write_piece", .intent(id: ids[7], intent: "fs.write",
                                              args: IntentArgs(path: "/Users/me/shop/a.bin", data: Data("lo".utf8), offset: 2, size: 4))),
        ] + Self.intents.map { ("intent_" + $0.intent, BoardRequest.intent(id: ids[7], intent: $0.intent, args: $0.args)) }
        for (name, request) in requests { try write(request, "request_" + name) }
        let message = Message(id: ids[8], from: ids[0], to: ids[2], text: "Run the tests", date: Self.date)
        let events: [(String, BoardEvent)] = [
            ("cardAdded", .cardAdded(Self.runner)),
            ("cardUpdated", .cardUpdated(Self.agent)),
            ("cardRemoved", .cardRemoved(ids[1])),
            ("connections", .connections(Self.lines)),
            ("message", .message(message)),
            ("runners", .runners(Self.runners)),
            ("runners_none", .runners(RunnerReport())),
            ("toolCall", .toolCall(call: ids[8], name: "browser_click", arguments: Data(#"{"target":"e12"}"#.utf8), caller: ids[0])),
            ("postItAdded", .postItAdded(Self.postIt)),
            ("postItUpdated", .postItUpdated(Self.emptyPostIt)),
            ("postItRemoved", .postItRemoved(ids[3])),
            ("imageAdded", .imageAdded(Self.image)),
            ("imageUpdated", .imageUpdated(Self.video)),
            ("imageRemoved", .imageRemoved(ids[5])),
            ("attention", .attention(Self.attention)),
            ("held", .held(id: ids[0], count: 2)),
            ("promptReturned", .promptReturned(id: ids[0], text: "run the tests", reason: "it exited")),
            ("elements", .elements([element, bare])),
            ("decisions", .decisions(Self.decisions)),
            ("created", .created(request: ids[7], path: "/Users/me/agentboard/projects/shop", error: nil)),
            ("created_refused", .created(request: ids[8], path: nil, error: "“a..b” isn't a valid branch name.")),
            ("fileTreeAdded", .fileTreeAdded(Self.fileTree)),
            ("fileTreeUpdated", .fileTreeUpdated(Self.bareFileTree)),
            ("fileTreeRemoved", .fileTreeRemoved(ids[8])),
            ("chatAdded", .chatAdded(Self.chat)),
            ("chatUpdated", .chatUpdated(Self.chat)),
            ("chatRemoved", .chatRemoved(ids[3])),
            ("chatMessages", .chatMessages([Self.chatMessage])),
            ("chatCleared", .chatCleared(chat: ids[3], agent: ids[0])),
            ("chatTyping", .chatTyping([ChatTyping(chat: ids[3], agent: ids[0])])),
            ("eventSourceAdded", .eventSourceAdded(Self.bareEventSource)),
            ("eventSourceUpdated", .eventSourceUpdated(Self.eventSource)),
            ("eventSourceRemoved", .eventSourceRemoved(ids[3])),
            ("imageGroups", .imageGroups([group])),
            ("sketch", .sketch(Self.stroke)),
            ("sketchesRemoved", .sketchesRemoved([ids[6]])),
            ("progress", .progress(id: ids[7], progress: IntentProgress(step: "cloning", share: 0.5))),
            ("answer_check", .answer(id: ids[7], ok: IntentResult(path: "/Users/me/shop-fix", branch: "fix/login", folder: "/Users/me/shop-fix/login", start: "remote", problem: "open", result: "origin"), error: nil)),
            ("answer_status", .answer(id: ids[7], ok: IntentResult(branch: "main", ahead: 2, behind: 1, changed: 3,
                                                                  files: ["src/a.swift": "M", "new.txt": "U"]), error: nil)),
            ("answer_index", .answer(id: ids[7], ok: IntentResult(paths: ["README.md", "src/a.swift"]), error: nil)),
            ("answer_piece", .answer(id: ids[7], ok: IntentResult(size: 4), error: nil)),
            ("answer_pendingWork", .answer(id: ids[7], ok: IntentResult(changedFiles: 4, unpushedCommits: 1), error: nil)),
            ("answer_list", .answer(id: ids[7], ok: IntentResult(entries: [IntentEntry(name: "src", kind: "folder"), IntentEntry(name: "a.txt", kind: "file", size: 12)]), error: nil)),
            ("answer_media", .answer(id: ids[7], ok: IntentResult(data: Data([0, 1, 250]), localPath: "/data/images/a.png"), error: nil)),
            ("answer_error", .answer(id: ids[7], ok: nil, error: IntentError(code: "failed", message: "fatal: not a git repository"))),
            ("worktrees", .worktrees(project: "/Users/me/shop", worktrees: [IntentWorktree(path: "/Users/me/shop", branch: "main"), IntentWorktree(path: "/Users/me/shop-x", branch: nil)])),
            ("git", .git(worktree: "/Users/me/shop", status: IntentResult(branch: "main", ahead: 0, behind: 0, changed: 1))),
            ("image", .image(file: "a.png", preview: Data([0, 1, 250]), blurHash: "LEHV6nWB2yk8pyo0adR*.7kCMdnj")),
            ("mediaFile", .mediaFile(file: "a.png", data: Data([0, 1, 250]))),
            ("mediaFile_too_large", .mediaFile(file: "a.png", data: nil)),
        ]
        for (name, event) in events { try write(event, "event_" + name) }
        // Protocol 12: after `event_connections`, the next list goes as a delta (one line changed,
        // one gone, one new); a card event goes as a `cards` delta.
        let next = [Connection(id: Self.lines[0].id, a: Self.lines[0].a, b: Self.lines[0].b), Connection(id: ids[6], a: ids[2], b: ids[4])]
        try write(BoardEvent.connections(next), "event_connections_next")
        let deltas = BoardDeltas()
        #expect(deltas.outgoing(BoardEvent.connections(Self.lines).encoded) != nil)
        for (name, event) in [("connections", BoardEvent.connections(next)), ("cards", .cardRemoved(ids[1]))] {
            let delta = try #require(deltas.outgoing(event.encoded))
            let pretty = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: delta), options: [.sortedKeys, .prettyPrinted])
            try pretty.write(to: Self.folder.appendingPathComponent("event_delta_\(name).json"))
        }
        let state = BoardState(cards: [Self.agent, Self.runner, Self.plain], connections: Self.lines, runners: Self.runners,
                               postIts: [Self.postIt, Self.emptyPostIt], attention: Self.attention, images: [Self.image, Self.video],
                               decisions: Self.decisions, elements: [element], fileTrees: [Self.fileTree, Self.bareFileTree],
                               eventSources: [Self.eventSource, Self.bareEventSource], imageGroups: [group],
                               sketches: [Self.stroke, Self.sketch], chats: [Self.chat], chatMessages: [Self.chatMessage])
        try write(state, "state")
        // What a core that predates post-its, attention and images sends.
        var old = BoardState(cards: [Self.plain], connections: [], runners: RunnerReport())
        old.postIts = nil
        old.attention = nil
        old.images = nil
        old.fileTrees = nil
        old.eventSources = nil
        try write(old, "state_of_an_older_core")
    }

    /// Protocol 12: a list goes full once, then as what changed (nothing when nothing did), and a
    /// board turns the delta back into the whole list; a new order goes whole again.
    @Test func deltasComeBackWhole() throws {
        let (core, board) = (BoardDeltas(), BoardDeltas())
        let ids = Self.ids
        let first = BoardEvent.connections(Self.lines).encoded
        #expect(core.outgoing(first) == first)
        #expect(board.incoming(first) == [first])
        #expect(core.outgoing(first) == nil)
        let next = [Connection(id: Self.lines[0].id, a: Self.lines[0].a, b: Self.lines[0].b), Connection(id: ids[6], a: ids[2], b: ids[4])]
        let delta = try #require(core.outgoing(BoardEvent.connections(next).encoded))
        let whole = board.incoming(delta).compactMap { BoardEvent($0) }
        guard case .connections(let lines) = whole.first, whole.count == 1 else { Issue.record("not the whole list"); return }
        #expect(lines == next)
        let reordered = BoardEvent.connections(next.reversed()).encoded
        #expect(core.outgoing(reordered) == reordered)
        let card = try #require(core.outgoing(BoardEvent.cardRemoved(ids[1]).encoded))
        guard case .cardRemoved(let id) = board.incoming(card).compactMap({ BoardEvent($0) }).first else { Issue.record("not a card"); return }
        #expect(id == ids[1])
    }

    /// A database as this core writes it: the Rust core must read the same cards and lines from it.
    @Test func writesADatabase() throws {
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let url = Self.folder.appendingPathComponent("agentboard.sqlite")
        try? FileManager.default.removeItem(at: url)
        let database = try CardDatabase(url: url)
        for card in [Self.agent, Self.runner, Self.plain] { try database.saveAgent(card) }
        for note in [Self.postIt, Self.emptyPostIt] { try database.savePostIt(note) }
        for image in [Self.image, Self.video] { try database.saveImage(image) }
        for tree in [Self.fileTree, Self.bareFileTree] { try database.saveFileTree(tree) }
        for item in [Self.stroke, Self.sketch] { try database.saveSketch(item) }
        try database.saveChat(Self.chat)
        try database.saveChatMessage(Self.chatMessage)
        for source in [Self.eventSource, Self.bareEventSource, Self.deletedEventSource] { try database.saveEventSource(source) }
        try database.saveConnections(Self.lines)
    }

    /// A database the Rust core wrote (its test `a_database_round_trips` leaves one in
    /// `core/target/tmp/rust.sqlite`): this core reads the same records from it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTBOARD_RUST_DATABASE"] != nil))
    func readsADatabaseWrittenByRust() throws {
        let path = try #require(ProcessInfo.processInfo.environment["AGENTBOARD_RUST_DATABASE"])
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("abrust-\(UUID().uuidString.prefix(8)).sqlite")
        try FileManager.default.copyItem(atPath: path, toPath: copy.path)
        defer { try? FileManager.default.removeItem(at: copy) }
        let database = try CardDatabase(url: copy)
        #expect(try database.agents() == [Self.agent, Self.runner, Self.plain])
        #expect(try database.postIts() == [Self.postIt, Self.emptyPostIt])
        #expect(try database.images() == [Self.image, Self.video])
        #expect(try database.fileTrees() == [Self.fileTree, Self.bareFileTree])
        #expect(try database.sketches() == [Self.stroke, Self.sketch])
        #expect(try database.eventSources() == [Self.eventSource, Self.bareEventSource, Self.deletedEventSource])
        #expect(try database.connections() == Self.lines)
        #expect(try database.chats() == [Self.chat])
        #expect(try database.chatMessages() == [Self.chatMessage])
    }
}
