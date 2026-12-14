use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use runtime::CoreBoard;

use connections::{find_element, BoardName, Element, ElementKind, Reply, ToolDefinition, ToolProvider, ToolResult, Uuid};

use crate::board_protocol::{now, only, BoardEvent};
use crate::file_tree::FileTreeRecord;
use crate::orchestrator::{is_inline_space, BoardView, Turn};

/// A chat card has a file tree card's shape: a named frame in a worktree. The core keeps it
/// and its messages, so `chat_send` works with no board open and every board shows the same.
pub type ChatRecord = FileTreeRecord;

/// One message in a chat card: the user's (`mine`), or an agent's. A card joined to more than
/// one agent is a group: the user's message goes to every agent, or only to those it names with
/// `@Name`, and an agent's reaches the user and the agents it names. `agent` is who wrote it,
/// for the user's the first agent it reached. `time` is seconds since 2001, as Swift's `Date`.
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
    /// The agents it reached. Empty in messages from before groups: the user's went to `agent`,
    /// an agent's to the user alone.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub to: Vec<Uuid>,
}

/// An agent writing an answer in a chat: a message reached it there, and it has neither answered
/// with `chat_send` nor ended its turn (its `Stop` hook) since. Boards show "typing…" for it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Typing {
    pub chat: Uuid,
    pub agent: Uuid,
}

/// Most an agent's message holds: the user reads it at a glance.
pub const LIMIT: usize = 2000;

pub fn chat_kind() -> ElementKind {
    ElementKind("chat".into())
}

/// The prompt an agent gets for a message in a chat: from the user, or from agent `from`, with
/// the paths of the files attached. In a group, `others` names the other agents in it.
pub fn prompt(chat: &str, from: Option<&str>, text: &str, files: &[String], others: &[String]) -> String {
    let mut prompt = match from {
        Some(from) => format!("Message from {from} in chat “{chat}” (answer with chat_send):"),
        None => format!("Message from chat “{chat}” (answer with chat_send):"),
    };
    if !others.is_empty() {
        prompt.push_str(&format!(
            "\n(A group with the user and {}: what you send reaches the user; write @Name in it to reach one of them too, only when they must act.)",
            others.join(", ")
        ));
    }
    prompt.push_str(&format!("\n\n{text}"));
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

/// The agents `text` names with `@Name` (case ignored), a longer name before one it starts with.
pub fn mentions(text: &str, agents: &[Element]) -> Vec<Uuid> {
    let mut rest = text.to_lowercase();
    let mut sorted: Vec<&Element> = agents.iter().collect();
    sorted.sort_by_key(|agent| std::cmp::Reverse(agent.name.chars().count()));
    let mut found = Vec::new();
    for agent in sorted {
        let needle = format!("@{}", agent.name.to_lowercase());
        let hit = rest.match_indices(&needle).map(|(at, _)| at).find(|at| {
            let before = rest[..*at].chars().next_back();
            let after = rest[at + needle.len()..].chars().next();
            before.is_none_or(|c| !c.is_alphanumeric()) && after.is_none_or(|c| !c.is_alphanumeric())
        });
        if let Some(at) = hit {
            rest.replace_range(at..at + needle.len(), &" ".repeat(needle.len()));
            found.push(agent.id);
        }
    }
    found
}

/// The agents a line joins to chat card `chat`.
fn members(turn: &mut Turn, chat: Uuid) -> Vec<Element> {
    turn.bus.peers_of_kind(chat, &ElementKind::agent(), &turn.board)
}

/// The names of the group's agents but `id`: none when the chat has one agent.
fn others(members: &[Element], id: Uuid) -> Vec<String> {
    if members.len() < 2 {
        return Vec::new();
    }
    members.iter().filter(|member| member.id != id).map(|member| member.name.clone()).collect()
}

/// Types `text` into each of `to` as a prompt from the chat; the ones it reached, and why not
/// for the others ("Name: reason").
fn reach(turn: &mut Turn, chat: &str, from: Option<&str>, text: &str, files: &[String], to: &[Uuid], members: &[Element], urgent: bool) -> (Vec<Uuid>, Vec<String>) {
    let (mut reached, mut missed) = (Vec::new(), Vec::new());
    for &id in to {
        let name = members.iter().find(|member| member.id == id).map_or_else(|| id.to_string(), |member| member.name.clone());
        match turn.board.prompt_blocker(id) {
            Some(reason) => missed.push(format!("{name}: {reason}")),
            None => {
                turn.board.prompt(id, &prompt(chat, from, text, files, &others(members, id)), urgent);
                reached.push(id);
            }
        }
    }
    (reached, missed)
}

/// The prompt reached `reached` in chat `chat`: they are writing an answer now.
fn typing(turn: &mut Turn, chat: Uuid, reached: &[Uuid]) {
    turn.board.set_typing(|typing| {
        for &agent in reached {
            if !typing.contains(&Typing { chat, agent }) {
                typing.push(Typing { chat, agent });
            }
        }
    });
}

/// The user's message from a chat card: typed into the agents' terminals as a prompt and kept in
/// the card. `group` (a board that shows the card as a group): to the agents it names with `@`,
/// else to every agent joined to the card; otherwise to `agent` alone. `reply_to`, an agent's
/// message in the chat, sends it to that message's author alone. Why not, when none takes it.
// shortcut: when some take it and others can't, those others miss it silently; tell the board if users trip on it.
pub(crate) fn send_chat(turn: &mut Turn, chat: Uuid, agent: Uuid, text: &str, files: Vec<String>, group: bool, reply_to: Option<Uuid>, urgent: bool) -> Result<(), String> {
    let text = text.trim();
    let name = turn.chat(chat).map(|record| record.name.clone()).ok_or("the chat isn't on the board")?;
    if text.is_empty() && files.is_empty() {
        return Err("it is empty".to_string());
    }
    check_files(&files)?;
    let members = members(turn, chat);
    let author = match reply_to {
        Some(id) => Some(
            turn.chat_messages.iter().find(|message| message.id == id && message.chat == chat && !message.mine)
                .map(|message| message.agent).ok_or("the message it answers isn't in the chat")?,
        ),
        None => None,
    };
    let to = match (author, group) {
        (Some(author), _) => vec![author],
        (None, true) => Some(mentions(text, &members)).filter(|named| !named.is_empty()).unwrap_or_else(|| members.iter().map(|member| member.id).collect()),
        (None, false) => vec![agent],
    };
    if to.is_empty() {
        return Err("no agent is connected to the chat".to_string());
    }
    let (reached, missed) = reach(turn, &name, None, text, &files, &to, &members, urgent);
    let Some(&first) = reached.first() else { return Err(missed.join("; ")) };
    typing(turn, chat, &reached);
    turn.board.add_chat_messages(vec![ChatMessage { id: Uuid::new(), chat, agent: first, mine: true, text: text.to_string(), time: now(), files, to: reached }]);
    Ok(())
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

    /// Changes who is writing an answer; boards hear of the whole list when it changed.
    pub(crate) fn set_typing(&mut self, change: impl FnOnce(&mut Vec<Typing>)) {
        let before = self.chat_typing.clone();
        change(&mut self.chat_typing);
        if self.chat_typing != before {
            let typing = self.chat_typing.clone();
            self.broadcast(&BoardEvent::ChatTyping(only(typing)), None);
        }
    }

    /// Forgets the messages with `agent` in `chat`, or in every chat; boards hear of each chat cleared.
    pub(crate) fn clear_chats(&mut self, agent: Uuid, chat: Option<Uuid>) {
        let cleared: Vec<Uuid> = self.chats.iter().map(|record| record.id).filter(|id| chat.is_none_or(|chat| chat == *id))
            .filter(|id| self.chat_messages.iter().any(|message| message.chat == *id && message.agent == agent)).collect();
        self.set_typing(|typing| typing.retain(|entry| entry.agent != agent || chat.is_some_and(|chat| entry.chat != chat)));
        for chat in cleared {
            self.chat_messages.retain(|message| !(message.chat == chat && message.agent == agent));
            self.save(|database| database.clear_chat_messages(chat, agent));
            self.broadcast(&BoardEvent::ChatCleared { chat, agent }, None);
        }
    }
}

/// `chat_send`: the caller's answer, in the chat card connected to it. Run by the core, so it
/// works with no board open.
pub(crate) struct ChatTools;

impl<'a> ToolProvider<Turn<'a>> for ChatTools {
    fn tools(&self, _turn: &mut Turn<'a>, _caller: Uuid) -> Vec<ToolDefinition> {
        vec![ToolDefinition::with_schema(
            "chat_send",
            "Writes to a chat card connected to you, where the user reads it formatted: write it in markdown or HTML (headings, lists, tables, code, links). When a message comes from a chat, answer it with this, not in your terminal. In a chat joined to more agents, write @Name to reach one of them too. Send pictures, PDFs or any other file with `files`: the user sees them in the message and opens them with a tap. An .html file there is a page: the user sees it live in the message, its styles and scripts running, and opens it large; send one for what a message can't hold (a report, a chart, a mockup), self-contained in the one file. Be brief: at most 2000 characters; the user reads it at a glance. `chat` names the card, needed only when more than one is connected to you.",
            json!({"type": "object", "properties": {
                "text": {"type": "string", "description": "The message, in markdown or HTML; may be empty when sending files."},
                "chat": {"type": "string", "description": "Name or id of the chat card."},
                "files": {"type": "array", "items": {"type": "string"}, "description": "Absolute paths of files to send with the message."},
                "now": {"type": "boolean", "description": "While the agents you name are busy with a task, interrupts them so they read this now instead of after it. Only when it can't wait."},
            }, "required": []}),
        ), ToolDefinition::with_schema(
            "chat_rename",
            "Gives a chat card connected to you a new title, the one the user sees on the board. `chat` names the card, needed only when more than one is connected to you.",
            json!({"type": "object", "properties": {
                "name": {"type": "string", "description": "The new title, a few words."},
                "chat": {"type": "string", "description": "Name or id of the chat card."},
            }, "required": ["name"]}),
        )]
    }

    fn call(&mut self, turn: &mut Turn<'a>, name: &str, arguments: &Map<String, Value>, caller: Uuid, reply: Reply) {
        let answer = match name {
            "chat_rename" => rename(turn, arguments, caller),
            _ => send(turn, arguments, caller),
        };
        reply.send(answer.map_or_else(ToolResult::error, ToolResult::text))
    }
}

/// The chat card connected to `caller` that `chat` names, or its only one.
fn connected_chat(turn: &mut Turn, arguments: &Map<String, Value>, caller: Uuid) -> Result<Element, String> {
    let chats = turn.bus.peers_of_kind(caller, &chat_kind(), &turn.board);
    let wanted = arguments.get("chat").and_then(Value::as_str).map(|chat| chat.trim_matches(is_inline_space)).filter(|chat| !chat.is_empty());
    match (wanted, chats.as_slice()) {
        (_, []) => Err("No chat card connected to you matches; the user connects one with a line.".to_string()),
        (Some(wanted), _) => find_element(wanted, &chats).cloned().ok_or("No chat card connected to you matches; the user connects one with a line.".to_string()),
        (None, [only]) => Ok(only.clone()),
        (None, _) => {
            let names = chats.iter().map(|chat| chat.name.as_str()).collect::<Vec<_>>().join(", ");
            Err(format!("More than one chat is connected to you; name one with `chat`: {names}."))
        }
    }
}

/// `chat_rename`: the card's new title, one line of visible text.
fn rename(turn: &mut Turn, arguments: &Map<String, Value>, caller: Uuid) -> Result<String, String> {
    let name = arguments.get("name").and_then(Value::as_str).and_then(BoardName::clean).ok_or("`name` is empty.")?;
    let chat = connected_chat(turn, arguments, caller)?;
    turn.board.update_chat(chat.id, None, |record| record.name = name.clone());
    Ok(format!("Renamed chat “{}” to “{name}”.", chat.name))
}

fn send(turn: &mut Turn, arguments: &Map<String, Value>, caller: Uuid) -> Result<String, String> {
    let text = arguments.get("text").and_then(Value::as_str).unwrap_or("").trim();
    let files: Vec<String> = arguments.get("files").and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_str).map(String::from).collect();
    if text.is_empty() && files.is_empty() {
        return Err("`text` and `files` are empty.".to_string());
    }
    check_files(&files)?;
    let chat = connected_chat(turn, arguments, caller)?;
    let count = text.chars().count();
    if count > LIMIT {
        return Err(format!("Too long: {count} characters, at most {LIMIT}. Say less: the user reads it at a glance."));
    }
    let members = members(turn, chat.id);
    let named: Vec<Uuid> = mentions(text, &members).into_iter().filter(|id| *id != caller).collect();
    let from = members.iter().find(|member| member.id == caller).map_or_else(|| "an agent".to_string(), |member| member.name.clone());
    let urgent = arguments.get("now").and_then(Value::as_bool) == Some(true);
    let (reached, missed) = reach(turn, &chat.name, Some(&from), text, &files, &named, &members, urgent);
    // It answered; the agents it named write theirs now.
    turn.board.set_typing(|typing| typing.retain(|entry| !(entry.chat == chat.id && entry.agent == caller)));
    typing(turn, chat.id, &reached);
    turn.board.add_chat_messages(vec![ChatMessage { id: Uuid::new(), chat: chat.id, agent: caller, mine: false, text: text.to_string(), time: now(), files, to: reached }]);
    match missed.is_empty() {
        true => Ok(format!("Sent to chat “{}”.", chat.name)),
        false => Ok(format!("Sent to chat “{}”; it didn't reach {}.", chat.name, missed.join("; "))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mentions_name_agents_by_their_whole_name() {
        let agents = [Element::new(Uuid::new(), "Claude", ElementKind::agent()), Element::new(Uuid::new(), "Claude 2", ElementKind::agent())];
        let (one, two) = (agents[0].id, agents[1].id);
        assert_eq!(mentions("@claude 2 look", &agents), vec![two]);
        assert_eq!(mentions("@Claude, and @Claude 2.", &agents), vec![two, one]);
        assert!(mentions("mail me@claude.dev or @Claudette", &agents).is_empty());
        assert!(mentions("no one", &agents).is_empty());
    }
}
