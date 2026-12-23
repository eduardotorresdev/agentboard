// What the board and the core's `Orchestrator` say to each other, in the core socket's
// `service` frames (JSON). The core owns the cards and the lines; a board mirrors them, sends
// the user's changes, and runs the tools only it can (browsers).
//
// The JSON is what Swift's synthesized `Codable` writes (docs/hosts.md, "Wire compatibility"),
// pinned by the golden files in `core/fixtures/orchestration`.

use std::collections::HashMap;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use connections::{BoardName, CableTie, Connection, Message, ToolContent, ToolResult, Uuid};
use runtime::Data;

use crate::attention::AttentionRequest;
use crate::cards::{AgentRecord, ElementInfo};
use crate::decision::{Answer, Decision};
use crate::event_source::{EventRule, EventSourceRecord};
use crate::chat::{ChatMessage, ChatRecord};
use crate::file_tree::FileTreeRecord;
use crate::image_card::ImageRecord;
use crate::image_group::ImageGroup;
use crate::post_it::PostItRecord;
use crate::project_network::{NetworkStatus, ProjectNetwork, VpnProfile, VpnSecret};
use crate::process_inspector::RunnerStats;
use crate::sketch::SketchItem;

/// Board → core.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum BoardRequest {
    AddCard(Unlabelled<AgentRecord>),
    /// Its name, frame or runner changed.
    UpdateCard(Unlabelled<AgentRecord>),
    /// Ends its program and forgets it.
    RemoveCard(Unlabelled<Uuid>),
    Connect(Unlabelled<Connection>),
    Disconnect(Unlabelled<Uuid>),
    /// Puts a cable tie on the board, or changes it: it holds exactly `lines`, and with none it is
    /// gone. Every board hears `connections`.
    SetTie { tie: CableTie, lines: Vec<Uuid> },
    /// Every other element the board has (browsers): lines to any it no longer lists go.
    Elements(Unlabelled<Vec<ElementInfo>>),
    /// Attaches the board to the card's session (status, snapshot, output). A session the core
    /// doesn't have yet is created at `cols`×`rows`, and its program started when `start`
    /// (shown as stopped otherwise); one it has is left as it is.
    Open { id: Uuid, cols: i64, rows: i64, start: bool },
    /// Runs the card's program again: an agent that ended, or a runner (stopped first), with
    /// `command` from now on when given.
    Restart {
        id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        command: Option<String>,
    },
    StartRunner(Unlabelled<Uuid>),
    StopRunner(Unlabelled<Uuid>),
    ToolResult { call: Uuid, result: WireToolResult },
    AddPostIt(Unlabelled<PostItRecord>),
    /// Its name or frame changed; the core keeps its text.
    UpdatePostIt(Unlabelled<PostItRecord>),
    RemovePostIt(Unlabelled<Uuid>),
    /// The user rewrote its text.
    WritePostIt { id: Uuid, text: String },
    /// A picture the user pasted, picked or dropped: the board stored its file with `ImageFiles`
    /// first. One whose file isn't there is ignored.
    AddImage(Unlabelled<ImageRecord>),
    /// Its name or frame changed; the core keeps its picture.
    UpdateImage(Unlabelled<ImageRecord>),
    /// Forgets it and deletes its file.
    RemoveImage(Unlabelled<Uuid>),
    /// Makes or changes an organizational group of images (see image_group.rs).
    SetImageGroup(Unlabelled<ImageGroup>),
    RemoveImageGroup(Unlabelled<Uuid>),
    /// Adds a sketch item or replaces the one with its id.
    SetSketch(Unlabelled<SketchItem>),
    RemoveSketches(Unlabelled<Vec<Uuid>>),
    AddFileTree(Unlabelled<FileTreeRecord>),
    /// Its name or frame changed.
    UpdateFileTree(Unlabelled<FileTreeRecord>),
    RemoveFileTree(Unlabelled<Uuid>),
    AddChat(Unlabelled<ChatRecord>),
    /// Its name or frame changed.
    UpdateChat(Unlabelled<ChatRecord>),
    /// Forgets it and its messages.
    RemoveChat(Unlabelled<Uuid>),
    /// The user wrote `text` to `agent` in chat card `chat`: the core keeps it and types it into
    /// the agent's terminal. One the agent can't take comes back as `promptReturned` with the chat's id.
    /// `files` are paths on the core's machine the board copied the user's attachments to.
    SendChat {
        chat: Uuid,
        agent: Uuid,
        text: String,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        files: Vec<String>,
        /// The board shows the card as a group: the core picks the agents (see `chat::send_chat`).
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        group: bool,
        /// The agent's message it answers: it goes to that message's author alone.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reply_to: Option<Uuid>,
        /// Interrupts the agents it reaches that are working, so they read it now.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        now: bool,
    },
    /// Forgets the chat's messages with `agent`.
    ClearChat { chat: Uuid, agent: Uuid },
    /// Chats and messages a board kept before the core did: the core keeps those it lacks (by id)
    /// and tells every board, the sender too, which then drops its own copy.
    ImportChats { chats: Vec<ChatRecord>, messages: Vec<ChatMessage> },
    /// A new event source; the core makes its secret and sends it back with `eventSourceAdded`.
    AddEventSource(Unlabelled<EventSourceRecord>),
    /// Its name or frame changed.
    UpdateEventSource(Unlabelled<EventSourceRecord>),
    /// Deletes it: its URL answers 410 from then on.
    RemoveEventSource(Unlabelled<Uuid>),
    /// A new secret; the old one stops working at once.
    RegenerateEventSecret(Unlabelled<Uuid>),
    /// The rule of the line from a source's channel (or the source itself) to an agent.
    SetEventRule { source: Uuid, channel: Uuid, agent: Uuid, rule: EventRule },
    /// The developer dealt with the agent's attention request.
    DismissAttention(Unlabelled<Uuid>),
    /// The developer answered the questions the agent asked, keyed by question text; none
    /// leaves them to the agent's terminal.
    AnswerQuestions {
        id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        answers: Option<HashMap<String, String>>,
    },
    /// The user sent `text` from one of the board's elements (a file tree's annotations) to
    /// every agent connected to it, or only to the connected agent `to` (an image's marks).
    Deliver {
        from: Uuid,
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        to: Option<Uuid>,
    },
    /// The user sent `text` from the agent card's composer: typed into its terminal as a
    /// prompt, queued behind messages so neither interrupts the other.
    /// `now`, while the agent works: interrupts it first (`send_now`) so it reads this now.
    Prompt {
        id: Uuid,
        text: String,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        now: bool,
    },
    /// Delivers the messages held while the user had text on the agent's terminal line.
    DeliverHeld(Unlabelled<Uuid>),
    /// The developer answered the agent's decision (after the board's undo window).
    AnswerDecision { id: Uuid, answer: Answer },
    /// From a board that can't run git itself (the phone): makes project `name` in the host's
    /// projects folder, a clone of `clone` (https or ssh) or a new repository. `created` answers.
    CreateProject {
        request: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        name: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        clone: Option<String>,
    },
    /// The same for a worktree on `branch` of the project at `project` (its folder).
    CreateWorktree { request: Uuid, project: String, branch: String },
    /// This board serves card streams on the host's loopback (docs/streams.md); the core keeps
    /// it in memory, while the board stays, to answer `streamTicket`.
    ServesStreams { port: i64, token: String },
    /// Asks how to reach a card's stream: answered to this board alone with `streamTicket`.
    StreamTicket { card: Uuid },
    /// Asks the core to do `intent` (docs/bus.md, "Intents") where the files are: answered to
    /// this board alone with `answer`. Version 11.
    Intent { id: Uuid, intent: String, args: IntentArgs },
    /// The runners this board shows: from then on `runners` carries stats for these alone, at
    /// most once a second. Version 12.
    WatchRunners(Unlabelled<Vec<Uuid>>),
    /// The picture files this board lacks: the core pushes each (`image`, then `mediaFile`), and
    /// from then on every picture added or replaced. Version 13.
    WantMedia(Unlabelled<Vec<String>>),
}

/// Core → board.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum BoardEvent {
    CardAdded(Unlabelled<AgentRecord>),
    CardUpdated(Unlabelled<AgentRecord>),
    CardRemoved(Unlabelled<Uuid>),
    /// Every line, after any change.
    Connections(Unlabelled<Vec<Connection>>),
    /// A message travelled along a line.
    Message(Unlabelled<Message>),
    Runners(Unlabelled<RunnerReport>),
    /// A tool only the board can run (the browser tools): answer with `toolResult`.
    ToolCall { call: Uuid, name: String, arguments: Data, caller: Uuid },
    PostItAdded(Unlabelled<PostItRecord>),
    /// Its name, frame or text changed.
    PostItUpdated(Unlabelled<PostItRecord>),
    PostItRemoved(Unlabelled<Uuid>),
    ImageAdded(Unlabelled<ImageRecord>),
    /// Its name, frame or picture (`file`, `pixelSize`) changed.
    ImageUpdated(Unlabelled<ImageRecord>),
    ImageRemoved(Unlabelled<Uuid>),
    /// Every organizational group, after any of them changed.
    ImageGroups(Unlabelled<Vec<ImageGroup>>),
    /// A sketch item was added or changed.
    Sketch(Unlabelled<SketchItem>),
    SketchesRemoved(Unlabelled<Vec<Uuid>>),
    FileTreeAdded(Unlabelled<FileTreeRecord>),
    FileTreeUpdated(Unlabelled<FileTreeRecord>),
    FileTreeRemoved(Unlabelled<Uuid>),
    ChatAdded(Unlabelled<ChatRecord>),
    ChatUpdated(Unlabelled<ChatRecord>),
    ChatRemoved(Unlabelled<Uuid>),
    /// New chat messages, to every board, the one that sent them too; oldest first.
    ChatMessages(Unlabelled<Vec<ChatMessage>>),
    /// The chat's messages with `agent` are gone.
    ChatCleared { chat: Uuid, agent: Uuid },
    /// Every agent writing an answer in a chat now, whole (see `chat::Typing`).
    ChatTyping(Unlabelled<Vec<crate::chat::Typing>>),
    /// Sent to every board, the one that added it too: only the core knows its secret.
    EventSourceAdded(Unlabelled<EventSourceRecord>),
    /// Its name, frame, channels, rules, history or secret changed.
    EventSourceUpdated(Unlabelled<EventSourceRecord>),
    EventSourceRemoved(Unlabelled<Uuid>),
    /// Every attention request, oldest first, after any change.
    Attention(Unlabelled<Vec<AttentionRequest>>),
    /// How many messages wait for the user to finish the line they typed in agent `id`'s terminal.
    Held { id: Uuid, count: i64 },
    /// Agent `id` took a prompt (`working`) or ended its turn: while it works, what is sent to it
    /// waits in its program's queue unless sent with `now`.
    Working { id: Uuid, working: bool },
    /// A composer prompt agent `id` couldn't take (it stopped, or waits on the developer):
    /// back to the composer with why.
    PromptReturned { id: Uuid, text: String, reason: String },
    /// The boards' other elements (browsers, simulators), after a board said which it has: how
    /// a board that can't run them (a phone) learns of them. Not sent back to that board.
    Elements(Unlabelled<Vec<ElementInfo>>),
    /// Every decision, oldest first, after any change. One that closed comes once more, as
    /// closed (with the agent's echo), then no more.
    Decisions(Unlabelled<Vec<Decision>>),
    /// The answer to a `streamTicket` request: the loopback port to open with the channel's
    /// `tcp:<port>` and the token to say first; none when no board serves streams.
    StreamTicket {
        card: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        port: Option<i64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        token: Option<String>,
    },
    /// The answer to `createProject` or `createWorktree`, to the board that asked: the folder
    /// made, or why not.
    Created {
        request: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        path: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    /// How far intent `id` got, to the board that asked.
    Progress { id: Uuid, progress: IntentProgress },
    /// The answer to intent `id`, to the board that asked: what it gave, or why not.
    Answer {
        id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        ok: Option<IntentResult>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<IntentError>,
    },
    /// The worktrees of the project at `project` changed: all of them, as the core lists them.
    Worktrees { project: String, worktrees: Vec<IntentWorktree> },
    /// A worktree's branch, ahead/behind or changed count moved.
    Git { worktree: String, status: IntentResult },
    /// A picture on its way to a board that wants media: a small JPEG and its BlurHash, which
    /// show until `mediaFile` brings the whole file. Version 13.
    Image {
        file: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        preview: Option<Data>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        blur_hash: Option<String>,
    },
    /// The whole file; none when it is gone or too large to send.
    MediaFile {
        file: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        data: Option<Data>,
    },
}

/// The arguments of an intent: each intent reads the ones it needs.
///
/// `Debug` is written by hand: it redacts the secrets (`vpn_secret`, `appStoreKey`), so no log,
/// panic message or failed assertion carries them.
#[derive(Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IntentArgs {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worktree: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub force: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub paths: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub depth: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub range: Option<IntentRange>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hash: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data: Option<Data>,
    /// `fs.write` in pieces: where this piece goes in the file, and the whole file's size; the
    /// file shows at `path` once that many bytes are in.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub offset: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub size: Option<i64>,
    /// `git.status`: also each changed file's state.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub files: Option<bool>,
    // Mac build (docs/mac-build.md). `build.run` reads `project` as the Xcode project path in the repo.
    /// `build.*`: the run's id (also `build.cancel`'s target).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote: Option<String>,
    /// `git diff --binary` of the caller's worktree against `base`, untracked files included.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub patch: Option<Data>,
    /// sha256 of base + patch.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub state: Option<String>,
    /// `build`, `test` or `archive`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub action: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scheme: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace: Option<String>,
    /// `device`, `macos` or `simulator`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub destination: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub configuration: Option<String>,
    /// `build.sign`: an archive id.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archive: Option<String>,
    /// `development`, `ad-hoc` or `app-store`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub method: Option<String>,
    /// `release.upload`: an ipa id or a path in the worktree.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ipa: Option<String>,
    /// `release.submit`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    /// `release.submit`: the build number.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
    /// `build.run`: the queue's slot (mirror worktree, DerivedData, simulator).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub slot: Option<i64>,
    /// `build.run` with destination `simulator`: the UDID of the caller's simulator card, which
    /// the build is made for.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device: Option<String>,
    /// `build.run` with destination `simulator`: the product to take (`Name.app`) when the build
    /// leaves more than one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    /// `build.run`: who asked, a host's id or `local`; builds of different owners share no
    /// mirror, slot or DerivedData.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner: Option<String>,
    /// `build.run`: the app's folder in the repository: where `package.json` is for a React Native
    /// or Expo app, else where the Xcode project is; the root when left out.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub directory: Option<String>,
    /// `build.sign` on the Mac: the App Store Connect key the app read from its Keychain; only the
    /// app reads the Keychain, so the core never runs a tool an agent could also run to read it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app_store_key: Option<AppStoreKey>,
    // Project network (docs/project-network.md). Their keys are snake_case on the wire, unlike the camelCase ones above.
    /// The project's network, sent with every `worktree.*` and `git.*` intent about it; `network.set`'s payload.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub network: Option<ProjectNetwork>,
    /// `network.profile.set`: the profile, without its secret.
    #[serde(default, skip_serializing_if = "Option::is_none", rename = "vpn_profile")]
    pub vpn_profile: Option<VpnProfile>,
    /// `network.profile.set`: its secret, kept in the host's secret store and never echoed or logged.
    #[serde(default, skip_serializing_if = "Option::is_none", rename = "vpn_secret")]
    pub vpn_secret: Option<VpnSecret>,
    /// `network.profile.remove`: the profile's id.
    #[serde(default, skip_serializing_if = "Option::is_none", rename = "profile_id")]
    pub profile_id: Option<String>,
    /// `workspace.create` and `workspace.list`: an organization's id.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub organization: Option<String>,
}

/// Every field, as the derive would, except the secrets: a key or password shows as `(redacted)`.
impl std::fmt::Debug for IntentArgs {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let mut fields = match serde_json::to_value(self) {
            Ok(serde_json::Value::Object(fields)) => fields,
            _ => serde_json::Map::new(),
        };
        for secret in ["vpn_secret", "appStoreKey"] {
            if let Some(value) = fields.get_mut(secret) {
                *value = serde_json::Value::String("(redacted)".into());
            }
        }
        let mut shown = f.debug_struct("IntentArgs");
        for (name, value) in &fields {
            shown.field(name, &format_args!("{value}"));
        }
        shown.finish()
    }
}

#[derive(Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppStoreKey {
    pub key_id: String,
    pub issuer_id: String,
    pub team_id: String,
    /// The `.p8` contents.
    pub p8: String,
}

/// Redacted: the key never reaches a log, a panic message or a failed assertion.
impl std::fmt::Debug for AppStoreKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("AppStoreKey(redacted)")
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct IntentRange {
    pub offset: i64,
    pub length: i64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct IntentProgress {
    pub step: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub share: Option<f64>,
    /// `build.*`: one output line.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line: Option<String>,
}

/// `invalid` (bad arguments), `failed` (git or the disk said no), `unknown` (no such intent).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct IntentError {
    pub code: String,
    pub message: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct IntentWorktree {
    pub path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    /// Made by the app (locked with `LOCK_REASON`), so a workspace; agents' own worktrees aren't.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub workspace: bool,
}

/// A loose workspace: a plain folder of no project, kept by the core of the machine it is on.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct IntentWorkspace {
    pub path: String,
    pub organization: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct IntentEntry {
    pub name: String,
    /// `file`, `folder` or `missing`.
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub size: Option<i64>,
}

/// What an intent gives back: each intent fills the fields it answers with.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IntentResult {
    /// `network.status`: every project network on this host.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub networks: Option<Vec<NetworkStatus>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub warning: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub folder: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub problem: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worktrees: Option<Vec<IntentWorktree>>,
    /// `workspace.create` (the new one) and `workspace.list`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspaces: Option<Vec<IntentWorkspace>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub changed_files: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unpushed_commits: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ahead: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub behind: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub changed: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub entries: Option<Vec<IntentEntry>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data: Option<Data>,
    #[serde(default, skip_serializing_if = "Option::is_none", rename = "local_path")]
    pub local_path: Option<String>,
    /// `git.status` with `files`: each changed file, relative to the worktree, by its state:
    /// `M` changed, `A` added, `D` deleted, `U` untracked.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub files: Option<std::collections::BTreeMap<String, String>>,
    /// `fs.index`: every file of the worktree git knows or would add, relative to it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub paths: Option<Vec<String>>,
    /// `fs.write` in pieces: the bytes in so far.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub size: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub diagnostics: Option<Vec<BuildDiagnostic>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tests: Option<Vec<BuildTest>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub artifacts: Option<Vec<BuildArtifact>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub state: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub xcode: Option<String>,
    /// `build.run`: the run's last output lines, when it exited non-zero.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profiles: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub build_number: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub processing: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub review: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct BuildDiagnostic {
    /// Relative to the repo root.
    pub file: String,
    pub line: i64,
    pub column: i64,
    /// `error`, `warning` or `note`.
    pub severity: String,
    pub message: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct BuildTest {
    pub name: String,
    pub file: String,
    pub line: i64,
    pub message: String,
    /// An artifact id: the UI test's screenshot at the failure.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub screenshot: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct BuildArtifact {
    pub id: String,
    /// `xcresult`, `archive`, `ipa`, `app`, `screenshot`, `log`.
    pub kind: String,
    pub path: String,
    pub size: i64,
}

/// The one unlabelled value of a Swift enum case: `{"_0": value}`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Unlabelled<T> {
    #[serde(rename = "_0")]
    pub value: T,
}

/// Shorthand for an unlabelled case's payload.
pub fn only<T>(value: T) -> Unlabelled<T> {
    Unlabelled { value }
}

/// What a board gets with its welcome.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BoardState {
    pub cards: Vec<AgentRecord>,
    pub connections: Vec<Connection>,
    pub runners: RunnerReport,
    /// The post-its; none from a core that predates them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub post_its: Option<Vec<PostItRecord>>,
    /// The agents waiting on the developer; none from a core that predates them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attention: Option<Vec<AttentionRequest>>,
    /// The images; none from a core that predates them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub images: Option<Vec<ImageRecord>>,
    /// The decisions waiting on the developer; none when there are none or from a core that predates them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub decisions: Option<Vec<Decision>>,
    /// The boards' other elements; none from a core that predates sending them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub elements: Option<Vec<ElementInfo>>,
    /// The file tree cards; none from a core that predates them (the board then keeps its own).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file_trees: Option<Vec<FileTreeRecord>>,
    /// The chat cards; none from a core that predates them (the board then keeps its own).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chats: Option<Vec<ChatRecord>>,
    /// Every chat's messages, oldest first; none from a core that predates them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chat_messages: Option<Vec<ChatMessage>>,
    /// The agents writing an answer in a chat now; none from a core that predates it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chat_typing: Option<Vec<crate::chat::Typing>>,
    /// The event sources (local webhooks), deleted ones left out; none from a core that predates them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub event_sources: Option<Vec<EventSourceRecord>>,
    /// The organizational groups of images; none when there are none or from a core that predates them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub image_groups: Option<Vec<ImageGroup>>,
    /// The sketch items; none when there are none or from a core that predates them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sketches: Option<Vec<SketchItem>>,
}

/// What the running runners serve and cost, and when each started.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RunnerReport {
    #[serde(with = "uuid_keyed")]
    pub stats: HashMap<Uuid, RunnerStats>,
    /// Seconds since 2001, as Swift's `Date`.
    #[serde(with = "uuid_keyed")]
    pub starts: HashMap<Uuid, f64>,
    /// This machine's address on the local network, for ports other devices can reach.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub network_address: Option<String>,
}

/// A `ToolResult` on the wire.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WireToolResult {
    items: Vec<Item>,
    is_error: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase")]
enum Item {
    Text(Unlabelled<String>),
    Image {
        #[serde(rename = "_0")]
        data: Data,
        mime_type: String,
    },
}

impl WireToolResult {
    pub fn new(result: &ToolResult) -> Self {
        let items = result
            .content
            .iter()
            .map(|content| match content {
                ToolContent::Text(text) => Item::Text(only(text.clone())),
                ToolContent::Image { data, mime_type } => Item::Image { data: Data(data.clone()), mime_type: mime_type.clone() },
            })
            .collect();
        Self { items, is_error: result.is_error }
    }

    pub fn result(self) -> ToolResult {
        let content = self
            .items
            .into_iter()
            .map(|item| match item {
                Item::Text(text) => ToolContent::Text(text.value),
                Item::Image { data, mime_type } => ToolContent::Image { data: data.0, mime_type },
            })
            .collect();
        ToolResult { content, is_error: self.is_error }
    }
}

impl BoardRequest {
    pub fn encoded(&self) -> Vec<u8> {
        serde_json::to_vec(self).unwrap_or_default()
    }

    /// None for a request this core doesn't know (a newer board's).
    pub fn decode(data: &[u8]) -> Option<Self> {
        serde_json::from_slice(data).ok()
    }

    /// The request with every name it carries made a valid one: one line of visible text, never
    /// an id. A rename to an invalid name becomes empty, which keeps the old name. The one place
    /// names from a board are cleaned on their way in.
    pub(crate) fn with_clean_names(mut self) -> Self {
        let named = |name: &mut String, fallback: &str| *name = BoardName::named(name, fallback);
        match &mut self {
            Self::AddCard(Unlabelled { value: record }) => {
                let fallback = if record.runner.is_none() { "Agent" } else { "Runner" };
                named(&mut record.name, fallback)
            }
            Self::UpdateCard(record) => named(&mut record.value.name, ""),
            Self::AddPostIt(record) => named(&mut record.value.name, "Post-it"),
            Self::UpdatePostIt(record) => named(&mut record.value.name, ""),
            Self::AddImage(Unlabelled { value: record }) => {
                let fallback = if record.is_video() { "Video" } else { "Image" };
                named(&mut record.name, fallback)
            }
            Self::UpdateImage(record) => named(&mut record.value.name, ""),
            Self::AddFileTree(record) => named(&mut record.value.name, "Files"),
            Self::UpdateFileTree(record) => named(&mut record.value.name, ""),
            Self::AddChat(record) => named(&mut record.value.name, "Chat"),
            Self::UpdateChat(record) => named(&mut record.value.name, ""),
            Self::ImportChats { chats, .. } => chats.iter_mut().for_each(|chat| named(&mut chat.name, "Chat")),
            Self::AddEventSource(record) => named(&mut record.value.name, "Events"),
            Self::UpdateEventSource(record) => named(&mut record.value.name, ""),
            Self::Elements(list) => list.value.iter_mut().for_each(|info| info.name = BoardName::named(&info.name, &info.kind)),
            _ => {}
        }
        self
    }
}

impl BoardEvent {
    pub fn encoded(&self) -> Vec<u8> {
        serde_json::to_vec(self).unwrap_or_default()
    }

    pub fn decode(data: &[u8]) -> Option<Self> {
        serde_json::from_slice(data).ok()
    }
}

impl BoardState {
    pub fn encoded(&self) -> Vec<u8> {
        serde_json::to_vec(self).unwrap_or_default()
    }

    pub fn decode(data: &[u8]) -> Option<Self> {
        serde_json::from_slice(data).ok()
    }
}

/// Now, as Swift's `Date` counts it: seconds since 2001-01-01 UTC.
pub fn now() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0.0, |since| since.as_secs_f64()) - 978_307_200.0
}

/// The same id for the runtime crate, which has a type of its own.
pub(crate) fn to_runtime(id: Uuid) -> runtime::Uuid {
    runtime::Uuid::from_bytes(*id.as_bytes())
}

pub(crate) fn from_runtime(id: runtime::Uuid) -> Uuid {
    Uuid::from_bytes(*id.as_bytes())
}

/// `CGRect` on the wire: `[[x, y], [width, height]]`.
pub(crate) mod rect {
    use connections::Rect;
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    pub fn serialize<S: Serializer>(rect: &Rect, serializer: S) -> Result<S::Ok, S::Error> {
        [[rect.origin.x, rect.origin.y], [rect.size.width, rect.size.height]].serialize(serializer)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Rect, D::Error> {
        let [[x, y], [width, height]] = <[[f64; 2]; 2]>::deserialize(deserializer)?;
        Ok(Rect::new(x, y, width, height))
    }
}

/// `CGSize` on the wire: `[width, height]`.
pub(crate) mod size {
    use connections::Size;
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    pub fn serialize<S: Serializer>(size: &Size, serializer: S) -> Result<S::Ok, S::Error> {
        [size.width, size.height].serialize(serializer)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Size, D::Error> {
        let [width, height] = <[f64; 2]>::deserialize(deserializer)?;
        Ok(Size::new(width, height))
    }
}

/// A Swift dictionary keyed by `UUID`: an array alternating key and value.
pub(crate) mod uuid_keyed {
    use std::collections::HashMap;

    use connections::Uuid;
    use serde::ser::SerializeSeq;
    use serde::{Deserialize, Deserializer, Serialize, Serializer};
    use serde_json::Value;

    pub fn serialize<S: Serializer, V: Serialize>(entries: &HashMap<Uuid, V>, serializer: S) -> Result<S::Ok, S::Error> {
        let mut sequence = serializer.serialize_seq(Some(entries.len() * 2))?;
        for (key, value) in entries {
            sequence.serialize_element(key)?;
            sequence.serialize_element(value)?;
        }
        sequence.end()
    }

    pub fn deserialize<'de, D: Deserializer<'de>, V: serde::de::DeserializeOwned>(deserializer: D) -> Result<HashMap<Uuid, V>, D::Error> {
        let flat = Vec::<Value>::deserialize(deserializer)?;
        let invalid = |error: serde_json::Error| serde::de::Error::custom(error);
        flat.chunks(2)
            .map(|pair| match pair {
                [key, value] => Ok((serde_json::from_value(key.clone()).map_err(invalid)?, serde_json::from_value(value.clone()).map_err(invalid)?)),
                _ => Err(serde::de::Error::custom("a key without its value")),
            })
            .collect()
    }
}
