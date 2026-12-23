//! The golden files the Swift tests write (`swift test --filter BoardFixtures`): what crosses
//! the wire, and the database both cores keep the cards in, must be the same from this core.

use std::path::PathBuf;

use connections::{CableTie, Connection, Rect, Side, Size, Uuid};
use orchestration::*;
use serde::{de::DeserializeOwned, Serialize};
use serde_json::Value;

fn folder() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../fixtures/orchestration")
}

/// Whether two JSON values say the same: Swift writes a whole `Double` without its fraction
/// (`640`), which reads back as the same number.
fn same(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(a), Value::Number(b)) => a.as_f64() == b.as_f64(),
        (Value::Array(a), Value::Array(b)) => a.len() == b.len() && a.iter().zip(b).all(|(a, b)| same(a, b)),
        (Value::Object(a), Value::Object(b)) => a.len() == b.len() && a.iter().all(|(key, value)| b.get(key).is_some_and(|other| same(value, other))),
        _ => a == b,
    }
}

/// Decodes the fixture and encodes it again: nothing lost, nothing added.
fn round_trip<T: DeserializeOwned + Serialize>(name: &str) -> T {
    let path = folder().join(format!("{name}.json"));
    let golden: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()))).unwrap();
    let decoded: T = serde_json::from_value(golden.clone()).unwrap_or_else(|error| panic!("{name}: {error}"));
    let encoded = serde_json::to_value(&decoded).unwrap();
    assert!(same(&encoded, &golden), "{name}:\n{encoded:#}\nis not\n{golden:#}");
    decoded
}

fn id(digit: u8) -> Uuid {
    Uuid::parse(&format!("0000000{digit}-ABCD-4EF0-8A1B-00000000000{digit}")).unwrap()
}

fn group() -> ImageGroup {
    ImageGroup { id: id(7), name: "Screens".into(), direction: Direction::Vertical, color: "amber".into(), origin: Some(connections::Point::new(40.5, -12.0)), extent: Some(320.0), members: vec![id(6), id(5)] }
}

const DATE: f64 = 784_111_222.5;

fn agent() -> AgentRecord {
    AgentRecord { organization: Some(id(8)), orchestrates: Some(true), conversation: Some(id(9)), ..AgentRecord::new(id(1), "/work/tree", "claude", "Ada", Rect::new(12.5, -40.0, 640.0, 420.0)) }
}

fn runner() -> AgentRecord {
    let spec = RunnerSpec { command: "npm run dev".into(), directory: "/work/tree/app".into(), owner: Some(id(1)) };
    AgentRecord { runner: Some(spec), ..AgentRecord::new(id(2), "/work/tree", "runner", "web", Rect::new(716.5, -40.0, 600.0, 340.0)) }
}

fn plain() -> AgentRecord {
    AgentRecord::new(id(3), "/work/tree", "codex", "Bob", Rect::new(0.0, 500.0, 640.0, 420.0))
}

fn post_it() -> PostItRecord {
    PostItRecord {
        text: "# Plan\n\n- “first”\n- second ✅".into(),
        editor: Some(id(1)),
        editor_name: "Ada".into(),
        edited: Some(DATE),
        organization: Some(id(8)),
        ..PostItRecord::new(id(4), "/work/tree", "Plan", Rect::new(10.0, 20.0, 340.0, 320.0))
    }
}

fn empty_post_it() -> PostItRecord {
    PostItRecord::new(id(5), "/work/tree", "Post-it", Rect::new(400.0, 20.0, 340.0, 320.0))
}

fn image() -> ImageRecord {
    ImageRecord {
        id: id(6),
        worktree: "/work/tree".into(),
        name: "Login screen".into(),
        frame: Rect::new(1.0, 2.0, 480.0, 302.0),
        file: "0000000A-ABCD-4EF0-8A1B-00000000000A.png".into(),
        pixel_size: Size::new(1280.0, 720.0),
        organization: Some(id(8)),
        duration: None,
        stack: Vec::new(),
    }
}

fn video() -> ImageRecord {
    ImageRecord {
        id: id(7),
        worktree: "/work/tree".into(),
        name: "Signup flow".into(),
        frame: Rect::new(1.0, 400.0, 480.0, 302.0),
        file: "0000000B-ABCD-4EF0-8A1B-00000000000B.mp4".into(),
        pixel_size: Size::new(1920.0, 1080.0),
        organization: None,
        duration: Some(12.25),
        stack: Vec::new(),
    }
}

fn sketch() -> SketchItem {
    SketchItem {
        id: id(7),
        worktree: "/work/tree".into(),
        kind: SketchKind::Arrow,
        points: vec![[10.5, -4.0], [300.0, 120.0]],
        color: "accent".into(),
        width: 3.0,
        text: "next “step”".into(),
        z: 2.0,
        organization: Some(id(8)),
        rotation: Some(0.5),
        fill: Some("semi".into()),
        dash: Some("dashed".into()),
        start: Some(id(1)),
        end: Some(id(4)),
        group: Some(id(9)),
        locked: Some(true),
    }
}

fn stroke() -> SketchItem {
    SketchItem {
        id: id(6),
        worktree: "/work/tree".into(),
        kind: SketchKind::Pen,
        points: vec![[0.0, 0.0], [4.25, 2.0], [9.0, 7.0]],
        color: "ink".into(),
        width: 3.0,
        text: String::new(),
        z: 0.0,
        organization: None,
        rotation: None,
        fill: None,
        dash: None,
        start: None,
        end: None,
        group: None,
        locked: None,
    }
}

fn file_tree() -> FileTreeRecord {
    FileTreeRecord { id: id(9), worktree: "/work/tree".into(), name: "Files".into(), frame: Rect::new(-1100.0, 0.5, 1040.0, 680.0), organization: Some(id(8)) }
}

fn bare_file_tree() -> FileTreeRecord {
    FileTreeRecord { id: id(7), worktree: "/work/tree".into(), name: "Files 2".into(), frame: Rect::new(0.0, 800.0, 1040.0, 680.0), organization: None }
}

fn event_source() -> EventSourceRecord {
    let rule = EventRule { instruction: "Note “urgent” ones".into(), action: EventAction::Notify, window_start: Some(540), window_end: Some(1080), per_hour: 3 };
    EventSourceRecord {
        organization: Some(id(8)),
        secret: "whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw".into(),
        url: Some("http://127.0.0.1:4242/hooks/00000004-abcd-4ef0-8a1b-000000000004".into()),
        channels: vec![EventChannel { id: id(5), key: "general".into(), title: "General".into(), rules: [(id(1), rule)].into() }],
        rules: [(id(3), EventRule::default())].into(),
        history: vec![EventLogEntry { date: DATE, channel: "General".into(), summary: "lunch at noon?".into(), delivered_to: vec!["Ada".into()], error: Some("Bob isn't running; it gets the event once it is.".into()) }],
        today_count: 4,
        count_day: Some("2025-11-07".into()),
        last_event: Some(DATE),
        last_error: Some("The signature doesn't match.".into()),
        ..EventSourceRecord::new(id(4), "/work/tree", "Inbox", Rect::new(20.0, -300.5, 380.0, 340.0))
    }
}

fn bare_event_source() -> EventSourceRecord {
    EventSourceRecord::new(id(6), "/work/tree", "Events", Rect::new(0.0, 0.0, 380.0, 340.0))
}

fn deleted_event_source() -> EventSourceRecord {
    EventSourceRecord { deleted: Some(true), ..EventSourceRecord::new(id(7), "/work/tree", "Old", Rect::new(0.0, 0.0, 0.0, 0.0)) }
}

fn chat() -> ChatRecord {
    ChatRecord { id: id(4), worktree: "/work/tree".into(), name: "Chat".into(), frame: Rect::new(0.0, 900.5, 560.0, 680.0), organization: Some(id(8)) }
}

fn chat_message() -> ChatMessage {
    ChatMessage { id: id(5), chat: id(4), agent: id(1), mine: false, text: "Done: “all” tests pass ✅".into(), time: DATE, files: vec![], to: vec![], suggestions: vec!["Ship it".into(), "Wait".into()] }
}

fn tie() -> CableTie {
    CableTie { id: id(7), x: 640, y: -20 }
}

fn lines() -> Vec<Connection> {
    vec![Connection { id: id(8), a: id(1), b: id(2), a_side: Some(Side::Right), b_side: Some(Side::Left), ties: vec![] }, Connection { id: id(9), a: id(1), b: id(4), a_side: None, b_side: None, ties: vec![tie()] }]
}

#[test]
fn requests_encode_as_swift_does() {
    let names = [
        "addCard", "updateCard", "removeCard", "connect", "disconnect", "elements", "open", "restart", "restart_as_it_is", "startRunner", "stopRunner", "toolResult", "toolResult_error",
        "addPostIt", "updatePostIt", "removePostIt", "writePostIt", "addImage", "updateImage", "removeImage", "dismissAttention", "answerQuestions", "answerQuestions_in_the_terminal", "deliver",
        "prompt", "deliverHeld", "deliver_to_one", "answerDecision_ok", "answerDecision_option", "answerDecision_useRecommended", "answerDecision_redirect",
        "createProject", "createProject_clone", "createWorktree", "addFileTree", "updateFileTree", "removeFileTree", "setImageGroup", "setImageGroup_new", "removeImageGroup",
        "setSketch", "removeSketches", "intent_worktree.list", "intent_worktree.check", "intent_worktree.create", "intent_worktree.remove",
        "intent_worktree.pendingWork", "intent_git.status", "intent_git.pull", "intent_git.commitAndPush", "intent_fs.list", "intent_fs.stat", "intent_fs.read",
        "intent_fs.write", "intent_media.get", "watchRunners", "wantMedia",
        "intent_fs.write_piece", "intent_fs.index", "addEventSource", "updateEventSource", "removeEventSource", "regenerateEventSecret", "setEventRule",
        "addChat", "updateChat", "removeChat", "sendChat", "clearChat", "importChats", "setTie",
    ];
    let requests: Vec<BoardRequest> = names.iter().map(|name| round_trip(&format!("request_{name}"))).collect();
    let at = |name: &str| names.iter().position(|each| *each == name).unwrap();
    assert_eq!(requests[at("setSketch")], BoardRequest::SetSketch(only(sketch())));
    assert_eq!(requests[at("setTie")], BoardRequest::SetTie { tie: tie(), lines: vec![id(8), id(9)] });
    assert_eq!(requests[at("addChat")], BoardRequest::AddChat(only(chat())));
    assert_eq!(requests[at("removeChat")], BoardRequest::RemoveChat(only(id(4))));
    assert_eq!(requests[at("sendChat")], BoardRequest::SendChat { chat: id(4), agent: id(1), text: "run the tests".into(), files: vec!["/tmp/log.txt".into()], group: true, reply_to: Some(id(5)), now: false });
    assert_eq!(requests[at("clearChat")], BoardRequest::ClearChat { chat: id(4), agent: id(1) });
    assert_eq!(requests[at("importChats")], BoardRequest::ImportChats { chats: vec![chat()], messages: vec![chat_message()] });
    assert_eq!(requests[at("addEventSource")], BoardRequest::AddEventSource(only(bare_event_source())));
    assert_eq!(requests[at("updateEventSource")], BoardRequest::UpdateEventSource(only(event_source())));
    assert_eq!(requests[at("removeEventSource")], BoardRequest::RemoveEventSource(only(id(4))));
    assert_eq!(requests[at("regenerateEventSecret")], BoardRequest::RegenerateEventSecret(only(id(4))));
    let rule = EventRule { instruction: "Only the boss".into(), per_hour: 10, ..EventRule::default() };
    assert_eq!(requests[at("setEventRule")], BoardRequest::SetEventRule { source: id(4), channel: id(5), agent: id(1), rule });
    assert_eq!(requests[at("watchRunners")], BoardRequest::WatchRunners(only(vec![id(2), id(4)])));
    assert_eq!(requests[at("removeSketches")], BoardRequest::RemoveSketches(only(vec![id(7), id(6)])));
    assert_eq!(requests[at("setImageGroup")], BoardRequest::SetImageGroup(only(group())));
    let intent = |name: &str| match &requests[at(&format!("intent_{name}"))] {
        BoardRequest::Intent { id: asked, intent, args } if *asked == id(8) && intent == name => args.clone(),
        other => panic!("not the {name} intent: {other:?}"),
    };
    assert_eq!(intent("worktree.create"), IntentArgs { project: Some("/Users/me/shop".into()), origin: Some("git@github.com:me/shop.git".into()), branch: Some("fix-login".into()), base: Some("main".into()), ..Default::default() });
    assert_eq!(intent("worktree.remove").force, Some(true));
    assert_eq!(intent("fs.stat").paths, Some(vec!["/Users/me/shop/a.txt".to_string(), "/Users/me/shop/gone".into()]));
    assert_eq!(intent("fs.read").range, Some(IntentRange { offset: 4, length: 8 }));
    assert_eq!(intent("fs.write").data.map(|data| data.0), Some(b"hi".to_vec()));
    assert_eq!(intent("media.get").hash.as_deref(), Some("a.png"));
    assert_eq!(intent("git.status").files, Some(true));
    assert_eq!(intent("fs.index").path.as_deref(), Some("/Users/me/shop"));
    let BoardRequest::Intent { args: piece, .. } = &requests[at("intent_fs.write_piece")] else { panic!("not a piece") };
    assert_eq!((piece.offset, piece.size, piece.data.clone().map(|data| data.0)), (Some(2), Some(4), Some(b"lo".to_vec())));
    assert_eq!(requests[at("setImageGroup_new")], BoardRequest::SetImageGroup(only(ImageGroup { id: id(7), ..ImageGroup::new(Direction::Horizontal, "blue", vec![id(6)]) })));
    let created = names.iter().position(|name| *name == "createProject").unwrap();
    assert_eq!(requests[created], BoardRequest::CreateProject { request: id(8), name: Some("shop".into()), clone: None });
    assert_eq!(requests[created + 1], BoardRequest::CreateProject { request: id(8), name: None, clone: Some("git@github.com:owner/shop.git".into()) });
    assert_eq!(requests[created + 2], BoardRequest::CreateWorktree { request: id(9), project: "/Users/me/agentboard/projects/shop".into(), branch: "fix/login".into() });
    assert_eq!(requests[0], BoardRequest::AddCard(only(agent())));
    assert_eq!(requests[1], BoardRequest::UpdateCard(only(runner())));
    assert_eq!(requests[3], BoardRequest::Connect(only(lines().remove(0))));
    assert_eq!(requests[6], BoardRequest::Open { id: id(1), cols: 120, rows: 40, start: true });
    assert_eq!(requests[7], BoardRequest::Restart { id: id(2), command: Some("npm run build".into()) });
    assert_eq!(requests[8], BoardRequest::Restart { id: id(2), command: None });
    let BoardRequest::ToolResult { call, result } = requests[11].clone() else { panic!("not a tool result") };
    let result = result.result();
    assert_eq!((call, result.is_error), (id(9), false));
    assert_eq!(result.content, [connections::ToolContent::Text("Opened “page”".into()), connections::ToolContent::Image { data: vec![0, 1, 2, 250, 255], mime_type: "image/png".into() }]);
    assert_eq!(requests[13], BoardRequest::AddPostIt(only(post_it())));
    assert_eq!(requests[17], BoardRequest::AddImage(only(image())));
    assert_eq!(requests[18], BoardRequest::UpdateImage(only(video())));
    assert_eq!(requests[21], BoardRequest::AnswerQuestions { id: id(1), answers: Some([("Which layout?".to_string(), "Grid".to_string())].into()) });
    assert_eq!(requests[22], BoardRequest::AnswerQuestions { id: id(1), answers: None });
    assert_eq!(requests[25], BoardRequest::DeliverHeld(only(id(1))));
    assert_eq!(requests[34], BoardRequest::AddFileTree(only(file_tree())));
    assert_eq!(requests[35], BoardRequest::UpdateFileTree(only(bare_file_tree())));
    assert_eq!(requests[36], BoardRequest::RemoveFileTree(only(id(9))));
    assert_eq!(requests[26], BoardRequest::Deliver { from: id(5), text: "1. Area 48, 486, 408, 132".into(), to: Some(id(1)) });
    assert_eq!(requests[27], BoardRequest::AnswerDecision { id: id(5), answer: Answer::Ok {} });
    assert_eq!(requests[28], BoardRequest::AnswerDecision { id: id(6), answer: Answer::Option(only("B".into())) });
    assert_eq!(requests[29], BoardRequest::AnswerDecision { id: id(6), answer: Answer::UseRecommended {} });
    assert_eq!(requests[30], BoardRequest::AnswerDecision { id: id(7), answer: Answer::Redirect(only("Make it shorter".into())) });
    // An absent optional may also come as null, and a request of a newer board is no request.
    let null = format!(r#"{{"restart":{{"id":"{}","command":null}}}}"#, id(2));
    assert_eq!(BoardRequest::decode(null.as_bytes()), Some(requests[8].clone()));
    assert_eq!(BoardRequest::decode(br#"{"teleport":{"_0":"somewhere"}}"#), None);
}

#[test]
fn events_encode_as_swift_does() {
    let names = [
        "cardAdded", "cardUpdated", "cardRemoved", "connections", "message", "runners", "runners_none", "toolCall", "postItAdded", "postItUpdated", "postItRemoved", "imageAdded", "imageUpdated",
        "imageRemoved", "attention", "held", "promptReturned", "elements", "decisions", "created", "created_refused", "fileTreeAdded", "fileTreeUpdated", "fileTreeRemoved", "imageGroups",
        "sketch", "sketchesRemoved", "progress", "answer_check", "answer_status", "answer_index", "answer_piece", "answer_pendingWork", "answer_list", "answer_media", "answer_error", "worktrees", "git", "image", "mediaFile", "mediaFile_too_large",
        "eventSourceAdded", "eventSourceUpdated", "eventSourceRemoved", "chatAdded", "chatUpdated", "chatRemoved", "chatMessages", "chatCleared",
        "chatTyping",
    ];
    let events: Vec<BoardEvent> = names.iter().map(|name| round_trip(&format!("event_{name}"))).collect();
    let at = |name: &str| &events[names.iter().position(|each| *each == name).unwrap()];
    assert_eq!(at("eventSourceAdded"), &BoardEvent::EventSourceAdded(only(bare_event_source())));
    assert_eq!(at("eventSourceUpdated"), &BoardEvent::EventSourceUpdated(only(event_source())));
    assert_eq!(at("eventSourceRemoved"), &BoardEvent::EventSourceRemoved(only(id(4))));
    assert_eq!(at("progress"), &BoardEvent::Progress { id: id(8), progress: IntentProgress { step: "cloning".into(), share: Some(0.5), line: None } });
    let BoardEvent::Answer { id: answered, ok: Some(check), error: None } = at("answer_check") else { panic!("not an answer") };
    assert_eq!(*answered, id(8));
    assert_eq!((check.start.as_deref(), check.problem.as_deref(), check.result.as_deref()), (Some("remote"), Some("open"), Some("origin")));
    let BoardEvent::Answer { ok: Some(status), .. } = at("answer_status") else { panic!("not an answer") };
    assert_eq!(status.files, Some([("new.txt".to_string(), "U".to_string()), ("src/a.swift".into(), "M".into())].into()));
    let BoardEvent::Answer { ok: Some(index), .. } = at("answer_index") else { panic!("not an answer") };
    assert_eq!(index.paths, Some(vec!["README.md".to_string(), "src/a.swift".into()]));
    let BoardEvent::Answer { ok: Some(piece), .. } = at("answer_piece") else { panic!("not an answer") };
    assert_eq!(piece.size, Some(4));
    let BoardEvent::Answer { ok: Some(work), .. } = at("answer_pendingWork") else { panic!("not an answer") };
    assert_eq!((work.changed_files, work.unpushed_commits), (Some(4), Some(1)));
    let BoardEvent::Answer { ok: Some(listed), .. } = at("answer_list") else { panic!("not an answer") };
    assert_eq!(listed.entries.as_ref().unwrap()[1], IntentEntry { name: "a.txt".into(), kind: "file".into(), size: Some(12) });
    let BoardEvent::Answer { ok: Some(media), .. } = at("answer_media") else { panic!("not an answer") };
    assert_eq!((media.data.clone().map(|data| data.0), media.local_path.as_deref()), (Some(vec![0, 1, 250]), Some("/data/images/a.png")));
    assert_eq!(at("answer_error"), &BoardEvent::Answer { id: id(8), ok: None, error: Some(IntentError { code: "failed".into(), message: "fatal: not a git repository".into() }) });
    let BoardEvent::Worktrees { project, worktrees } = at("worktrees") else { panic!("not worktrees") };
    assert_eq!((project.as_str(), worktrees[1].branch.clone()), ("/Users/me/shop", None));
    let BoardEvent::Git { status, .. } = at("git") else { panic!("not git") };
    assert_eq!((status.branch.as_deref(), status.changed), (Some("main"), Some(1)));
    assert_eq!(events[0], BoardEvent::CardAdded(only(runner())));
    assert_eq!(events[3], BoardEvent::Connections(only(lines())));
    let BoardEvent::Runners(Unlabelled { value: report }) = &events[5] else { panic!("not a report") };
    assert_eq!(report.starts, [(id(2), DATE)].into());
    assert_eq!(report.network_address.as_deref(), Some("192.168.1.20"));
    let stats = &report.stats[&id(2)];
    assert_eq!((stats.cpu, stats.memory, stats.processes), (Some(12.5), 104_857_600, 3));
    assert_eq!(stats.ports, [ListeningPort { port: 3000, exposed: true }, ListeningPort { port: 9229, exposed: false }]);
    assert_eq!(events[6], BoardEvent::Runners(only(RunnerReport::default())));
    let BoardEvent::ToolCall { arguments, name, .. } = &events[7] else { panic!("not a tool call") };
    assert_eq!((name.as_str(), arguments.0.as_slice()), ("browser_click", br#"{"target":"e12"}"#.as_slice()));
    let BoardEvent::Attention(Unlabelled { value: queue }) = &events[14] else { panic!("not the queue") };
    assert_eq!(queue.iter().map(|request| request.reason.clone()).collect::<Vec<_>>(), [Reason::TurnEnded {}, Reason::Said(only("Claude needs your permission to use Bash".into())), Reason::Waiting {}]);
    assert_eq!((queue[0].since, queue[0].context.as_deref()), (DATE, Some("Done:\nall tests pass.")));
    assert_eq!(queue[1].orchestrators, Some(vec!["Ada".to_string()]));
    let questions = queue[2].questions.as_ref().unwrap();
    assert_eq!(questions[0], AgentQuestion { question: "Which layout?".into(), header: Some("Layout".into()), options: vec![QuestionOption { label: "Grid".into(), description: Some("Rows and columns".into()) }, QuestionOption { label: "List".into(), description: None }], multi_select: true });
    assert_eq!(events[15], BoardEvent::Held { id: id(1), count: 2 });
    let BoardEvent::Elements(Unlabelled { value: elements }) = &events[17] else { panic!("not the elements") };
    assert_eq!(elements.iter().map(|info| (info.id, info.kind.as_str())).collect::<Vec<_>>(), [(id(5), "browser"), (id(6), "filetree")]);
    let BoardEvent::Decisions(Unlabelled { value: decisions }) = &events[18] else { panic!("not the decisions") };
    assert_eq!(decisions[0].cards[0].evidence, Evidence::Image { before: Some(id(6)), after: id(7) });
    assert_eq!(decisions[0].cards[1].evidence, Evidence::Image { before: None, after: id(7) });
    assert_eq!((decisions[0].organization, decisions[0].since, decisions[0].state), (Some(id(8)), DATE, DecisionState::Open));
    assert_eq!(decisions[1].cards[0].evidence, Evidence::Diagram { svg: "<svg viewBox=\"0 0 9 9\"/>".into(), before: None });
    assert_eq!(decisions[1].ask.variants().iter().map(Variant::title).collect::<Vec<_>>(), ["A - Core", "B - Direct"]);
    assert_eq!((decisions[1].blocking, decisions[1].closing, decisions[1].state, decisions[1].answer.clone()), (true, true, DecisionState::AwaitingEcho, Some(Answer::UseRecommended {})));
    assert_eq!((decisions[2].cards[0].evidence.clone(), decisions[2].cards[1].evidence.clone()), (Evidence::Browser { id: id(5) }, Evidence::Video { id: id(7) }));
    assert_eq!((decisions[2].state, decisions[2].echo.as_deref()), (DecisionState::Closed, Some("Cut a step")));
    assert_eq!(*at("chatUpdated"), BoardEvent::ChatUpdated(only(chat())));
    assert_eq!(*at("chatMessages"), BoardEvent::ChatMessages(only(vec![chat_message()])));
    assert_eq!(*at("chatCleared"), BoardEvent::ChatCleared { chat: id(4), agent: id(1) });
    assert_eq!(*at("chatTyping"), BoardEvent::ChatTyping(only(vec![ChatTyping { chat: id(4), agent: id(1) }])));
    assert_eq!(events[21], BoardEvent::FileTreeAdded(only(file_tree())));
    assert_eq!(events[22], BoardEvent::FileTreeUpdated(only(bare_file_tree())));
    assert_eq!(events[23], BoardEvent::FileTreeRemoved(only(id(9))));
    assert_eq!(events[25], BoardEvent::Sketch(only(stroke())));
    assert_eq!(events[26], BoardEvent::SketchesRemoved(only(vec![id(7)])));
}

#[test]
fn the_state_encodes_as_swift_does() {
    let state: BoardState = round_trip("state");
    assert_eq!(state.cards, [agent(), runner(), plain()]);
    assert_eq!(state.connections, lines());
    assert_eq!(state.post_its, Some(vec![post_it(), empty_post_it()]));
    assert_eq!(state.images, Some(vec![image(), video()]));
    assert_eq!(state.file_trees, Some(vec![file_tree(), bare_file_tree()]));
    assert_eq!(state.event_sources, Some(vec![event_source(), bare_event_source()]));
    assert_eq!(state.attention.map(|queue| queue.len()), Some(3));
    assert_eq!(state.elements.map(|list| list.iter().map(|info| info.id).collect::<Vec<_>>()), Some(vec![id(5)]));
    assert_eq!(state.decisions.map(|list| list.len()), Some(3));
    assert_eq!(state.image_groups, Some(vec![group()]));
    assert_eq!(state.sketches, Some(vec![stroke(), sketch()]));
    assert_eq!((state.chats, state.chat_messages), (Some(vec![chat()]), Some(vec![chat_message()])));
    let old: BoardState = round_trip("state_of_an_older_core");
    assert_eq!((old.post_its, old.attention, old.images, old.elements), (None, None, None, None));
    assert_eq!(old.decisions, None);
    assert_eq!(old.file_trees, None);
    assert_eq!(old.event_sources, None);
    assert_eq!(old.image_groups, None);
    assert_eq!(old.sketches, None);
    assert_eq!((old.chats, old.chat_messages), (None, None));
}

/// `element_layout` lists sketch items word for word as Swift's core does.
#[test]
fn sketches_list_as_swift_does() {
    let lines: Vec<String> = round_trip("layout_sketches");
    assert_eq!(lines, [stroke().layout_line(), sketch().layout_line()]);
}

/// A data folder the Swift core used serves this one.
#[test]
fn a_database_written_by_swift_reads() {
    let copy = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("swift.sqlite");
    std::fs::copy(folder().join("agentboard.sqlite"), &copy).unwrap();
    let database = CardDatabase::open(&copy).unwrap();
    assert_eq!(database.agents().unwrap(), [agent(), runner(), plain()]);
    assert_eq!(database.post_its().unwrap(), [post_it(), empty_post_it()]);
    assert_eq!(database.images().unwrap(), [image(), video()]);
    assert_eq!(database.file_trees().unwrap(), [file_tree(), bare_file_tree()]);
    assert_eq!(database.sketches().unwrap(), [stroke(), sketch()]);
    assert_eq!(database.event_sources().unwrap(), [event_source(), bare_event_source(), deleted_event_source()]);
    assert_eq!(database.connections().unwrap(), lines());
    assert!(database.browser_ids().unwrap().is_empty());
    assert_eq!((database.chats().unwrap(), database.chat_messages().unwrap()), (vec![chat()], vec![chat_message()]));
}

/// What this core writes it reads back; the file is left in `target/tmp/rust.sqlite` for the
/// Swift test that reads it (`AGENTBOARD_RUST_DATABASE`, `BoardFixtures.readsADatabaseWrittenByRust`).
#[test]
fn a_database_round_trips() {
    let path = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("rust.sqlite");
    let _ = std::fs::remove_file(&path);
    {
        let mut database = CardDatabase::open(&path).unwrap();
        [agent(), runner(), plain()].iter().for_each(|card| database.save_agent(card).unwrap());
        [post_it(), empty_post_it()].iter().for_each(|note| database.save_post_it(note).unwrap());
        [image(), video()].iter().for_each(|image| database.save_image(image).unwrap());
        [file_tree(), bare_file_tree()].iter().for_each(|tree| database.save_file_tree(tree).unwrap());
        [stroke(), sketch()].iter().for_each(|item| database.save_sketch(item).unwrap());
        [event_source(), bare_event_source(), deleted_event_source()].iter().for_each(|source| database.save_event_source(source).unwrap());
        database.save_connections(&lines()).unwrap();
        database.save_chat(&chat()).unwrap();
        database.save_chat_message(&chat_message()).unwrap();
    }
    let mut database = CardDatabase::open(&path).unwrap();
    assert_eq!(database.agents().unwrap(), [agent(), runner(), plain()]);
    assert_eq!(database.post_its().unwrap(), [post_it(), empty_post_it()]);
    assert_eq!(database.images().unwrap(), [image(), video()]);
    assert_eq!(database.file_trees().unwrap(), [file_tree(), bare_file_tree()]);
    assert_eq!(database.sketches().unwrap(), [stroke(), sketch()]);
    assert_eq!(database.event_sources().unwrap(), [event_source(), bare_event_source(), deleted_event_source()]);
    assert_eq!(database.connections().unwrap(), lines());

    let scratch = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("scratch.sqlite");
    std::fs::copy(&path, &scratch).unwrap();
    let mut database_copy = CardDatabase::open(&scratch).unwrap();
    database_copy.delete_agent(id(3)).unwrap();
    database_copy.delete_post_it(id(5)).unwrap();
    database_copy.delete_image(id(6)).unwrap();
    database_copy.delete_file_tree(id(7)).unwrap();
    database_copy.delete_sketch(id(7)).unwrap();
    assert_eq!(database_copy.sketches().unwrap(), [stroke()]);
    assert_eq!(database_copy.file_trees().unwrap(), [file_tree()]);
    database_copy.save_connections(&lines()[1..]).unwrap();
    assert_eq!(database_copy.agents().unwrap(), [agent(), runner()]);
    assert_eq!(database_copy.post_its().unwrap(), [post_it()]);
    assert_eq!(database_copy.images().unwrap(), [video()]);
    assert_eq!(database_copy.connections().unwrap(), lines()[1..]);
    // The file for Swift is as the first block left it.
    database.save_connections(&lines()).unwrap();
}

/// Chat messages come back oldest first, a message kept twice stays one, and clearing or
/// removing a chat takes its messages.
#[test]
fn chats_round_trip_in_the_database() {
    let path = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("chats.sqlite");
    let _ = std::fs::remove_file(&path);
    let database = CardDatabase::open(&path).unwrap();
    let chat = ChatRecord { name: "Chat".into(), ..file_tree() };
    database.save_chat(&chat).unwrap();
    let message = |digit, agent, time| ChatMessage { id: id(digit), chat: chat.id, agent: id(agent), mine: digit % 2 == 0, text: format!("“{digit}”"), time, files: vec![], to: vec![], suggestions: vec![] };
    let (late, early, other) = (message(1, 1, DATE + 5.0), message(2, 1, DATE), message(3, 2, DATE + 1.0));
    [&late, &early, &other, &late].iter().for_each(|each| database.save_chat_message(each).unwrap());
    database.save_chat_message(&ChatMessage { text: "rewritten".into(), ..late.clone() }).unwrap();
    assert_eq!(database.chats().unwrap(), [chat.clone()]);
    assert_eq!(database.chat_messages().unwrap(), [early.clone(), other.clone(), late.clone()]);
    database.clear_chat_messages(chat.id, id(1)).unwrap();
    assert_eq!(database.chat_messages().unwrap(), [other]);
    database.delete_chat(chat.id).unwrap();
    assert!(database.chats().unwrap().is_empty() && database.chat_messages().unwrap().is_empty());
}

fn fixture(name: &str) -> Vec<u8> {
    std::fs::read(folder().join(format!("{name}.json"))).unwrap()
}

fn json(data: &[u8]) -> Value {
    serde_json::from_slice(data).unwrap()
}

#[test]
fn deltas_are_what_swift_sends_and_come_back_whole() {
    use orchestration::board_deltas::BoardDeltas;
    let (mut core, mut board) = (BoardDeltas::default(), BoardDeltas::default());
    let (first, next) = (fixture("event_connections"), fixture("event_connections_next"));
    assert_eq!(core.outgoing(&first).as_deref(), Some(&first[..]));
    board.incoming(&first);
    let delta = core.outgoing(&next).unwrap();
    assert!(same(&json(&delta), &json(&fixture("event_delta_connections"))), "{:#}", json(&delta));
    let whole = board.incoming(&delta);
    assert_eq!(whole.len(), 1);
    assert!(same(&json(&whole[0]), &json(&next)));
    let _: BoardEvent = serde_json::from_slice(&whole[0]).unwrap();

    let removed = core.outgoing(&fixture("event_cardRemoved")).unwrap();
    assert!(same(&json(&removed), &json(&fixture("event_delta_cards"))));
    let back = board.incoming(&removed);
    assert_eq!(serde_json::from_slice::<BoardEvent>(&back[0]).unwrap(), BoardEvent::CardRemoved(only(id(2))));
}
