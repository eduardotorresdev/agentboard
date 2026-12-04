//! List events as deltas (docs/bus.md, "Pushed events"; protocol 12), as the Swift core's
//! `BoardDeltas`: each list-shaped event goes to a board in full once per connection, then only
//! what changed, as `{"delta":{"kind":…,"added":[…],"changed":[…],"removed":["id",…]}}`; a card
//! event goes as a `cards` delta. Works on the JSON, so the same code serves every kind.

use std::collections::{HashMap, HashSet};
use std::time::Instant;

use serde_json::{json, Value};

use crate::RunnerReport;

const LISTS: [&str; 5] = ["connections", "attention", "decisions", "imageGroups", "elements"];

/// The protocol version that speaks deltas.
pub const VERSION: i64 = 12;

/// One connection's side: per kind, the last list sent (core) or applied (board).
#[derive(Default)]
pub struct BoardDeltas {
    lists: HashMap<String, Vec<(String, Value)>>,
}

impl BoardDeltas {
    /// Core side: what to send a board instead of `event`; none when nothing changed.
    pub fn outgoing(&mut self, event: &[u8]) -> Option<Vec<u8>> {
        let Some((kind, value)) = parse(event) else { return Some(event.to_vec()) };
        let part = match kind.as_str() {
            "cardAdded" => Some("added"),
            "cardUpdated" => Some("changed"),
            "cardRemoved" => Some("removed"),
            _ => None,
        };
        if let Some(part) = part {
            let item = value.get("_0").cloned().unwrap_or(Value::Null);
            let mut delta = json!({"kind": "cards", "added": [], "changed": [], "removed": []});
            delta[part] = json!([item]);
            return Some(encode(json!({ "delta": delta })));
        }
        let Some(new) = LISTS.contains(&kind.as_str()).then(|| items(&value)).flatten() else { return Some(event.to_vec()) };
        let Some(old) = self.lists.insert(kind.clone(), new.clone()) else { return Some(event.to_vec()) };
        let new_ids: HashSet<&String> = new.iter().map(|(id, _)| id).collect();
        let old_ids: HashSet<&String> = old.iter().map(|(id, _)| id).collect();
        let kept: Vec<&(String, Value)> = new.iter().filter(|(id, _)| old_ids.contains(id)).collect();
        let old_kept: Vec<&String> = old.iter().map(|(id, _)| id).filter(|id| new_ids.contains(id)).collect();
        // A delta can't say the order changed: then the whole list again.
        let in_order = old_kept == kept.iter().map(|(id, _)| id).collect::<Vec<_>>()
            && new.iter().take(kept.len()).map(|(id, _)| id).eq(kept.iter().map(|(id, _)| id));
        if !in_order {
            return Some(event.to_vec());
        }
        let before: HashMap<&String, &Value> = old.iter().map(|(id, item)| (id, item)).collect();
        let changed: Vec<&Value> = kept.iter().filter(|(id, item)| before.get(id) != Some(&item)).map(|(_, item)| item).collect();
        let added: Vec<&Value> = new.iter().skip(kept.len()).map(|(_, item)| item).collect();
        let removed: Vec<&String> = old.iter().map(|(id, _)| id).filter(|id| !new_ids.contains(id)).collect();
        if added.is_empty() && changed.is_empty() && removed.is_empty() {
            return None;
        }
        Some(encode(json!({"delta": {"kind": kind, "added": added, "changed": changed, "removed": removed}})))
    }

    /// Board side: the events `event` stands for, as a core of protocol 11 would have sent them.
    pub fn incoming(&mut self, event: &[u8]) -> Vec<Vec<u8>> {
        let Some((kind, value)) = parse(event) else { return vec![event.to_vec()] };
        if LISTS.contains(&kind.as_str()) {
            if let Some(list) = items(&value) {
                self.lists.insert(kind, list);
            }
            return vec![event.to_vec()];
        }
        let Some(delta_kind) = value.get("kind").and_then(Value::as_str).filter(|_| kind == "delta") else { return vec![event.to_vec()] };
        let part = |name: &str| value.get(name).and_then(Value::as_array).cloned().unwrap_or_default();
        let (added, changed, removed) = (part("added"), part("changed"), part("removed"));
        if delta_kind == "cards" {
            let named = |name: &str, items: &[Value]| items.iter().map(|item| encode(json!({ name: { "_0": item } }))).collect::<Vec<_>>();
            return [named("cardAdded", &added), named("cardUpdated", &changed), named("cardRemoved", &removed)].concat();
        }
        // A delta always follows its kind's full list on the same connection.
        let Some(list) = self.lists.get_mut(delta_kind) else { return vec![] };
        list.retain(|(id, _)| !removed.iter().any(|gone| gone.as_str() == Some(id)));
        for item in changed.into_iter().chain(added) {
            let Some(id) = item.get("id").and_then(Value::as_str).map(str::to_owned) else { continue };
            match list.iter_mut().find(|(other, _)| *other == id) {
                Some(entry) => entry.1 = item,
                None => list.push((id, item)),
            }
        }
        let items: Vec<&Value> = list.iter().map(|(_, item)| item).collect();
        vec![encode(json!({ delta_kind: { "_0": items } }))]
    }
}

/// What the core last sent one board of protocol 12: its lists, for deltas, and its runners.
#[derive(Default)]
pub(crate) struct BoardFeed {
    pub(crate) deltas: BoardDeltas,
    /// The runners it shows (`watchRunners`): the only ones it gets stats for.
    pub(crate) watched: HashSet<connections::Uuid>,
    pub(crate) runners: Option<RunnerReport>,
    pub(crate) runners_sent: Option<Instant>,
    /// A report waits for the second to be up.
    pub(crate) runners_due: bool,
    /// It asked for media (`wantMedia`): pictures added or replaced are pushed to it.
    pub(crate) wants_media: bool,
    /// The files already pushed to it, never pushed twice.
    pub(crate) media_sent: HashSet<String>,
}

fn parse(event: &[u8]) -> Option<(String, Value)> {
    let Value::Object(object) = serde_json::from_slice(event).ok()? else { return None };
    if object.len() != 1 {
        return None;
    }
    object.into_iter().next()
}

fn items(value: &Value) -> Option<Vec<(String, Value)>> {
    value.get("_0")?.as_array()?.iter().map(|item| Some((item.get("id")?.as_str()?.to_owned(), item.clone()))).collect()
}

fn encode(value: Value) -> Vec<u8> {
    serde_json::to_vec(&value).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn list(kind: &str, items: Value) -> Vec<u8> {
        encode(json!({ kind: { "_0": items } }))
    }

    fn value(data: &[u8]) -> Value {
        serde_json::from_slice(data).unwrap()
    }

    #[test]
    fn a_list_goes_full_once_then_as_what_changed_and_comes_back_whole() {
        let (mut core, mut board) = (BoardDeltas::default(), BoardDeltas::default());
        let first = list("attention", json!([{"id": "a", "n": 1}, {"id": "b", "n": 1}, {"id": "c", "n": 1}]));
        assert_eq!(core.outgoing(&first), Some(first.clone()));
        assert_eq!(board.incoming(&first), vec![first.clone()]);
        assert_eq!(core.outgoing(&first), None);

        let next = list("attention", json!([{"id": "a", "n": 2}, {"id": "c", "n": 1}, {"id": "d", "n": 1}]));
        let delta = core.outgoing(&next).unwrap();
        assert_eq!(value(&delta), json!({"delta": {"kind": "attention", "added": [{"id": "d", "n": 1}], "changed": [{"id": "a", "n": 2}], "removed": ["b"]}}));
        assert_eq!(board.incoming(&delta).iter().map(|data| value(data)).collect::<Vec<_>>(), vec![value(&next)]);

        // Reordered: the whole list again.
        let reordered = list("attention", json!([{"id": "c", "n": 1}, {"id": "a", "n": 2}, {"id": "d", "n": 1}]));
        assert_eq!(core.outgoing(&reordered), Some(reordered));
    }

    #[test]
    fn card_events_go_as_a_cards_delta() {
        let (mut core, mut board) = (BoardDeltas::default(), BoardDeltas::default());
        let removed = encode(json!({"cardRemoved": {"_0": "x"}}));
        let delta = core.outgoing(&removed).unwrap();
        assert_eq!(value(&delta), json!({"delta": {"kind": "cards", "added": [], "changed": [], "removed": ["x"]}}));
        assert_eq!(board.incoming(&delta), vec![removed]);
        let other = encode(json!({"runners": {"_0": {}}}));
        assert_eq!(core.outgoing(&other), Some(other));
    }
}
