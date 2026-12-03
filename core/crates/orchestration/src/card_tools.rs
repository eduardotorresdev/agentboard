use serde_json::{json, Map, Value};

use connections::{find_element, BoardName, Element, ElementKind, Reply, ToolDefinition, ToolProvider, ToolResult, Uuid};

use crate::cards::AgentRecord;
use crate::orchestrator::{is_inline_space, Turn};

/// Cards the other tools don't add or close: an agent starts agents and plain terminals next
/// to it, and closes the agents, post-its and browsers connected to it.
pub(crate) struct CardTools;

fn schema(properties: Value, required: &[&str]) -> Value {
    json!({"type": "object", "properties": properties, "required": required})
}

fn which(word: &str) -> Value {
    json!({"type": "string", "description": format!("Which connected {word}, by name or id (as list_peers shows it). Needed only when several are connected.")})
}

fn self_or(what: &str) -> Value {
    json!({"type": "string", "description": format!("Which connected {what}, by name or id (as list_peers shows it). Leave out for yourself.")})
}

/// The provider's own command to wipe or compact its conversation; Codex calls a fresh one `/new`.
fn context_command(provider: &str, clear: bool) -> &'static str {
    match (provider, clear) {
        ("codex", true) => "/new",
        (_, true) => "/clear",
        (_, false) => "/compact",
    }
}

impl<'a> ToolProvider<Turn<'a>> for CardTools {
    fn tools(&self, turn: &mut Turn<'a>, _caller: Uuid) -> Vec<ToolDefinition> {
        let ids: Vec<&str> = turn.providers.iter().map(|provider| provider.id()).collect();
        let agents = turn.providers.iter().map(|provider| format!("{} ({})", provider.id(), provider.title())).collect::<Vec<_>>().join(", ");
        let end = json!({"type": "string", "description": "An element's name or id, as list_peers shows it. Use the id when two share a name."});
        vec![
            ToolDefinition::with_schema(
                "agent_start",
                "Adds an agent card to the board next to you, in your worktree, connected to you, and starts it. Tell it what to do with send_message.",
                schema(
                    json!({
                        "agent": {"type": "string", "enum": ids, "description": format!("Which agent to run: {agents}.")},
                        "name": {"type": "string", "description": "Card name, which is how you address it. Named after the agent when left out."},
                    }),
                    &["agent"],
                ),
            ),
            ToolDefinition::with_schema(
                "agent_close",
                "Ends an agent connected to you and removes its card from the board. Whatever it was doing stops; close only agents you no longer need.",
                schema(json!({"agent": which("agent")}), &[]),
            ),
            ToolDefinition::with_schema(
                "agent_clear",
                "Starts a fresh conversation for an agent connected to you, or for yourself: its context is wiped, as if the user typed the agent's clear command. It runs once the agent can take input.",
                schema(json!({"agent": self_or("agent to clear")}), &[]),
            ),
            ToolDefinition::with_schema(
                "agent_compact",
                "Compacts the conversation of an agent connected to you, or your own: its context is summarized to free room, as if the user typed the agent's compact command. It runs once the agent can take input.",
                schema(json!({"agent": self_or("agent to compact")}), &[]),
            ),
            ToolDefinition::with_schema(
                "terminal_open",
                "Adds a plain terminal (the user's login shell, no command) as a runner card next to you, connected to you. Type into it with runner_input, read it with runner_logs, remove it with runner_close.",
                schema(json!({"name": {"type": "string", "description": "Card name. “terminal” when left out."}}), &[]),
            ),
            ToolDefinition::with_schema("postit_remove", "Takes a connected post-it off the board, with its text.", schema(json!({"postit": which("post-it")}), &[])),
            ToolDefinition::with_schema(
                "element_connect",
                "Draws a line between two elements of your board, as the user would; neither needs to be you. Any two different elements that aren't connected yet can be.",
                schema(json!({"a": end, "b": end}), &["a", "b"]),
            ),
            ToolDefinition::with_schema("browser_close", "Closes a connected browser and removes its card from the board. Needs the board open.", schema(json!({"browser": which("browser")}), &[])),
        ]
    }

    fn call(&mut self, turn: &mut Turn<'a>, name: &str, arguments: &Map<String, Value>, caller: Uuid, reply: Reply) {
        if name == "browser_close" {
            return turn.relay(name, arguments, caller, reply);
        }
        reply.send(answer(turn, name, arguments, caller).map_or_else(ToolResult::error, ToolResult::text))
    }
}

fn answer(turn: &mut Turn, name: &str, arguments: &Map<String, Value>, caller: Uuid) -> Result<String, String> {
    match name {
        "agent_start" | "terminal_open" => {
            let me = turn.record(caller).filter(|me| me.runner.is_none()).cloned().ok_or("Only agents on the board can add cards.")?;
            let card_name = BoardName::argument(arguments.get("name")).map_err(|error| error.to_string())?;
            if name == "terminal_open" {
                let origin = turn.origin(&me, AgentRecord::RUNNER_SIZE);
                let record = turn.add_runner("", card_name.as_deref(), None, Some(caller), &me.worktree, origin);
                return Ok(format!("Opened terminal “{}”, connected to you.", record.name));
            }
            let wanted = arguments.get("agent").and_then(Value::as_str).unwrap_or("").trim_matches(is_inline_space);
            let provider = turn.providers.iter().find(|provider| provider.id() == wanted).or_else(|| turn.providers.iter().find(|provider| provider.title().eq_ignore_ascii_case(wanted))).copied();
            let Some(provider) = provider else {
                let ids = turn.providers.iter().map(|provider| provider.id()).collect::<Vec<_>>().join(", ");
                return Err(format!("No agent “{wanted}”. Give `agent` one of: {ids}."));
            };
            let record = turn.add_agent(provider, card_name.as_deref(), &me);
            Ok(format!("Started agent “{}”, connected to you. Tell it what to do with send_message.", record.name))
        }
        "agent_close" => {
            let element = connected(turn, &ElementKind::agent(), "agent", arguments.get("agent"), caller)?;
            turn.remove(element.id, None);
            Ok(format!("Ended {} and removed its card.", element.name))
        }
        "agent_clear" | "agent_compact" => {
            let given = arguments.get("agent").and_then(Value::as_str).map(|address| address.trim_matches(is_inline_space)).filter(|address| !address.is_empty());
            let me = turn.record(caller).filter(|me| me.runner.is_none()).map(|me| (me.id, me.name.clone()));
            let (id, card_name) = match (given, me) {
                (None, Some(me)) => me,
                (Some(address), Some(me)) if address == me.1 || address == me.0.to_string() => me,
                (None, None) => return Err("Only agents on the board have a conversation to clear; give `agent`.".to_string()),
                _ => {
                    let element = connected(turn, &ElementKind::agent(), "agent", arguments.get("agent"), caller)?;
                    (element.id, element.name)
                }
            };
            let provider = turn.record(id).map(|record| record.provider_id.clone()).unwrap_or_default();
            if let Some(reason) = turn.board.unavailable_reason(id) {
                return Err(format!("{} can't take it now: {reason}.", BoardName::quoted(&card_name)));
            }
            let clear = name == "agent_clear";
            let command = context_command(&provider, clear);
            turn.board.prompt(id, command);
            if clear {
                // The chat cards' tabs with this agent start over with it; with no board open they keep their messages.
                let mut arguments = Map::new();
                arguments.insert("agent".to_string(), Value::String(id.to_string()));
                turn.relay("chat_clear", &arguments, caller, Reply::new(|_| {}));
            }
            let whom = if id == caller { "your".to_string() } else { format!("{}'s", BoardName::quoted(&card_name)) };
            Ok(format!("Sent {command}: {whom} conversation will be {} once it can take input.", if clear { "cleared" } else { "compacted" }))
        }
        "element_connect" => {
            let (a, b) = (on_board(turn, arguments.get("a"), caller)?, on_board(turn, arguments.get("b"), caller)?);
            if a.id == b.id {
                return Err("An element can't be connected to itself.".to_string());
            }
            if turn.bus.graph().connection_between(a.id, b.id).is_some() {
                return Err(format!("“{}” and “{}” are already connected.", a.name, b.name));
            }
            turn.connect(a.id, b.id);
            Ok(format!("Connected “{}” and “{}”.", a.name, b.name))
        }
        "postit_remove" => {
            let element = connected(turn, &ElementKind::post_it(), "post-it", arguments.get("postit"), caller)?;
            turn.remove_post_it(element.id, None);
            Ok(format!("Removed “{}” from the board.", element.name))
        }
        _ => Err(format!("Unknown tool “{name}”.")),
    }
}

/// The element of the caller's board that `address` names, or why there isn't exactly one.
fn on_board(turn: &Turn, address: Option<&Value>, caller: Uuid) -> Result<Element, String> {
    let all = turn.bus.elements_on_board_of(caller, &turn.board);
    let address = address.and_then(Value::as_str).unwrap_or("").trim_matches(is_inline_space);
    let found = find_element(address, &all).ok_or_else(|| format!("Nothing named “{address}” is on your board; list_peers shows what is."))?;
    let twins = all.iter().filter(|element| element.name.to_lowercase() == found.name.to_lowercase()).count();
    if twins > 1 && !address.contains(&found.id.to_string()) {
        return Err(format!("{twins} elements are named “{}”; give the id of the one you mean.", found.name));
    }
    Ok(found.clone())
}

/// The `kind` element connected to `caller` that `address` names, or the only one.
fn connected(turn: &Turn, kind: &ElementKind, word: &str, address: Option<&Value>, caller: Uuid) -> Result<Element, String> {
    let found = turn.bus.peers_of_kind(caller, kind, &turn.board);
    if found.is_empty() {
        return Err(format!("No {word} is connected to you."));
    }
    let names = || found.iter().map(|element| element.name.as_str()).collect::<Vec<_>>().join(", ");
    if let Some(address) = address.and_then(Value::as_str).map(|address| address.trim_matches(is_inline_space)).filter(|address| !address.is_empty()) {
        return find_element(address, &found).cloned().ok_or_else(|| format!("No {word} named “{address}” is connected to you. Connected: {}.", names()));
    }
    match found.as_slice() {
        [only] => Ok(only.clone()),
        _ => Err(format!("Several are connected; say which: {}.", names())),
    }
}
