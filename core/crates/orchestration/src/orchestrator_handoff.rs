//! What the orchestrator hands to the core exec'd over it (see `runtime::core_handoff`): what it
//! keeps only in memory. The cards, lines and chats are in the database already.

use std::collections::{HashMap, HashSet};
use std::os::fd::RawFd;
use std::time::Duration;

use runtime::CoreServer;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::attention::AttentionRequest;
use crate::decision::Decision;
use crate::orchestrator::{Orchestrator, Queued};
use connections::Uuid;

type Delivered = Vec<(Uuid, Vec<(Uuid, (String, String))>)>;

#[derive(Default, Serialize, Deserialize)]
struct HandedOff {
    runner_starts: Vec<(Uuid, f64)>,
    attention: Vec<AttentionRequest>,
    decisions: Vec<Decision>,
    pointed_at_decisions: HashSet<Uuid>,
    outboxes: Vec<(Uuid, Vec<Queued>)>,
    pending_launches: Vec<Uuid>,
    delivered_post_its: Delivered,
    delivered_images: Vec<(bool, Delivered)>,
}

fn flat(map: &HashMap<Uuid, HashMap<Uuid, (String, String)>>) -> Delivered {
    map.iter().map(|(agent, items)| (*agent, items.iter().map(|(id, item)| (*id, item.clone())).collect())).collect()
}

impl Orchestrator {
    /// Lets the agents' tool calls finish (up to `wait`, then interrupts them), then execs the
    /// core's binary in place; `to` is the version it updates to. Returns at once.
    pub fn restart(&mut self, wait: Duration, to: Option<String>) {
        let drain = self.store.tool_server.drain();
        let handle = self.store.handle.clone();
        std::thread::spawn(move || {
            let reason = to.map_or(String::new(), |version| format!(" to update to {version}"));
            drain.wait(wait, |seconds| interrupted(&reason, seconds));
            // Returns only when the exec failed: take calls again.
            handle.post(move |orchestrator, server| {
                server.exec(orchestrator);
                drain.end();
            });
        });
    }

    pub(crate) fn hand_off_state(&mut self) -> (Value, Vec<RawFd>) {
        let store = &self.store;
        let mut delivered_images: HashMap<bool, HashMap<Uuid, HashMap<Uuid, (String, String)>>> = HashMap::new();
        for ((video, agent), items) in &store.delivered_images {
            delivered_images.entry(*video).or_default().insert(*agent, items.clone());
        }
        let state = HandedOff {
            runner_starts: store.runner_starts.iter().map(|(id, start)| (*id, *start)).collect(),
            attention: store.attention.clone(),
            decisions: store.decisions.clone(),
            pointed_at_decisions: store.pointed_at_decisions.clone(),
            outboxes: store.agent_endpoints.iter().filter(|(_, endpoint)| !endpoint.outbox.is_empty()).map(|(id, endpoint)| (*id, endpoint.outbox.iter().map(Queued::copy).collect())).collect(),
            pending_launches: store.pending_launches.clone(),
            delivered_post_its: flat(&store.delivered_post_its),
            delivered_images: delivered_images.iter().map(|(video, map)| (*video, flat(map))).collect(),
        };
        (serde_json::to_value(state).unwrap_or(Value::Null), store.tool_server.listener().into_iter().collect())
    }

    pub(crate) fn resume_from(&mut self, server: &mut CoreServer<Self>, state: Value, descriptors: Vec<RawFd>) {
        if let Some(&listener) = descriptors.first() {
            self.store.tools_url = self.store.tool_server.start_inherited(listener);
            // `new` found the port still taken and wrote another: the agents' one is this.
            if let Some(port) = self.store.tools_url.as_deref().and_then(|url| url.trim_end_matches(connections::ToolServer::PATH).rsplit(':').next()) {
                let _ = std::fs::write(self.store.data_folder.join("tools.port"), port);
            }
        }
        let state: HandedOff = serde_json::from_value(state).unwrap_or_default();
        let store = &mut self.store;
        store.runner_starts.extend(state.runner_starts);
        store.attention = state.attention;
        store.decisions = state.decisions;
        store.pointed_at_decisions = state.pointed_at_decisions;
        store.pending_launches.extend(state.pending_launches);
        store.delivered_post_its = state.delivered_post_its.into_iter().map(|(agent, items)| (agent, items.into_iter().collect())).collect();
        store.delivered_images = state.delivered_images.into_iter().flat_map(|(video, agents)| agents.into_iter().map(move |(agent, items)| ((video, agent), items.into_iter().collect()))).collect();
        let mut waiting = Vec::new();
        for (id, outbox) in state.outboxes {
            if let Some(endpoint) = store.agent_endpoints.get_mut(&id) {
                endpoint.outbox.extend(outbox);
                waiting.push(id);
            }
        }
        let has_runners = !store.runner_starts.is_empty();
        let mut turn = self.turn(server);
        if has_runners {
            turn.start_monitoring();
        }
        waiting.into_iter().for_each(|id| turn.board.deliver_next(id));
    }
}

/// What a tool call still open when the core execs is answered with.
pub(crate) fn interrupted(reason: &str, seconds: u64) -> String {
    format!("Interrupted: the core restarted{reason} after waiting {seconds} s for this call. Nothing it started was undone; call it again.")
}

#[cfg(test)]
mod tests {
    #[test]
    fn an_interrupted_call_says_why_and_what_to_do() {
        assert_eq!(super::interrupted(" to update to 0.3.3", 30), "Interrupted: the core restarted to update to 0.3.3 after waiting 30 s for this call. Nothing it started was undone; call it again.");
    }
}
