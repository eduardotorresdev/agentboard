use std::collections::{HashMap, HashSet};
use std::time::Duration;

use connections::{BoardName, Element, ElementKind, Message, Rect, Request, ToolServer, Uuid};
use runtime::{CoreBoard, CoreHandle};

use crate::board_protocol::{now, only, BoardEvent};
use crate::event_source::{local_time, EventChannel, EventLogEntry, EventPayload, EventRule, EventSourceRecord, StandardWebhook};
use crate::orchestrator::{board_key, BoardView, Orchestrator, Store, Turn};

/// What the core keeps in memory about event sources' traffic. Times are seconds since 2001.
#[derive(Default)]
pub(crate) struct EventTraffic {
    /// Webhook ids already taken, `<source> <webhook-id>`, while their timestamp is still accepted.
    seen: HashMap<String, f64>,
    /// Each source's requests in the last minute, for its rate limit.
    requests: HashMap<Uuid, Vec<f64>>,
    /// When each line (`<line end> <agent>`) woke its agent in the last hour.
    triggers: HashMap<String, Vec<f64>>,
    /// Events waiting on a line (`<channel> <agent>`): its window is closed, its hourly limit
    /// reached, or its agent isn't running.
    held: HashMap<String, Vec<EventPayload>>,
    /// The events in the prompt still queued for a line's agent, which later ones join.
    pending: HashMap<String, Vec<EventPayload>>,
}

/// Requests one source takes a minute; past it, 429.
const HOOK_REQUESTS_PER_MINUTE: usize = 60;
/// Events one line holds at most; the oldest go first.
const HELD_EVENT_LIMIT: usize = 200;
/// How often what waits on closed windows and spent hours is looked at again.
const FLUSH_INTERVAL: Duration = Duration::from_secs(60);
/// Swift's `Date` counts from 2001, webhook timestamps from 1970.
const UNIX_OFFSET: f64 = 978_307_200.0;

pub(crate) fn event_channel_kind() -> ElementKind {
    ElementKind("eventchannel".into())
}

/// Delivers what waits every minute, for as long as the core runs.
pub(crate) fn schedule_flush(handle: &CoreHandle<Orchestrator>) {
    handle.post_after(FLUSH_INTERVAL, |orchestrator: &mut Orchestrator, server| {
        let mut turn = orchestrator.turn(server);
        turn.flush_held_events(now());
        schedule_flush(&turn.handle);
    });
}

pub(crate) enum EventDelivery {
    Delivered,
    Held,
    NotRunning,
}

impl Store {
    pub(crate) fn event_source(&self, id: Uuid) -> Option<&EventSourceRecord> {
        self.event_sources.iter().find(|source| source.id == id && !source.is_deleted())
    }

    /// The source and channel a channel element is.
    pub(crate) fn event_channel(&self, id: Uuid) -> Option<(&EventSourceRecord, &EventChannel)> {
        self.event_sources.iter().filter(|source| !source.is_deleted()).find_map(|source| Some((source, source.channel(id)?)))
    }

    /// The source with where events are posted: this core's own tools port, on 127.0.0.1.
    pub(crate) fn with_url(&self, source: &EventSourceRecord) -> EventSourceRecord {
        let base = self.tools_url.as_deref().map(|url| url.trim_end_matches(ToolServer::PATH));
        EventSourceRecord { url: base.map(|base| format!("{base}{}{}", ToolServer::HOOKS_PREFIX, source.id.to_string().to_lowercase())), ..source.clone() }
    }

    pub(crate) fn visible_event_sources(&self) -> Vec<EventSourceRecord> {
        self.event_sources.iter().filter(|source| !source.is_deleted()).map(|source| self.with_url(source)).collect()
    }
}

impl BoardView<'_> {
    /// A source, or one of its channels, as the bus sees it: lines start from it toward the agents it wakes.
    pub(crate) fn event_element(&self, id: Uuid) -> Option<Element> {
        let (source, name, detail) = match self.event_source(id) {
            Some(source) => (source, source.name.clone(), "event source"),
            None => {
                let (source, channel) = self.event_channel(id)?;
                (source, format!("{} · {}", source.name, channel.title), "event channel")
            }
        };
        Some(Element { board: Some(board_key(&source.worktree, source.organization_id())), detail: Some(detail.into()), ..Element::new(id, name, event_channel_kind()) })
    }
}

/// Event sources (docs/event-sources.md): a port of `Orchestrator+EventSources.swift`.
impl Turn<'_> {
    // MARK: Board requests

    pub(crate) fn add_event_source(&mut self, record: EventSourceRecord) {
        if self.event_sources.iter().any(|source| source.id == record.id) {
            return;
        }
        let source = EventSourceRecord {
            organization: record.organization,
            secret: StandardWebhook::new_secret(),
            count_day: Some(local_time(now()).0),
            ..EventSourceRecord::new(record.id, record.worktree, record.name, record.frame)
        };
        self.save(|database| database.save_event_source(&source));
        let sent = self.with_url(&source);
        self.event_sources.push(source);
        // The board that added it learns its secret here too.
        self.broadcast(&BoardEvent::EventSourceAdded(only(sent)), None);
    }

    pub(crate) fn change_event_source(&mut self, id: Uuid, sender: Option<&CoreBoard>, change: impl FnOnce(&mut EventSourceRecord)) {
        let Some(source) = self.board.store.event_sources.iter_mut().find(|source| source.id == id && !source.is_deleted()) else { return };
        change(source);
        let source = source.clone();
        self.save(|database| database.save_event_source(&source));
        let sent = self.with_url(&source);
        self.broadcast(&BoardEvent::EventSourceUpdated(only(sent)), sender);
    }

    /// Keeps a tombstone, so its URL answers 410 instead of 404.
    pub(crate) fn remove_event_source(&mut self, id: Uuid, sender: Option<&CoreBoard>) {
        let Some(index) = self.event_sources.iter().position(|source| source.id == id && !source.is_deleted()) else { return };
        let channels: Vec<Uuid> = self.event_sources[index].channels.iter().map(|channel| channel.id).collect();
        for element in std::iter::once(id).chain(channels.iter().copied()) {
            self.bus.remove(element);
        }
        self.flush_bus();
        self.event_traffic.held.retain(|key, _| !channels.iter().any(|channel| key.starts_with(&channel.to_string())));
        let old = &self.event_sources[index];
        let gone = EventSourceRecord { deleted: Some(true), ..EventSourceRecord::new(id, old.worktree.clone(), old.name.clone(), Rect::new(0.0, 0.0, 0.0, 0.0)) };
        self.save(|database| database.save_event_source(&gone));
        self.event_sources[index] = gone;
        self.broadcast(&BoardEvent::EventSourceRemoved(only(id)), sender);
    }

    pub(crate) fn set_event_rule(&mut self, source: Uuid, channel: Uuid, agent: Uuid, mut rule: EventRule, sender: Option<&CoreBoard>) {
        rule.per_hour = rule.per_hour.clamp(1, 600);
        let valid = |minute: Option<i64>| minute.is_some_and(|minute| (0..1440).contains(&minute));
        if !(valid(rule.window_start) && valid(rule.window_end)) {
            (rule.window_start, rule.window_end) = (None, None);
        }
        self.change_event_source(source, sender, |record| {
            // `channel` is the source itself for a line from the source.
            if channel == source {
                record.rules.insert(agent, rule);
            } else if let Some(channel) = record.channels.iter_mut().find(|each| each.id == channel) {
                channel.rules.insert(agent, rule);
            }
        });
        // A window that opened, or a higher limit, lets what waits go in.
        self.flush_held_events(now());
    }

    // MARK: Webhooks

    /// Answers a webhook posted for the source `request.caller`.
    pub(crate) fn hook(&mut self, request: Request) {
        let unix = now() + UNIX_OFFSET;
        let (status, headers) = self.answer_hook(request.caller, &request.headers, &request.body, now(), unix);
        let headers: Vec<(&str, String)> = headers.into_iter().map(|value| ("Retry-After", value)).collect();
        request.reply_hook(status, &headers);
    }

    /// The status for a webhook, and the `Retry-After` value of a 429. `now` is in seconds
    /// since 2001, `unix` the same moment since 1970 (for the webhook's timestamp).
    pub(crate) fn answer_hook(&mut self, id: Uuid, headers: &HashMap<String, String>, body: &[u8], now: f64, unix: f64) -> (u16, Option<String>) {
        let Some(source) = self.event_sources.iter().find(|source| source.id == id) else { return (404, None) };
        if source.is_deleted() {
            return (410, None);
        }
        let secret = source.secret.clone();
        let recent: Vec<f64> = self.event_traffic.requests.get(&id).map_or(Vec::new(), |times| times.iter().copied().filter(|time| now - time < 60.0).collect());
        if recent.len() >= HOOK_REQUESTS_PER_MINUTE {
            let wait = (60.0 - (now - recent[0])).ceil().max(1.0) as i64;
            self.event_traffic.requests.insert(id, recent);
            return (429, Some(wait.to_string()));
        }
        self.event_traffic.requests.insert(id, recent.into_iter().chain([now]).collect());
        let header = |name: &str| headers.get(name).map(String::as_str);
        if let Some(refusal) = StandardWebhook::refusal(&secret, header("webhook-id"), header("webhook-timestamp"), header("webhook-signature"), body, unix) {
            self.note_event_error(id, refusal);
            return (401, None);
        }
        let seen_key = format!("{id} {}", header("webhook-id").unwrap_or(""));
        self.event_traffic.seen.retain(|_, time| now - *time <= 2.0 * StandardWebhook::TOLERANCE);
        // A retry of one already taken: fine, and not again.
        if self.event_traffic.seen.contains_key(&seen_key) {
            return (200, None);
        }
        let payload = match EventPayload::parse(body) {
            Ok(payload) => payload,
            Err(reason) => {
                self.note_event_error(id, reason);
                return (400, None);
            }
        };
        self.event_traffic.seen.insert(seen_key, now);
        self.receive_event(payload, id, now);
        (202, None)
    }

    fn note_event_error(&mut self, id: Uuid, error: String) {
        if self.event_source(id).is_some_and(|source| source.last_error.as_ref() != Some(&error)) {
            self.change_event_source(id, None, |source| source.last_error = Some(error));
        }
    }

    /// Records the event on its channel (made on its first one) and wakes the agents its lines reach.
    fn receive_event(&mut self, payload: EventPayload, id: Uuid, now: f64) {
        let Some(mut source) = self.event_source(id).cloned() else { return };
        let title = BoardName::clean(payload.title.as_deref().unwrap_or("")).unwrap_or_else(|| BoardName::named(&payload.key, "Channel"));
        let index = match source.channels.iter().position(|channel| channel.key == payload.key) {
            Some(index) => {
                if payload.title.is_some() {
                    source.channels[index].title = title;
                }
                index
            }
            None => {
                source.channels.push(EventChannel { id: Uuid::new(), key: payload.key.clone(), title, rules: HashMap::new() });
                source.channels.len() - 1
            }
        };
        let channel = source.channels[index].clone();
        let today = local_time(now).0;
        source.today_count = if source.count_day.as_ref() == Some(&today) { source.today_count + 1 } else { 1 };
        source.count_day = Some(today);
        source.last_event = Some(now);
        source.last_error = None;
        let (mut names, mut errors) = (Vec::new(), Vec::new());
        for (agent, name, rule, line) in self.recipients(&channel, &source) {
            match self.deliver_events(vec![payload.clone()], &source, &channel, agent, &rule, line, now) {
                EventDelivery::Delivered => names.push(name),
                EventDelivery::Held => names.push(format!("{name} (waiting)")),
                EventDelivery::NotRunning => {
                    names.push(format!("{name} (waiting)"));
                    errors.push(format!("{name} isn't running; it gets the event once it is."));
                }
            }
        }
        let error = (!errors.is_empty()).then(|| errors.join(" "));
        source.history.insert(0, EventLogEntry { date: now, channel: channel.title.clone(), summary: payload.headline(), delivered_to: names, error: error.clone() });
        source.history.truncate(EventSourceRecord::HISTORY_LIMIT);
        if error.is_some() {
            source.last_error = error;
        }
        self.change_event_source(id, None, |record| *record = source);
    }

    /// The agents `channel`'s events reach, each with its name, its line's rule and that line's
    /// end (the channel or the source): a channel's own line to an agent wins over the source's.
    pub(crate) fn recipients(&self, channel: &EventChannel, source: &EventSourceRecord) -> Vec<(Uuid, String, EventRule, Uuid)> {
        let mut seen = HashSet::new();
        let mut result = Vec::new();
        for (end, rules) in [(channel.id, &channel.rules), (source.id, &source.rules)] {
            for agent in self.bus.peers_of_kind(end, &ElementKind::agent(), &self.board) {
                if seen.insert(agent.id) {
                    result.push((agent.id, agent.name, rules.get(&agent.id).cloned().unwrap_or_default(), end));
                }
            }
        }
        result
    }

    /// Hands `events` (with any held for the channel) to the agent, joining the prompt still
    /// queued for it, or holds them while the rule's window is closed or its line's hourly limit
    /// is reached. `line` is the end of the line they come by: the channel or the whole source.
    #[allow(clippy::too_many_arguments)]
    fn deliver_events(&mut self, events: Vec<EventPayload>, source: &EventSourceRecord, channel: &EventChannel, agent: Uuid, rule: &EventRule, line: Uuid, now: f64) -> EventDelivery {
        let key = format!("{} {agent}", channel.id);
        // The limit counts the line's wakes, all of its channels together.
        let line_key = format!("{line} {agent}");
        let triggers: Vec<f64> = self.event_traffic.triggers.get(&line_key).map_or(Vec::new(), |times| times.iter().copied().filter(|time| now - time < 3600.0).collect());
        self.event_traffic.triggers.insert(line_key.clone(), triggers.clone());
        let queued = self.board.has_queued_event(agent, &key);
        let traffic = &mut self.board.store.event_traffic;
        let hold = |traffic: &mut EventTraffic, events: Vec<EventPayload>| {
            let held = traffic.held.entry(key.clone()).or_default();
            held.extend(events);
            let excess = held.len().saturating_sub(HELD_EVENT_LIMIT);
            held.drain(..excess);
        };
        if !(queued || (rule.is_open(local_time(now).1) && (triggers.len() as i64) < rule.per_hour)) {
            hold(traffic, events);
            return EventDelivery::Held;
        }
        let mut batch = if queued { traffic.pending.get(&key).cloned().unwrap_or_default() } else { Vec::new() };
        batch.extend(traffic.held.get(&key).cloned().unwrap_or_default());
        batch.extend(events.iter().cloned());
        if batch.is_empty() {
            return EventDelivery::Delivered;
        }
        let text = EventPayload::prompt(&source.name, &channel.title, rule, &batch);
        if !self.board.queue_event(agent, text.clone(), &key) {
            hold(&mut self.board.store.event_traffic, events);
            return EventDelivery::NotRunning;
        }
        let traffic = &mut self.board.store.event_traffic;
        traffic.held.remove(&key);
        traffic.pending.insert(key, batch);
        if !queued {
            traffic.triggers.insert(line_key, triggers.into_iter().chain([now]).collect());
        }
        let message = Message { date: now, ..Message::new(channel.id, agent, text) };
        self.broadcast(&BoardEvent::Message(only(message)), None);
        EventDelivery::Delivered
    }

    /// Delivers what waits on lines whose window opened, whose hour freed up or whose agent runs again.
    pub(crate) fn flush_held_events(&mut self, now: f64) {
        let keys: Vec<String> = self.event_traffic.held.keys().cloned().collect();
        for key in keys {
            let ids: Vec<Uuid> = key.split(' ').filter_map(Uuid::parse).collect();
            let found = match ids[..] {
                [channel, agent] => self.event_channel(channel).map(|(source, channel)| (source.clone(), channel.clone())).and_then(|(source, channel)| {
                    let recipient = self.recipients(&channel, &source).into_iter().find(|recipient| recipient.0 == agent)?;
                    Some((source, channel, recipient))
                }),
                _ => None,
            };
            let Some((source, channel, (agent, _, rule, line))) = found else {
                // The line or its ends are gone.
                self.event_traffic.held.remove(&key);
                continue;
            };
            self.deliver_events(Vec::new(), &source, &channel, agent, &rule, line, now);
        }
    }
}
