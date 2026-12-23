use std::collections::HashMap;

use serde_json::{json, Map, Value};

use connections::{find_element, Connection, Element, ElementKind, Elements, Reply, ToolContent, ToolDefinition, ToolProvider, ToolResult, Uuid};

use crate::card_tools::connected;
use crate::orchestrator::{is_inline_space, plain, Relayed, Turn};

/// `element_remove`, `element_connect` and `element_disconnect`: an agent tidies its board,
/// including what it didn't put there. Every removal an agent asks for, here or through the
/// older single-element tools, goes through `Turn::remove_elements`, which decides whether the
/// user confirms it first.
pub(crate) struct RemovalTools;

fn end() -> Value {
    json!({"type": "string", "description": "An element's name or id, as list_peers shows it. Use the id when two share a name."})
}

impl<'a> ToolProvider<Turn<'a>> for RemovalTools {
    fn instructions(&self, _turn: &mut Turn<'a>, _caller: Uuid) -> Option<String> {
        Some(
            "element_remove takes elements off your board, connected to you or not: agents, runners, post-its, images, videos, \
             browsers, simulators, file trees. One element you made yourself goes at once. Several in one call, or anything \
             you didn't make (list_peers says who made each), waits for the user to allow it in the board; when they refuse, \
             or the board is closed, nothing is removed. You can't remove your own card. element_connect draws a line between \
             two elements of your board, as the user would; element_disconnect removes lines and always waits for the user to allow it."
                .to_string(),
        )
    }

    fn tools(&self, _turn: &mut Turn<'a>, _caller: Uuid) -> Vec<ToolDefinition> {
        vec![
            ToolDefinition::with_schema(
                "element_remove",
                "Removes elements from your board, connected to you or not: an agent or runner is ended and its card removed, \
                 a post-it, image or video goes with its content, a browser or simulator is closed. One element you made goes \
                 at once; several, or any you didn't make, wait for the user to allow it in the board, and nothing is removed \
                 when they refuse. Never your own card.",
                json!({"type": "object", "properties": {
                    "elements": {"type": "array", "items": {"type": "string"}, "description": "Each element's name or id, as list_peers shows it. Use the id when two share a name."},
                }, "required": ["elements"]}),
            ),
            ToolDefinition::with_schema(
                "element_connect",
                "Draws a line between two elements of your board, as the user would; neither needs to be you. Any two different elements that aren't connected yet can be.",
                json!({"type": "object", "properties": {"a": end(), "b": end()}, "required": ["a", "b"]}),
            ),
            ToolDefinition::with_schema(
                "element_disconnect",
                "Removes lines between elements of your board. Always waits for the user to allow it in the board; nothing changes when they refuse or the board is closed.",
                json!({"type": "object", "properties": {
                    "connections": {"type": "array", "description": "The lines to remove, each by its two ends.", "items": {
                        "type": "object", "properties": {"a": end(), "b": end()}, "required": ["a", "b"]}},
                }, "required": ["connections"]}),
            ),
        ]
    }

    fn call(&mut self, turn: &mut Turn<'a>, name: &str, arguments: &Map<String, Value>, caller: Uuid, reply: Reply) {
        match name {
            "element_connect" => reply.send(match ends(turn, arguments, caller) {
                Err(refusal) => ToolResult::error(refusal),
                Ok((a, b)) if a.id == b.id => ToolResult::error("An element can't be connected to itself."),
                Ok((a, b)) if turn.bus.graph().connection_between(a.id, b.id).is_some() => ToolResult::error(format!("“{}” and “{}” are already connected.", a.name, b.name)),
                Ok((a, b)) => {
                    turn.connect(a.id, b.id);
                    ToolResult::text(format!("Connected “{}” and “{}”.", a.name, b.name))
                }
            }),
            "element_disconnect" => disconnect(turn, arguments, caller, reply),
            "element_remove" => {
                let given: Vec<&str> = arguments.get("elements").and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_str).map(|address| address.trim_matches(is_inline_space)).filter(|address| !address.is_empty()).collect();
                if given.is_empty() {
                    return reply.send(ToolResult::error("Give `elements`: the names or ids to remove, as list_peers shows them."));
                }
                let mut ids: Vec<Uuid> = Vec::new();
                for address in given {
                    match on_board(turn, Some(&json!(address)), caller) {
                        Err(refusal) => return reply.send(ToolResult::error(format!("{refusal} Nothing was removed."))),
                        Ok(found) => {
                            if !ids.contains(&found.id) {
                                ids.push(found.id);
                            }
                        }
                    }
                }
                turn.remove_elements(ids, caller, plain(reply))
            }
            _ => reply.send(ToolResult::error(format!("Unknown tool “{name}”."))),
        }
    }
}

/// The element of the caller's board that `address` names, or why there isn't exactly one.
pub(crate) fn on_board(turn: &Turn, address: Option<&Value>, caller: Uuid) -> Result<Element, String> {
    let all = turn.bus.elements_on_board_of(caller, &turn.board);
    let address = address.and_then(Value::as_str).unwrap_or("").trim_matches(is_inline_space);
    let found = find_element(address, &all).ok_or_else(|| format!("Nothing named “{address}” is on your board; list_peers shows what is."))?;
    let twins = all.iter().filter(|element| element.name.to_lowercase() == found.name.to_lowercase()).count();
    if twins > 1 && !address.contains(&found.id.to_string()) {
        return Err(format!("{twins} elements are named “{}”; give the id of the one you mean.", found.name));
    }
    Ok(found.clone())
}

/// The two ends `pair` names.
fn ends(turn: &Turn, pair: &Map<String, Value>, caller: Uuid) -> Result<(Element, Element), String> {
    Ok((on_board(turn, pair.get("a"), caller)?, on_board(turn, pair.get("b"), caller)?))
}

fn disconnect(turn: &mut Turn, arguments: &Map<String, Value>, caller: Uuid, reply: Reply) {
    let mut lines: Vec<Connection> = Vec::new();
    let mut names: Vec<String> = Vec::new();
    for pair in arguments.get("connections").and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_object) {
        let (a, b) = match ends(turn, pair, caller) {
            Ok(ends) => ends,
            Err(refusal) => return reply.send(ToolResult::error(format!("{refusal} Nothing changed."))),
        };
        let Some(line) = turn.bus.graph().connection_between(a.id, b.id).cloned() else {
            return reply.send(ToolResult::error(format!("“{}” and “{}” aren't connected. Nothing changed.", a.name, b.name)));
        };
        if !lines.iter().any(|known| known.id == line.id) {
            lines.push(line);
            names.push(format!("{} - {}", a.name, b.name));
        }
    }
    if lines.is_empty() {
        return reply.send(ToolResult::error("Give `connections`: the lines to remove, each by its two ends `a` and `b`."));
    }
    let items = names.iter().map(|name| ("connection".to_string(), name.clone())).collect();
    turn.confirm_removal(
        items,
        caller,
        Box::new(move |turn, refused| {
            if let Some(refused) = refused {
                return reply.send(refused);
            }
            lines.iter().for_each(|line| turn.disconnect_line(line.id));
            let count = if lines.len() == 1 { "the line".to_string() } else { format!("{} lines", lines.len()) };
            reply.send(ToolResult::text(format!("Removed {count}: {}.", names.join(", "))))
        }),
    );
}

/// Removes the `kind` element connected to `caller` that `address` names, or the only one,
/// under the rule of `Turn::remove_elements`.
pub(crate) fn close(turn: &mut Turn, kind: &ElementKind, word: &str, address: Option<&Value>, caller: Uuid, done: Relayed) {
    match connected(turn, kind, word, address, caller) {
        Ok(element) => turn.remove_elements(vec![element.id], caller, done),
        Err(refusal) => done(turn, ToolResult::error(refusal)),
    }
}

/// What the removal rule makes of a request.
#[derive(Debug, PartialEq)]
pub(crate) enum Verdict {
    /// The caller named its own card.
    OwnCard,
    /// None of what was named is on the board.
    Gone,
    /// Goes at once.
    Go,
    /// Waits for the user.
    Ask,
}

/// The one rule for every removal an agent asks for: exactly one element it made itself goes at
/// once; more than one, or anything it didn't make, waits for the user. Never the caller's own
/// card. `asked` is what the caller named, `found` what of it is still on the board, `makers`
/// says who made what.
pub(crate) fn verdict(caller: Uuid, asked: &[Uuid], found: &[Uuid], makers: &HashMap<Uuid, Uuid>) -> Verdict {
    if asked.contains(&caller) {
        Verdict::OwnCard
    } else if found.is_empty() {
        Verdict::Gone
    } else if found.len() > 1 || found.iter().any(|id| makers.get(id) != Some(&caller)) {
        Verdict::Ask
    } else {
        Verdict::Go
    }
}

fn text_of(result: &ToolResult) -> String {
    result.content.iter().filter_map(|content| if let ToolContent::Text(text) = content { Some(text.as_str()) } else { None }).collect::<Vec<_>>().join("\n")
}

impl Turn<'_> {
    /// Asks the user, in a board, to allow `caller` to remove `items` (each a kind and a name).
    /// `then` gets none when they allow it; else the refusal to answer the agent with.
    pub(crate) fn confirm_removal(&mut self, items: Vec<(String, String)>, caller: Uuid, then: Box<dyn FnOnce(&mut Turn, Option<ToolResult>) + Send>) {
        let asker = self.record(caller).map(|record| record.name.clone()).unwrap_or_default();
        let items: Vec<Value> = items.into_iter().map(|(kind, name)| json!({"kind": kind, "name": name})).collect();
        let arguments = json!({"asker": asker, "items": items}).as_object().cloned().unwrap_or_default();
        self.relay_then(
            "board_confirm_removal",
            &arguments,
            caller,
            Box::new(move |turn, answer| {
                let text = text_of(&answer);
                then(
                    turn,
                    if answer.is_error {
                        Some(ToolResult::error(format!("Nothing was removed. {text}")))
                    } else if text == "allowed" {
                        None
                    } else {
                        Some(ToolResult::error("The user refused. Nothing was removed."))
                    },
                )
            }),
        );
    }

    /// Removes `ids` for the agent `caller`, as `verdict` says; refused, or no board open:
    /// nothing goes.
    pub(crate) fn remove_elements(&mut self, ids: Vec<Uuid>, caller: Uuid, done: Relayed) {
        let targets: Vec<Element> = ids.iter().filter_map(|id| self.board.element(*id)).collect();
        let found: Vec<Uuid> = targets.iter().map(|target| target.id).collect();
        match verdict(caller, &ids, &found, &self.bus.makers) {
            Verdict::OwnCard => done(self, ToolResult::error("You can't remove your own card. Nothing was removed.")),
            Verdict::Gone => done(self, ToolResult::error("That is no longer on the board.")),
            Verdict::Go => self.finish_removal(targets, caller, done),
            Verdict::Ask => {
                let items = targets.iter().map(|target| (target.kind.0.clone(), target.name.clone())).collect();
                self.confirm_removal(
                    items,
                    caller,
                    Box::new(move |turn, refused| match refused {
                        Some(refused) => done(turn, refused),
                        None => turn.finish_removal(targets, caller, done),
                    }),
                );
            }
        }
    }

    fn finish_removal(&mut self, targets: Vec<Element>, caller: Uuid, done: Relayed) {
        let mut removed: Vec<String> = Vec::new();
        let mut on_boards: Vec<Value> = Vec::new();
        // Looked up again: the user may have removed some while the question was open.
        for target in &targets {
            let id = target.id;
            if self.board.element(id).is_none() {
                continue;
            }
            removed.push(format!("“{}” ({})", target.name, target.kind.0));
            if self.record(id).is_some() {
                self.remove(id, None);
            } else if self.post_it(id).is_some() {
                self.remove_post_it(id, None);
            } else if self.image(id).is_some() {
                self.remove_image(id, None);
            } else if self.file_tree(id).is_some() {
                self.remove_file_tree(id, None);
            } else if self.chat(id).is_some() {
                self.remove_chat(id, None);
            } else {
                on_boards.push(json!(id.to_string()));
            }
        }
        let summary = if removed.is_empty() { "Nothing was left to remove.".to_string() } else { format!("Removed {}.", removed.join(", ")) };
        if on_boards.is_empty() {
            return done(self, ToolResult::text(summary));
        }
        let arguments = json!({"ids": on_boards}).as_object().cloned().unwrap_or_default();
        self.relay_then("board_remove", &arguments, caller, Box::new(move |turn, answer| done(turn, if answer.is_error { answer } else { ToolResult::text(summary) })));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ids() -> (Uuid, Uuid, Uuid, Uuid) {
        (Uuid::new(), Uuid::new(), Uuid::new(), Uuid::new())
    }

    #[test]
    fn one_element_the_caller_made_goes_at_once() {
        let (caller, note, _, _) = ids();
        let makers = HashMap::from([(note, caller)]);
        assert_eq!(verdict(caller, &[note], &[note], &makers), Verdict::Go);
    }

    #[test]
    fn several_elements_wait_even_when_all_are_the_callers() {
        let (caller, one, two, _) = ids();
        let makers = HashMap::from([(one, caller), (two, caller)]);
        assert_eq!(verdict(caller, &[one, two], &[one, two], &makers), Verdict::Ask);
    }

    #[test]
    fn an_element_made_by_another_or_the_user_waits() {
        let (caller, other, theirs, users) = ids();
        let makers = HashMap::from([(theirs, other)]);
        assert_eq!(verdict(caller, &[theirs], &[theirs], &makers), Verdict::Ask);
        assert_eq!(verdict(caller, &[users], &[users], &makers), Verdict::Ask);
    }

    #[test]
    fn the_callers_own_card_is_never_removed() {
        let (caller, note, _, _) = ids();
        let makers = HashMap::from([(note, caller), (caller, caller)]);
        assert_eq!(verdict(caller, &[note, caller], &[note, caller], &makers), Verdict::OwnCard);
        assert_eq!(verdict(caller, &[caller], &[caller], &makers), Verdict::OwnCard);
    }

    #[test]
    fn what_left_the_board_meanwhile_is_gone() {
        let (caller, note, _, _) = ids();
        assert_eq!(verdict(caller, &[note], &[], &HashMap::new()), Verdict::Gone);
    }
}
