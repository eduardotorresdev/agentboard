use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use runtime::CoreBoard;

use connections::{find_element, ElementKind, Reply, ToolDefinition, ToolProvider, ToolResult, Uuid};

use crate::board_protocol::{now, only, BoardEvent};
use crate::file_tree::FileTreeRecord;
use crate::orchestrator::{is_inline_space, BoardView, Turn};

/// A chat card has a file tree card's shape: a named frame in a worktree. The core keeps it
/// and its messages, so `chat_send` works with no board open and every board shows the same.
pub type ChatRecord = FileTreeRecord;

/// One message in a chat card: the user's to an agent (`mine`), or the agent's answer.
/// `time` is seconds since 2001, as Swift's `Date`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ChatMessage {
    pub id: Uuid,
    pub chat: Uuid,
    pub agent: Uuid,
    pub mine: bool,
    pub text: String,
    pub time: f64,
    /// Files sent with it, as paths on the core's machine; boards fetch them to open.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub files: Vec<String>,
}

/// Most an agent's message holds: the user reads it at a glance.
pub const LIMIT: usize = 2000;

pub fn chat_kind() -> ElementKind {
    ElementKind("chat".into())
}

/// The prompt an agent gets for the user's message, with the paths of the files the user attached.
pub fn prompt(chat: &str, text: &str, files: &[String]) -> String {
    let mut prompt = format!("Message from chat “{chat}” (answer with chat_send):\n\n{text}");
    if !files.is_empty() {
        prompt.push_str("\n\nAttached files:");
        files.iter().for_each(|file| prompt.push_str(&format!("\n- {file}")));
    }
    prompt
}

/// Why `files` can't go with a message: each must be an absolute path to a file on this machine.
fn check_files(files: &[String]) -> Result<(), String> {
    match files.iter().find(|file| !std::path::Path::new(file).is_absolute() || !std::path::Path::new(file).is_file()) {
        Some(file) => Err(format!("No file at {file}; `files` takes absolute paths of files.")),
        None => Ok(()),
    }
}

impl BoardView<'_> {
    pub(crate) fn chat(&self, id: Uuid) -> Option<&ChatRecord> {
        self.chats.iter().find(|chat| chat.id == id)
    }

    /// Changes a chat card in place, saves it and tells the boards but `sender`.
    pub(crate) fn update_chat(&mut self, id: Uuid, sender: Option<&CoreBoard>, change: impl FnOnce(&mut ChatRecord)) {
        let Some(chat) = self.store.chats.iter_mut().find(|chat| chat.id == id) else { return };
        change(chat);
        let chat = chat.clone();
        self.save(|database| database.save_chat(&chat));
        self.broadcast(&BoardEvent::ChatUpdated(only(chat)), sender);
    }

    /// Keeps the messages it doesn't have yet (by id), in time order, and tells every board.
    /// Returns how many were new.
    pub(crate) fn add_chat_messages(&mut self, messages: Vec<ChatMessage>) -> usize {
        let mut added = Vec::new();
        for message in messages {
            if self.chats.iter().all(|chat| chat.id != message.chat) || self.chat_messages.iter().any(|other| other.id == message.id) || added.iter().any(|other: &ChatMessage| other.id == message.id) {
                continue;
            }
            added.push(message);
        }
        for message in &added {
            let at = self.chat_messages.partition_point(|other| other.time <= message.time);
            self.chat_messages.insert(at, message.clone());
        }
        let count = added.len();
        if count > 0 {
            self.save(|database| added.iter().try_for_each(|message| database.save_chat_message(message)));
            self.broadcast(&BoardEvent::ChatMessages(only(added)), None);
        }
        count
    }

    /// Forgets the messages with `agent` in `chat`, or in every chat; boards hear of each chat cleared.
    pub(crate) fn clear_chats(&mut self, agent: Uuid, chat: Option<Uuid>) {
        let cleared: Vec<Uuid> = self.chats.iter().map(|record| record.id).filter(|id| chat.is_none_or(|chat| chat == *id))
            .filter(|id| self.chat_messages.iter().any(|message| message.chat == *id && message.agent == agent)).collect();
        for chat in cleared {
            self.chat_messages.retain(|message| !(message.chat == chat && message.agent == agent));
            self.save(|database| database.clear_chat_messages(chat, agent));
            self.broadcast(&BoardEvent::ChatCleared { chat, agent }, None);
        }
    }

    /// The user's message from a chat card: typed into the agent's terminal as a prompt and kept
    /// in the card. Why not, when the agent can't take it.
    pub(crate) fn send_chat(&mut self, chat: Uuid, agent: Uuid, text: &str, files: Vec<String>) -> Result<(), String> {
        let text = text.trim();
        let name = self.chat(chat).map(|record| record.name.clone()).ok_or("the chat isn't on the board")?;
        if text.is_empty() && files.is_empty() {
            return Err("it is empty".to_string());
        }
        check_files(&files)?;
        if let Some(reason) = self.prompt_blocker(agent) {
            return Err(reason);
        }
        self.prompt(agent, &prompt(&name, text, &files));
        self.add_chat_messages(vec![ChatMessage { id: Uuid::new(), chat, agent, mine: true, text: text.to_string(), time: now(), files }]);
        Ok(())
    }
}

/// `chat_send`: the caller's answer, in the chat card connected to it. Run by the core, so it
/// works with no board open.
pub(crate) struct ChatTools;

impl<'a> ToolProvider<Turn<'a>> for ChatTools {
    fn tools(&self, _turn: &mut Turn<'a>, _caller: Uuid) -> Vec<ToolDefinition> {
        vec![ToolDefinition::with_schema(
            "chat_send",
            "Writes to a chat card connected to you, where the user reads it formatted as markdown (headings, lists, code, links). When a message comes from a chat, answer it with this, not in your terminal. Send pictures, PDFs or any other file with `files`: the user sees them in the message and opens them with a tap. Be brief: at most 2000 characters; the user reads it at a glance. `chat` names the card, needed only when more than one is connected to you.",
            json!({"type": "object", "properties": {
                "text": {"type": "string", "description": "The message, in markdown; may be empty when sending files."},
                "chat": {"type": "string", "description": "Name or id of the chat card."},
                "files": {"type": "array", "items": {"type": "string"}, "description": "Absolute paths of files to send with the message."},
            }, "required": []}),
        )]
    }

    fn call(&mut self, turn: &mut Turn<'a>, _name: &str, arguments: &Map<String, Value>, caller: Uuid, reply: Reply) {
        reply.send(send(turn, arguments, caller).map_or_else(ToolResult::error, ToolResult::text))
    }
}

fn send(turn: &mut Turn, arguments: &Map<String, Value>, caller: Uuid) -> Result<String, String> {
    let text = arguments.get("text").and_then(Value::as_str).unwrap_or("").trim();
    let files: Vec<String> = arguments.get("files").and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_str).map(String::from).collect();
    if text.is_empty() && files.is_empty() {
        return Err("`text` and `files` are empty.".to_string());
    }
    check_files(&files)?;
    let chats = turn.bus.peers_of_kind(caller, &chat_kind(), &turn.board);
    let wanted = arguments.get("chat").and_then(Value::as_str).map(|chat| chat.trim_matches(is_inline_space)).filter(|chat| !chat.is_empty());
    let chat = match (wanted, chats.as_slice()) {
        (_, []) => return Err("No chat card connected to you matches; the user connects one with a line.".to_string()),
        (Some(wanted), _) => find_element(wanted, &chats).cloned().ok_or("No chat card connected to you matches; the user connects one with a line.")?,
        (None, [only]) => only.clone(),
        (None, _) => {
            let names = chats.iter().map(|chat| chat.name.as_str()).collect::<Vec<_>>().join(", ");
            return Err(format!("More than one chat is connected to you; name one with `chat`: {names}."));
        }
    };
    let count = text.chars().count();
    if count > LIMIT {
        return Err(format!("Too long: {count} characters, at most {LIMIT}. Say less: the user reads it at a glance."));
    }
    turn.board.add_chat_messages(vec![ChatMessage { id: Uuid::new(), chat: chat.id, agent: caller, mine: false, text: text.to_string(), time: now(), files }]);
    Ok(format!("Sent to chat “{}”.", chat.name))
}
