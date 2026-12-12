import Foundation
import TerminalCore
import XCTest
@testable import AgentBoardPhone
@testable import AgentRuntime

final class WireTests: XCTestCase {
    func testCtrlTurnsLettersIntoControlCodes() {
        XCTAssertEqual(ExtraKey.controlled("c"), [0x03])
        XCTAssertEqual(ExtraKey.controlled("C"), [0x03])
        XCTAssertEqual(ExtraKey.controlled("["), [0x1B])
        XCTAssertEqual(ExtraKey.controlled(" "), [0x00])
    }

    func testKeyRowSendsWhatTheProgramAskedFor() {
        let terminal = Terminal(cols: 10, rows: 2)
        XCTAssertEqual(terminal.encode(ExtraKey.up.key!), Array("\u{1b}[A".utf8))
        terminal.feed("\u{1b}[?1h") // application cursor keys
        XCTAssertEqual(terminal.encode(ExtraKey.up.key!), Array("\u{1b}OA".utf8))
        XCTAssertEqual(terminal.encode(ExtraKey.escape.key!), [0x1B])
    }

    /// The Mac's synthesized Codable: `{"case":{"_0":…}}` for unlabelled values.
    func testDecodesBoardEventsAsTheCoreWritesThem() throws {
        let id = UUID()
        let json = #"{"cardAdded":{"_0":{"id":"\#(id.uuidString)","worktree":"/w/p/main","providerID":"claude","name":"A","frame":[[10,20],[600,400]],"organization":"X"}}}"#
        guard case .cardAdded(let card) = try JSONDecoder().decode(BoardUpdate.self, from: Data(json.utf8)) else { return XCTFail() }
        XCTAssertEqual(card.id, id)
        XCTAssertEqual(card.frame, CGRect(x: 10, y: 20, width: 600, height: 400))
        let said = #"{"attention":{"_0":[{"id":"\#(id.uuidString)","reason":{"said":{"_0":"hi"}},"since":0}]}}"#
        guard case .attention(let list) = try JSONDecoder().decode(BoardUpdate.self, from: Data(said.utf8)) else { return XCTFail() }
        XCTAssertEqual(list.first?.reason, .said("hi"))
    }

    func testMovingACardKeepsFieldsThePhoneDoesNotKnow() throws {
        let raw: [String: Any] = ["id": "A", "organization": "O", "frame": [[0, 0], [1, 1]]]
        let sent = try JSONSerialization.jsonObject(with: BoardSay.move(raw, to: CGRect(x: 5, y: 6, width: 7, height: 8))) as! [String: Any]
        let card = (sent["updateCard"] as! [String: Any])["_0"] as! [String: Any]
        XCTAssertEqual(card["organization"] as? String, "O")
        XCTAssertEqual(card["frame"] as? [[Double]], [[5, 6], [7, 8]])
    }

    /// Every answer, redirect included, as the core's shared fixtures have them.
    func testDecisionAnswersAsSwiftEncodesThem() throws {
        let ids = try (5...7).map { try XCTUnwrap(UUID(uuidString: "0000000\($0)-ABCD-4EF0-8A1B-00000000000\($0)")) }
        let sent: [(String, Data)] = [("ok", BoardSay.answerDecision(ids[0], .ok)), ("option", BoardSay.answerDecision(ids[1], .option("B"))),
                                      ("useRecommended", BoardSay.answerDecision(ids[1], .useRecommended)),
                                      ("redirect", BoardSay.answerDecision(ids[2], .redirect("Make it shorter")))]
        for (name, data) in sent {
            let expected = try JSONSerialization.jsonObject(with: fixture("request_answerDecision_" + name)) as? NSDictionary
            XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? NSDictionary, expected, name)
        }
    }

    func testParsesHostWorktreesPerProject() {
        let output = "project app\nworktree /h/agentboard/projects/app\nHEAD 1\nbranch refs/heads/main\n\nworktree /h/w/feat\nHEAD 2\ndetached\n\n\nproject api\nworktree /h/agentboard/projects/api\nbranch refs/heads/dev\n\n"
        let list = AccountCatalog.parse(output)
        XCTAssertEqual(list.map(\.path), ["/h/agentboard/projects/app", "/h/w/feat", "/h/agentboard/projects/api"])
        XCTAssertEqual(list.map(\.project), ["app", "app", "api"])
        XCTAssertEqual(list.map(\.branch), ["main", nil, "dev"])
        // Titled as the Mac's sidebar: never the branch.
        XCTAssertEqual(list.map(\.title), ["Main", "Feat", "Main"])
        var named = list[1]
        named.name = "Login fix"
        XCTAssertEqual(named.title, "Login fix")
    }

    func testGroupsWorktreesByOrganizationThenProjectAcrossHosts() {
        let work = UUID(), home = UUID()
        let browse = Browse(
            organizations: [Organization(id: work, name: "Work"), Organization(id: home, name: "Home", color: 1)],
            worktrees: [
                Worktree(path: "/a/app", branch: "main", project: "app", organization: work, host: "h1"),
                Worktree(path: "/b/app", branch: "main", project: "app", organization: work, host: "h2"),
                Worktree(path: "/a/api", branch: "dev", project: "api", organization: work, host: "h1"),
                Worktree(path: "/a/blog", project: "blog", organization: home, host: "h1"),
                Worktree(path: "/b/loose", project: "loose", host: "h2"),
                Worktree(path: "/b/stray", organization: UUID(), host: "h2"),
            ])
        // A first load (nothing shown yet) orders new projects by name.
        let groups = OrganizationGroup.group(Browse().reconciled(browse))
        XCTAssertEqual(groups.map(\.organization.name), ["Work", "Home", "Default"])
        XCTAssertEqual(groups[0].projects.map(\.name), ["api", "app"])
        // The same branch on two hosts stays two worktrees.
        XCTAssertEqual(groups[0].projects[1].worktrees.map(\.host), ["h1", "h2"])
        XCTAssertEqual(Set(groups[0].projects[1].worktrees.map(\.id)).count, 2)
        XCTAssertEqual(groups[1].projects.map(\.name), ["blog"])
        XCTAssertEqual(groups[2].organization, .local)
        XCTAssertEqual(groups[2].projects.map(\.name), ["loose", "Other folders"])
    }

    func testNewCardNamesAreUnique() {
        XCTAssertEqual(HostLink.unique("Post-it", among: ["post-it", "Post-it 2"]), "Post-it 3")
        XCTAssertEqual(HostLink.unique("npm", among: []), "npm")
    }

    func testAddingARunnerWritesAnAgentRecord() throws {
        let data = BoardSay.addCard(UUID(), worktree: "/w", providerID: "runner", name: "npm", frame: .zero, command: "npm run dev", organization: nil)
        let card = (try JSONSerialization.jsonObject(with: data) as! [String: [String: [String: Any]]])["addCard"]!["_0"]!
        XCTAssertEqual((card["runner"] as? [String: String])?["directory"], "/w")
        XCTAssertNil(card["organization"])
    }

    /// `BoardRequest.writePostIt(id:text:)` as Swift's synthesized Codable writes it.
    func testEditingAPostItWritesItsText() throws {
        let id = UUID()
        let sent = try JSONSerialization.jsonObject(with: BoardSay.writePostIt(id, "# Plan\n- ship")) as! [String: [String: String]]
        XCTAssertEqual(sent, ["writePostIt": ["id": id.uuidString, "text": "# Plan\n- ship"]])
    }

    func testFingerprintIsFiveGroupsOfFour() {
        let print = HostChannel.fingerprint(of: Data(repeating: 0, count: 32))
        XCTAssertEqual(print.split(separator: " ").count, 5)
        XCTAssertTrue(print.split(separator: " ").allSatisfy { $0.count == 4 })
    }

    func testRestartAsSwiftEncodesIt() throws {
        let id = UUID()
        let object = try JSONSerialization.jsonObject(with: BoardSay.restart(id)) as? [String: [String: String]]
        XCTAssertEqual(object, ["restart": ["id": id.uuidString]])
    }

    func testRemoveCardAsSwiftEncodesIt() throws {
        let id = UUID()
        let object = try JSONSerialization.jsonObject(with: BoardSay.removeCard(id)) as? [String: [String: String]]
        XCTAssertEqual(object, ["removeCard": ["_0": id.uuidString]])
    }

    /// The core tells every board but the sender about an add, so the phone shows its own at once.
    @MainActor func testAddedCardsShowWithoutTheCoresEcho() throws {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        link.addAgent(try XCTUnwrap(AgentCatalog.all.first), to: "/w")
        link.addRunner("npm run dev", to: "/w")
        link.addPostIt("plan", to: "/w")
        XCTAssertEqual(link.cards(in: "/w").map { $0.runner == nil }, [true, false])
        XCTAssertEqual(link.postIts.map(\.text), ["plan"])
    }

    /// No catalog (or an empty one): every worktree is in the Mac's own Default organization.
    func testWithoutACatalogEverythingIsInTheLocalOrganization() {
        let groups = OrganizationGroup.group(Browse().reconciled(Browse(organizations: [], worktrees: [
            Worktree(path: "/a/app", project: "app", host: "h1"),
            Worktree(path: "/b/api", project: "api", organization: UUID(), host: "h2"),
        ])))
        XCTAssertEqual(groups.map(\.organization), [.local])
        XCTAssertEqual(groups.first?.organization.id, OrganizationHome.defaultID)
        XCTAssertEqual(groups.first?.projects.map(\.name), ["api", "app"])
    }

    /// Projects and worktrees in the order the Mac's sidebar has them; what it never placed after, by name.
    func testProjectsAndWorktreesFollowTheMacsOrder() {
        let groups = OrganizationGroup.group(Browse(organizations: [], worktrees: [
            Worktree(path: "/a/app", project: "app", host: "h1", position: 1, projectPosition: 1),
            Worktree(path: "/a/app-zed", project: "app", host: "h1", position: 0, projectPosition: 1),
            Worktree(path: "/a/app-new", project: "app", host: "h1", projectPosition: 1),
            Worktree(path: "/b/web", project: "web", host: "h1", position: 0, projectPosition: 0),
            Worktree(path: "/c/api", project: "api", host: "h2"),
        ]))
        XCTAssertEqual(groups.first?.projects.map(\.name), ["web", "app", "api"])
        XCTAssertEqual(groups.first?.projects[1].worktrees.map(\.path), ["/a/app-zed", "/a/app", "/a/app-new"])
    }

    /// A banner for each agent that starts waiting, but not for one already waiting, nor for one
    /// the user sees (its terminal or its board on screen).
    func testTheBannerIsForAgentsThatJustStartedWaitingElsewhere() {
        let a = UUID(), b = UUID(), c = UUID()
        XCTAssertEqual(WaitingBanner.arrived(before: [a], now: [a, b], shown: []), [b])
        XCTAssertEqual(WaitingBanner.arrived(before: [a], now: [a, b], shown: [b]), [])
        XCTAssertEqual(WaitingBanner.arrived(before: [a, b], now: [a], shown: []), [])
        XCTAssertEqual(Set(WaitingBanner.arrived(before: [], now: [b, c], shown: [c])), [b])
    }

    /// A clone's progress comes as the core writes an intent's: git's line rides on the step.
    func testCloneProgressDecodesAsTheCoreWritesIt() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../core/fixtures/orchestration/event_progress.json"))
        guard case .progress(_, let progress) = try JSONDecoder().decode(BoardUpdate.self, from: data) else { return XCTFail("not progress") }
        XCTAssertEqual(progress.step, "cloning")
        let id = UUID()
        let json = #"{"progress":{"id":"\#(id.uuidString)","progress":{"step":"cloning","line":"Receiving objects:  50% (1/2)"}}}"#
        guard case .progress(let got, let line) = try JSONDecoder().decode(BoardUpdate.self, from: Data(json.utf8)) else { return XCTFail("not progress") }
        XCTAssertEqual(got, id)
        XCTAssertEqual(line.line, "Receiving objects:  50% (1/2)")
    }

    /// An agent's questions come with its attention, and are answered as the Mac answers them.
    func testAgentQuestionsDecodeAndAnswerAsTheMacDoes() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../core/fixtures/orchestration/event_attention.json"))
        guard case .attention(let list) = try JSONDecoder().decode(BoardUpdate.self, from: data) else { return XCTFail("not attention") }
        let questions = try XCTUnwrap(list.first { $0.questions != nil }?.questions)
        XCTAssertEqual(questions.map(\.question), ["Which layout?", "Ship it?"])
        XCTAssertEqual(questions[0].header, "Layout")
        XCTAssertTrue(questions[0].multiSelect)
        XCTAssertEqual(questions[0].options.map(\.label), ["Grid", "List"])
        // Checked options in the order shown, then what was written; single: what was written wins.
        XCTAssertEqual(questions[0].answer(picked: ["List", "Grid"], written: " Cards "), "Grid, List, Cards")
        XCTAssertEqual(questions[1].answer(picked: [], written: "  "), nil)
        let single = AgentQuestion(question: "Which?", options: [.init(label: "A"), .init(label: "B")])
        XCTAssertEqual(single.answer(picked: ["B"], written: ""), "B")
        XCTAssertEqual(single.answer(picked: ["B"], written: "Neither"), "Neither")
    }

    /// Answering sends the Mac's request: the answers by question, or none for the terminal.
    func testAnsweringQuestionsSendsTheMacsRequest() throws {
        let id = UUID(uuidString: "00000001-ABCD-4EF0-8A1B-000000000001")!
        for (name, answers) in [("request_answerQuestions", ["Which layout?": "Grid"]), ("request_answerQuestions_in_the_terminal", nil)] as [(String, [String: String]?)] {
            let fixture = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../core/fixtures/orchestration/\(name).json"))
            let sent = try JSONSerialization.jsonObject(with: BoardSay.answerQuestions(id, answers)) as? NSDictionary
            XCTAssertEqual(sent, try JSONSerialization.jsonObject(with: fixture) as? NSDictionary, name)
        }
    }

    /// The canvas card and the full-screen page show one session: each gets its changes whichever
    /// was configured last, and one going away leaves the other live (the page opened straight
    /// from a launch drew nothing, its redraws taken by the card behind it).
    @MainActor func testEveryTerminalShowingASessionRedrawsOnItsChanges() {
        let session = AgentSession(cols: 80, rows: 24)
        let page = MetalTerminalView(), card = MetalTerminalView()
        page.configure(session: session, live: true, zoom: 1, showsCursor: true)
        card.configure(session: session, live: true, zoom: 1, showsCursor: false)
        session.onChange?()
        XCTAssertEqual([page.changes, card.changes], [1, 1])
        card.configure(session: nil, live: false, zoom: 1, showsCursor: false)
        session.onChange?()
        XCTAssertEqual([page.changes, card.changes], [2, 1])
        XCTAssertTrue(session.isObserved)
        page.configure(session: nil, live: false, zoom: 1, showsCursor: false)
        XCTAssertNil(session.onChange)
        XCTAssertFalse(session.isObserved)
    }

    /// Making projects and worktrees: the requests as the Mac's core reads them, and its answer.
    func testCreatingSpeaksTheCoresFixtures() throws {
        func fixture(_ name: String) throws -> Data {
            try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../core/fixtures/orchestration/\(name).json"))
        }
        let project = UUID(uuidString: "00000008-ABCD-4EF0-8A1B-000000000008")!
        let worktree = UUID(uuidString: "00000009-ABCD-4EF0-8A1B-000000000009")!
        for (name, sent) in [("request_createProject", BoardSay.createProject(project, name: "shop", clone: nil)),
                             ("request_createProject_clone", BoardSay.createProject(project, name: nil, clone: "git@github.com:owner/shop.git")),
                             ("request_createWorktree", BoardSay.createWorktree(worktree, project: "/Users/me/agentboard/projects/shop", branch: "fix/login"))] {
            XCTAssertEqual(try JSONSerialization.jsonObject(with: sent) as? NSDictionary,
                           try JSONSerialization.jsonObject(with: fixture(name)) as? NSDictionary, name)
        }
        guard case .created(project, "/Users/me/agentboard/projects/shop", nil) = try JSONDecoder().decode(BoardUpdate.self, from: fixture("event_created")) else { return XCTFail("created") }
        guard case .created(worktree, nil, let error?) = try JSONDecoder().decode(BoardUpdate.self, from: fixture("event_created_refused")) else { return XCTFail("refused") }
        XCTAssertTrue(error.contains("a..b"))
    }

    /// A decision's cards come with it: a diagram's SVG, an image's ids, a reference; the
    /// diagram draws on the phone with the shared renderer, arrowhead included.
    func testDecisionCardsDecodeAndTheirDiagramDraws() throws {
        let svg = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../core/fixtures/diagrams/guide.svg"), encoding: .utf8)
        let id = UUID(), after = UUID()
        let json: [String: Any] = ["decisions": ["_0": [[
            "id": id.uuidString, "agent": id.uuidString, "framing": "Validate", "state": "open",
            "ask": ["validation": ["question": "Ship?"]],
            "cards": [["claim": "Flow", "evidence": ["diagram": ["svg": svg, "before": svg]], "reference": "Why", "pins": []],
                      ["claim": "Screen", "evidence": ["image": ["after": after.uuidString]], "pins": []],
                      ["claim": "Page", "evidence": ["browser": ["id": after.uuidString]], "pins": []]],
        ]]]]
        let data = try JSONSerialization.data(withJSONObject: json)
        guard case .decisions(let list) = try JSONDecoder().decode(BoardUpdate.self, from: data) else { return XCTFail("not decisions") }
        let cards = try XCTUnwrap(list.first?.cards)
        XCTAssertEqual(cards.map(\.claim), ["Flow", "Screen", "Page"])
        XCTAssertEqual(cards[0].evidence.diagram?.svg, svg)
        XCTAssertEqual(cards[0].evidence.diagram?.before, svg)
        XCTAssertEqual(cards[0].reference, "Why")
        XCTAssertEqual(cards[1].evidence.image?.after, after)
        XCTAssertNil(cards[2].evidence.image ?? nil)
        XCTAssertNil(cards[2].evidence.diagram)

        // Drawn at 3x on iOS: the arrowhead's dark pixels sit just before the right box.
        let image = try XCTUnwrap(try SVGDiagram(svg).image(size: CGSize(width: 320, height: 120), scale: 3))
        let pixels = try XCTUnwrap(image.dataProvider?.data as Data?)
        let row = Int(57.5 * 3), column = 200 * 3, offset = row * image.bytesPerRow + column * 4
        XCTAssertLessThan(Int(pixels[offset]), 80)
        XCTAssertGreaterThan(Int(pixels[offset + 3]), 200)
    }

    /// An agent is on the open board when its folder and host are the board's; any other board, or none, isn't.
    func testAnAgentIsOnTheOpenBoardOnlyWhenFolderAndHostMatch() {
        let board = Worktree(path: "/w/phone-test-a", host: "abc")
        XCTAssertTrue(WaitingBanner.onBoard(card: "/w/phone-test-a", host: "ABC", board))
        XCTAssertFalse(WaitingBanner.onBoard(card: "/w/phone-test-b", host: "abc", board))
        XCTAssertFalse(WaitingBanner.onBoard(card: "/w/phone-test-a", host: "other", board))
        XCTAssertFalse(WaitingBanner.onBoard(card: "/w/phone-test-a", host: "abc", nil))
    }

    /// The answer in words, as the Mac's `Decision.title(of:)` says it.
    func testADecisionNamesItsAnswersAsTheMacDoes() {
        let id = UUID()
        let choice = Decision(id: id, agent: id, framing: "f", ask: .choice(question: "Which?", variants: [.init(letter: "A", name: "List"), .init(letter: "B", name: "Grid")]), state: .open)
        XCTAssertEqual([.ok, .option("B"), .useRecommended, .redirect("x")].map(choice.title(of:)), ["OK", "B - Grid", "Use Recommended", "Redirect"])
    }

    private static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../core/fixtures/orchestration")

    private func fixture(_ name: String) throws -> Data { try Data(contentsOf: Self.fixtures.appendingPathComponent(name + ".json")) }

    /// What the core sends of sketches, picture groups and file trees, from its shared fixtures.
    func testSketchesGroupsAndFileTreesDecodeFromTheCoresFixtures() throws {
        let state = try JSONDecoder().decode(BoardSnapshot.self, from: fixture("state"))
        XCTAssertEqual(state.sketches?.map(\.kind), [.pen, .arrow])
        XCTAssertEqual(state.sketches?.first?.points, [CGPoint(x: 0, y: 0), CGPoint(x: 4.25, y: 2), CGPoint(x: 9, y: 7)])
        XCTAssertEqual(state.sketches?.last?.dash, "dashed")
        XCTAssertEqual(state.sketches?.last?.locked, true)
        XCTAssertEqual(state.sketches?.first?.organizationID, OrganizationHome.defaultID)
        XCTAssertNotEqual(state.sketches?.last?.organizationID, OrganizationHome.defaultID)
        XCTAssertEqual(state.imageGroups?.first?.direction, .vertical)
        XCTAssertEqual(state.imageGroups?.first?.origin, CGPoint(x: 40.5, y: -12))
        XCTAssertEqual(state.imageGroups?.first?.extent, 320)
        XCTAssertEqual(state.imageGroups?.first?.members.count, 2)
        XCTAssertEqual(state.fileTrees?.map(\.name), ["Files", "Files 2"])
        XCTAssertEqual(state.fileTrees?.first?.frame, CGRect(x: -1100, y: 0.5, width: 1040, height: 680))
        XCTAssertEqual(state.eventSources?.map(\.name), ["Inbox", "Events"])
        // A core that predates them leaves them out.
        let older = try JSONDecoder().decode(BoardSnapshot.self, from: fixture("state_of_an_older_core"))
        XCTAssertNil(older.sketches)
        XCTAssertNil(older.imageGroups)
        XCTAssertNil(older.fileTrees)
        XCTAssertNil(older.eventSources)
    }

    @MainActor func testTheLinkKeepsWhatTheCoreSendsOfSketchesGroupsAndFileTrees() throws {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        link.serviced(try fixture("event_sketch"))
        link.serviced(try fixture("event_sketch"))
        XCTAssertEqual(link.sketches.count, 1, "the same id replaces")
        link.serviced(try fixture("event_imageGroups"))
        XCTAssertEqual(link.imageGroups.map(\.name), ["Screens"])
        link.serviced(try fixture("event_fileTreeAdded"))
        link.serviced(try fixture("event_fileTreeUpdated"))
        XCTAssertEqual(link.fileTrees.count, 2)
        link.serviced(try fixture("event_fileTreeRemoved"))
        XCTAssertEqual(link.fileTrees.map(\.name), ["Files 2"])
        XCTAssertEqual(try JSONDecoder().decode(BoardCache.self, from: JSONEncoder().encode(link.cache)), link.cache)
        XCTAssertEqual(link.cache.sketches, link.sketches)
        let drawn = try XCTUnwrap(link.sketches.first?.id)
        link.serviced(try JSONSerialization.data(withJSONObject: ["sketchesRemoved": ["_0": [UUID().uuidString, drawn.uuidString]]]))
        XCTAssertTrue(link.sketches.isEmpty, "removes by id")
    }

    /// The core lists file trees only as records, never among the elements: their tiles come from the records.
    @MainActor func testFileTreesDrawFromTheirRecordsAlone() throws {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        let org = try XCTUnwrap(UUID(uuidString: "00000008-ABCD-4EF0-8A1B-000000000008"))
        link.serviced(try fixture("event_fileTreeAdded"))      // "Files", in `org`
        link.serviced(try fixture("event_fileTreeUpdated"))    // "Files 2", in the default organization
        XCTAssertTrue(link.elements.isEmpty)
        XCTAssertEqual(link.tiles(in: "/work/tree", organization: org).map(\.name), ["Files"])
        XCTAssertEqual(link.tiles(in: "/work/tree", organization: nil).map(\.name), ["Files 2"])
        XCTAssertTrue(link.tiles(in: "/elsewhere", organization: org).isEmpty)
        let tile = try XCTUnwrap(link.tiles(in: "/work/tree", organization: nil).first)
        XCTAssertEqual(tile.kind, "filetree")
        XCTAssertEqual(tile.frame, CGRect(x: 0, y: 800, width: 1040, height: 680))
        var moved = try XCTUnwrap(link.fileTrees.first { $0.id == tile.id })
        moved.name = "Renamed"
        link.serviced(try JSONSerialization.data(withJSONObject: ["fileTreeUpdated": ["_0": try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(moved)))]]))
        XCTAssertEqual(link.tiles(in: "/work/tree", organization: nil).map(\.name), ["Renamed"])
        link.serviced(try fixture("event_fileTreeRemoved"))    // "Files"
        XCTAssertTrue(link.tiles(in: "/work/tree", organization: org).isEmpty)
    }

    /// A file tree's record, newer than any element of its id, decides its tile.
    @MainActor func testAFileTreeRecordWinsOverAnElementOfTheSameId() throws {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        link.serviced(try fixture("event_fileTreeUpdated"))    // "Files 2" at y 800
        let id = try XCTUnwrap(link.fileTrees.first?.id)
        let old = ["elements": ["_0": [["id": id.uuidString, "name": "Old", "kind": "filetree", "worktree": "/work/tree", "frame": [[0, 0], [1, 1]]]]]]
        link.serviced(try JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(link.elements.count, 1)
        XCTAssertEqual(link.tiles(in: "/work/tree", organization: nil).map(\.name), ["Files 2"])
    }

    /// An event source as the Mac writes it (dates in Swift's own encoding), and one with nothing but its place.
    func testEventSourcesDecodeAndDrawFromTheirRecords() throws {
        let id = UUID(), channel = UUID()
        let full: [String: Any] = ["id": id.uuidString, "worktree": "/w", "name": "Hooks", "frame": [[0, 0], [380, 340]],
            "secret": "whsec_x", "url": "http://127.0.0.1:1/e", "channels": [["id": channel.uuidString, "key": "chat", "title": "Chat", "rules": [String: String]()]],
            "history": [["date": 784111222.5, "channel": "chat", "summary": "hi", "deliveredTo": ["Claude"], "error": "late"]],
            "todayCount": 3, "countDay": "2026-12-05", "lastEvent": 784111222.5, "lastError": "bad"]
        let source = try JSONDecoder().decode(EventSourceRecord.self, from: JSONSerialization.data(withJSONObject: full))
        XCTAssertEqual(source.channels?.map(\.key), ["chat"])
        XCTAssertEqual(source.history?.first?.date, Date(timeIntervalSinceReferenceDate: 784111222.5))
        XCTAssertEqual(source.history?.first?.deliveredTo, ["Claude"])
        XCTAssertEqual(source.history?.first?.error, "late")
        XCTAssertEqual([source.secret, source.countDay, source.lastError], ["whsec_x", "2026-12-05", "bad"])
        XCTAssertEqual(source.todayCount, 3)
        XCTAssertEqual(source.lastEvent, Date(timeIntervalSinceReferenceDate: 784111222.5))
        let bare = try JSONDecoder().decode(EventSourceRecord.self, from: JSONSerialization.data(withJSONObject:
            ["id": UUID().uuidString, "worktree": "/w", "name": "Bare", "frame": [[0, 0], [1, 1]]]))
        XCTAssertNil(bare.secret)
        XCTAssertNil(bare.channels)
        XCTAssertNil(bare.history)
        // The core lists a source only as a record: its tile comes from it, and elements of its id or its channel's give way.
        let listed = [Element(id: channel, name: "old", kind: "eventchannel", detail: nil, worktree: "/w", frame: .zero),
                      Element(id: id, name: "older", kind: "eventchannel", detail: nil, worktree: "/w", frame: .zero),
                      Element(id: UUID(), name: "other", kind: "eventchannel", detail: nil, worktree: "/w", frame: .zero)]
        let tiles = HostLink.tiles(elements: listed, fileTrees: [], eventSources: [source, bare], in: "/w", organization: nil)
        XCTAssertEqual(tiles.map(\.name), ["other", "Hooks", "Bare"])
        XCTAssertEqual(tiles.last?.kind, "eventchannel")
    }

    func testACacheSavedBeforeSketchesStillLoads() throws {
        let old = try JSONSerialization.data(withJSONObject: ["cards": [], "lines": [], "postIts": [], "media": [], "elements": [], "statuses": []])
        let cache = try JSONDecoder().decode(BoardCache.self, from: old)
        XCTAssertEqual(cache.sketches, [])
        XCTAssertEqual(cache.fileTrees, [])
    }

    /// A file tree is changed with the records the core sends; its tile is the element of the same id.
    func testFileTreeRequestsAsTheCoreWritesThem() throws {
        let state = try JSONDecoder().decode(BoardSnapshot.self, from: fixture("state"))
        let tree = try XCTUnwrap(state.fileTrees?.last)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: BoardSay.updateFileTree(tree)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: fixture("request_updateFileTree")) as? NSDictionary)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: BoardSay.removeFileTree(tree.id)) as? [String: [String: String]],
                       ["removeFileTree": ["_0": tree.id.uuidString]])
    }

    func testWhichElementsTheCanvasShowsATileFor() {
        func element(_ kind: String, relay: Bool? = nil, organization: UUID? = nil) -> Element {
            Element(id: UUID(), name: "e", kind: kind, detail: nil, worktree: "/w", frame: .zero, organization: organization, relay: relay)
        }
        XCTAssertEqual(["browser", "simulator", "chat", "filetree", "eventchannel", "agent", "postit"].map { element($0).tiled },
                       [true, true, true, true, true, false, false])
        XCTAssertTrue(element("agent", relay: true).tiled)
        let org = UUID()
        XCTAssertTrue(element("chat").isOn(organization: org), "no organization: every board")
        XCTAssertTrue(element("chat", organization: org).isOn(organization: org))
        XCTAssertFalse(element("chat", organization: org).isOn(organization: nil))
        XCTAssertTrue(element("chat", organization: OrganizationHome.defaultID).isOn(organization: nil))
    }

    func testRunnerRequestsAsSwiftEncodesThem() throws {
        let id = try XCTUnwrap(UUID(uuidString: "00000002-ABCD-4EF0-8A1B-000000000002"))
        for (name, sent) in [("startRunner", BoardSay.startRunner(id)), ("stopRunner", BoardSay.stopRunner(id))] {
            let expected = try JSONSerialization.jsonObject(with: fixture("request_" + name)) as? [String: [String: String]]
            XCTAssertEqual(try JSONSerialization.jsonObject(with: sent) as? [String: [String: String]], expected, name)
        }
    }

    func testRunnerReportsDecodeFromTheCoresFixtures() throws {
        let id = try XCTUnwrap(UUID(uuidString: "00000002-ABCD-4EF0-8A1B-000000000002"))
        guard case .runners(let report) = try JSONDecoder().decode(BoardUpdate.self, from: fixture("event_runners")) else { return XCTFail() }
        XCTAssertEqual(report.networkAddress, "192.168.1.20")
        XCTAssertEqual(report.starts[id], Date(timeIntervalSinceReferenceDate: 784111222.5))
        XCTAssertEqual(report.stats[id]?.cpu, 12.5)
        XCTAssertEqual(report.stats[id]?.ports.map(\.port), [3000, 9229])
        guard case .runners(let none) = try JSONDecoder().decode(BoardUpdate.self, from: fixture("event_runners_none")) else { return XCTFail() }
        XCTAssertTrue(none.stats.isEmpty)
        XCTAssertNil(none.networkAddress)
        let state = try JSONDecoder().decode(BoardSnapshot.self, from: fixture("state"))
        XCTAssertEqual(state.runners, report)
        XCTAssertNotNil(try JSONDecoder().decode(BoardSnapshot.self, from: fixture("state_of_an_older_core")).runners)
    }

    /// The phone isn't the host: only ports open to other devices open, at the network address.
    func testRunnerStripShowsWhatTheMacShows() throws {
        let report = try JSONDecoder().decode(BoardSnapshot.self, from: fixture("state")).runners
        let stats = try XCTUnwrap(report?.stats.values.first)
        let chips = RunnerStrip.chips(stats.ports, network: report?.networkAddress)
        XCTAssertEqual(chips.map(\.label), ["192.168.1.20:3000", "localhost:9229"])
        XCTAssertEqual(chips.map(\.url?.absoluteString), ["http://192.168.1.20:3000", nil])
        XCTAssertEqual(RunnerStrip.metrics(SessionStatus(state: .running, processID: nil, exitCode: nil), stats: stats).text, "12.5% CPU · 100 MB")
        XCTAssertEqual(RunnerStrip.metrics(SessionStatus(state: .exited, processID: nil, exitCode: 2), stats: nil).text, "Exited with code 2")
        XCTAssertTrue(RunnerStrip.metrics(SessionStatus(state: .exited, processID: nil, exitCode: 2), stats: nil).attention)
        XCTAssertEqual(RunnerStrip.metrics(SessionStatus(state: .exited, processID: nil, exitCode: 0), stats: nil).text, "Finished")
        XCTAssertEqual(RunnerStrip.metrics(nil, stats: nil).text, "Stopped")
    }

    /// Everything the Mac's `Decision` carries: family, variant details, pins, verified, final,
    /// the answer (redirect included) and the echo, from the core's shared fixture.
    func testDecisionsDecodeEverythingTheMacShows() throws {
        guard case .decisions(let list) = try JSONDecoder().decode(BoardUpdate.self, from: fixture("event_decisions")) else { return XCTFail() }
        XCTAssertEqual(list.map(\.blocking), [false, true, false])
        XCTAssertEqual(list.map(\.answered), [false, true, true])
        XCTAssertEqual(list.map(\.answer), [nil, .useRecommended, .redirect("Make it shorter")])
        XCTAssertEqual(list.map(\.state), [.open, .awaitingEcho, .closed])
        XCTAssertEqual(list.map(\.family), ["surface", "foundation", "flow"])
        XCTAssertEqual(list.map(\.final), [false, true, false])
        XCTAssertEqual(list.map(\.verified), [["Opened it"], ["Drew it", "Checked it"], ["Ran it"]])
        XCTAssertEqual(list.map(\.echo), [nil, nil, "Cut a step"])
        XCTAssertEqual(list[0].cards[0].pins, [Decision.Pin(x: 0.25, y: 1, question: "Here?")])
        XCTAssertNotNil(list[0].cards[0].evidence.image?.before)
        XCTAssertEqual(list[1].ask.variants.map(\.detail), ["Through the core", nil])
        XCTAssertEqual(list[1].ask.variants.map(\.title), ["A - Core", "B - Direct"])
        XCTAssertEqual(list[2].cards.map { $0.evidence.browser?.id ?? $0.evidence.video?.id }.compactMap { $0?.uuidString },
                       ["00000005-ABCD-4EF0-8A1B-000000000005", "00000007-ABCD-4EF0-8A1B-000000000007"])
    }

    /// As the Mac's store: a closed decision with an echo stays a while so the echo shows, then
    /// goes; one closed without an echo goes at once.
    @MainActor func testClosedDecisionsStayForTheirEcho() async throws {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        link.echoLinger = 50_000_000
        link.serviced(try fixture("event_decisions"))
        let closed = try XCTUnwrap(link.decisions.first { $0.state == .closed })
        XCTAssertEqual(closed.echo, "Cut a step")
        XCTAssertEqual(link.decisionSequence(of: closed.agent)?.shown.echo, "Cut a step")
        XCTAssertEqual(link.decisionSequence(of: closed.agent)?.isWaiting, false)
        // The next list no longer has it: it lingers until its time is up.
        link.serviced(try JSONSerialization.data(withJSONObject: ["decisions": ["_0": [Any]()]]))
        XCTAssertEqual(link.decisions.map(\.id), [closed.id])
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(link.decisions.isEmpty)
        // Closed without an echo: nothing to read, so nothing kept.
        let quiet: [String: Any] = ["id": UUID().uuidString, "agent": UUID().uuidString, "framing": "f", "state": "closed",
                                    "ask": ["validation": ["question": "Ship?"]]]
        link.serviced(try JSONSerialization.data(withJSONObject: ["decisions": ["_0": [quiet]]]))
        XCTAssertTrue(link.decisions.isEmpty)
    }

    /// As the Mac's 5 s undo: the last answer waits out the window (undo brings the question
    /// back), then goes; with another question waiting it goes at once.
    @MainActor func testTheLastAnswerWaitsFiveSecondsToBeUndone() async throws {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        link.undoTick = 10_000_000
        let agent = UUID(), first = UUID(), second = UUID()
        func decision(_ id: UUID) -> [String: Any] {
            ["id": id.uuidString, "agent": agent.uuidString, "framing": "f", "state": "open", "ask": ["validation": ["question": "Ship?"]]]
        }
        link.serviced(try JSONSerialization.data(withJSONObject: ["decisions": ["_0": [decision(first), decision(second)]]]))
        XCTAssertEqual(link.decisionSequence(of: agent)?.total, 2)
        // Another waits: no window, and the next one shows.
        link.answer(link.decisions[0], .ok)
        XCTAssertNil(link.pendingAnswers[agent])
        XCTAssertEqual(link.decisions[0].answer, .ok)
        XCTAssertEqual(link.decisionSequence(of: agent)?.shown.id, second)
        XCTAssertEqual(link.decisionSequence(of: agent)?.position, 2)
        // The last one: held for five seconds, still shown.
        link.answer(link.decisions[1], .redirect("Shorter"))
        XCTAssertEqual(link.pendingAnswers[agent], HostLink.PendingAnswer(decision: second, answer: .redirect("Shorter"), secondsLeft: 5))
        XCTAssertNil(link.decisions[1].answer)
        XCTAssertEqual(link.decisionSequence(of: agent)?.shown.id, second)
        link.undoAnswer(of: agent)
        XCTAssertNil(link.pendingAnswers[agent])
        XCTAssertEqual(link.decisionSequence(of: agent)?.isWaiting, true)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(link.decisions[1].answer, "undone: never sent")
        link.answer(link.decisions[1], .redirect("Shorter"))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertLessThan(try XCTUnwrap(link.pendingAnswers[agent]).secondsLeft, 5)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(link.pendingAnswers[agent])
        XCTAssertEqual(link.decisions[1].answer, .redirect("Shorter"))
        // A redirect waits for the agent's echo, so the balloon stays.
        XCTAssertEqual(link.decisionSequence(of: agent)?.isWaiting, false)
    }

    func testCardStatusesFollowTheMacs() {
        XCTAssertEqual(CardStatus.agent(SessionStatus(state: .running, processID: nil, exitCode: nil), waiting: true), .waiting)
        XCTAssertEqual(CardStatus.agent(SessionStatus(state: .exited, processID: nil, exitCode: 1), waiting: true), .crashed)
        XCTAssertEqual(CardStatus.agent(SessionStatus(state: .exited, processID: nil, exitCode: 130), waiting: false), .stopped)
        XCTAssertEqual(CardStatus.runner(nil, running: true), .running)
        XCTAssertEqual(CardStatus.runner(SessionStatus(state: .stopped, processID: nil, exitCode: nil), running: true), .stopped)
        XCTAssertNil(CardStatus.stopped.pill)
    }

    /// As the Mac's `NeedsYouItem.queue`: blocking decisions, then the terminal waits, then
    /// provisional decisions; an agent that only ended its turn shows as its decisions alone.
    @MainActor func testNeedsYouQueuesAsTheMacDoes() throws {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        let ids = (0..<4).map { _ in UUID() }
        func card(_ id: UUID) -> [String: Any] {
            ["id": id.uuidString, "worktree": "/w", "providerID": "claude", "name": "A", "frame": [[0, 0], [1, 1]]]
        }
        func decision(_ agent: UUID, blocking: Bool) -> [String: Any] {
            ["id": UUID().uuidString, "agent": agent.uuidString, "framing": "f", "state": "open", "blocking": blocking,
             "ask": ["validation": ["question": "Ship?"]]]
        }
        func say(_ object: [String: Any]) throws { link.serviced(try JSONSerialization.data(withJSONObject: object)) }
        for id in ids { try say(["cardAdded": ["_0": card(id)]]) }
        try say(["decisions": ["_0": [decision(ids[0], blocking: false), decision(ids[1], blocking: true)]]])
        try say(["attention": ["_0": [["id": ids[0].uuidString, "reason": ["turnEnded": [String: Any]()], "since": 0],
                                      ["id": ids[2].uuidString, "reason": ["waiting": [String: Any]()], "since": 0]]]])
        XCTAssertEqual(link.needsYou.map(\.card.id), [ids[1], ids[2], ids[0]])
        XCTAssertEqual(link.needsYou.map(\.decisions), [true, false, true])
        XCTAssertEqual(link.status(of: try XCTUnwrap(link.cards.first { $0.id == ids[1] })), .stopped)  // no session yet
    }

    /// A worktree with only an element on its board isn't empty.
    @MainActor func testElementsMakeAWorktree() throws {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        link.serviced(try fixture("event_elements"))
        XCTAssertFalse(link.worktrees.isEmpty)
    }
}
