//! What the core keeps while no board runs: the cards, the lines between elements, the agents'
//! tools and the runners. A port of `Sources/Orchestration`, file by file (the board's side,
//! `CoreLink` and `InProcessCore`, stays in Swift).
//!
//! # Threads
//!
//! The `Orchestrator` is the `CoreServer`'s service: it lives on the main loop and is only
//! ever touched there, so none of its state is locked. Everything else reaches it as a closure
//! posted through the server's `CoreHandle`:
//!
//! - **Tool calls**: the tool server's threads hand each request to the loop and block for the
//!   reply. A tool that takes its time (a runner settling, a call relayed to the board) keeps
//!   the reply and answers from a later turn of the loop.
//! - **Timers** (the Enter after a paste, the idle check, the runner monitor) are the loop's
//!   (`post_after`).
//! - **Slow work** (the login shell's PATH, measuring runners' processes, ffmpeg) runs on a
//!   thread of its own and posts what it found.

mod attention;
mod orchestrator_handoff;
pub mod update;
mod board_protocol;
pub mod board_deltas;
mod browser_relay;
mod build_sign;
mod card_database;
mod card_tools;
mod decision;
mod decision_tools;
mod event_source;
mod cards;
mod chat;
mod file_tree;
mod image_card;
mod image_group;
mod image_tools;
pub mod intents;
mod layout_tools;
mod loose_workspaces;
mod l10n;
mod orchestrator;
mod orchestrator_event_sources;
mod orchestrator_media;
mod orchestrator_runners;
mod post_it;
pub mod projects;
pub mod project_network;
mod post_it_tools;
mod process_inspector;
mod project_relay;
mod release;
mod removal_tools;
mod runner_tools;
mod simulator_relay;
mod mac_build;
mod mac_build_relay;
mod mac_build_source;
pub mod network_intents;
mod sandbox;
mod sketch;
mod tie_tools;
mod transcript_context;
#[cfg(target_os = "macos")]
mod video_avfoundation;
mod video_files;
mod worktree_tools;
mod worktree_watch;

pub use attention::{AgentQuestion, AttentionRequest, QuestionOption, Reason};
pub use board_protocol::{
    now, only, BoardEvent, BoardRequest, BoardState, IntentArgs, IntentEntry, IntentError, IntentProgress, IntentRange, IntentResult,
    IntentWorkspace, IntentWorktree, RunnerReport, Unlabelled, WireToolResult,
};
pub use card_database::CardDatabase;
pub use decision::{Answer, Ask, Card as DecisionCard, Decision, Evidence, Pin, State as DecisionState, Variant};
pub use cards::{default_organization, AgentRecord, ElementInfo, RunnerSpec};
pub use event_source::{EventAction, EventChannel, EventLogEntry, EventRule, EventSourceRecord, StandardWebhook};
pub use chat::{ChatMessage, ChatRecord, Typing as ChatTyping};
pub use file_tree::FileTreeRecord;
pub use sketch::{SketchItem, SketchKind};
pub use image_group::{Direction, ImageGroup};
pub use image_card::{Failure, ImageFiles, ImageRecord, Inspected, Kind, Stored};
pub use orchestrator_handoff::from_swift as state_from_swift;
pub use orchestrator::{login_shell_path, Options, Orchestrator, TerminalLine, Turn};
pub use post_it::PostItRecord;
pub use sandbox::wrap_command;
pub use process_inspector::{ListeningPort, ProcessInspector, RunnerStats, Sample};
pub use transcript_context::TranscriptContext;
pub use video_files::VideoTools;
