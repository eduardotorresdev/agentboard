//! Liveness and resuming (docs/bus.md, "Session, liveness and resuming"), from protocol 12, as
//! `CoreResume.swift` has them. Plain values with the time passed in, so tests drive the clock.

use std::collections::{HashMap, VecDeque};
use std::sync::OnceLock;
use std::time::Instant;

use crate::core_protocol::FrameKind;
use crate::Uuid;

/// Seconds on a monotonic clock.
pub fn now() -> f64 {
    static START: OnceLock<Instant> = OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_secs_f64()
}

#[derive(Debug, PartialEq, Eq)]
pub enum Action {
    None,
    Ping,
    Dead,
}

/// Each side pings after `QUIET` seconds without hearing the other, and calls the line dead after `DEAD`.
pub struct Liveness {
    heard: f64,
    pinged: f64,
}

impl Liveness {
    pub const QUIET: f64 = 10.0;
    pub const DEAD: f64 = 25.0;

    pub fn new(now: f64) -> Self {
        Self { heard: now, pinged: now }
    }

    pub fn hear(&mut self, now: f64) {
        self.heard = now;
    }

    pub fn tick(&mut self, now: f64) -> Action {
        if now - self.heard >= Self::DEAD {
            return Action::Dead;
        }
        if now - self.heard < Self::QUIET || now - self.pinged < Self::QUIET {
            return Action::None;
        }
        self.pinged = now;
        Action::Ping
    }
}

/// A `status` frame's payload: `{"ping":ms}` or `{"pong":ms}`.
pub fn status_message(kind: &str, ms: i64) -> Vec<u8> {
    format!(r#"{{"{kind}":{ms}}}"#).into_bytes()
}

/// The ms of a ping, to send back in its pong.
pub fn ping(payload: &[u8]) -> Option<i64> {
    serde_json::from_slice::<serde_json::Value>(payload).ok()?.get("ping")?.as_i64()
}

/// The ms a pong echoes: when its ping was sent.
pub fn pong(payload: &[u8]) -> Option<i64> {
    serde_json::from_slice::<serde_json::Value>(payload).ok()?.get("pong")?.as_i64()
}

/// The events a core sent a board, kept for when it reconnects: the last `CAPACITY`, none older than `AGE` seconds.
#[derive(Default)]
pub struct Journal {
    entries: VecDeque<(u64, f64, FrameKind, Vec<u8>)>,
    last: u64,
}

impl Journal {
    pub const CAPACITY: usize = 4096;
    pub const AGE: f64 = 300.0;

    /// Keeps an event; returns its sequence number.
    pub fn append(&mut self, kind: FrameKind, payload: Vec<u8>, now: f64) -> u64 {
        self.last += 1;
        self.entries.push_back((self.last, now, kind, payload));
        self.prune(now);
        self.last
    }

    /// The events after `seq`, or none when some of them are no longer kept.
    pub fn since(&mut self, seq: u64, now: f64) -> Option<Vec<(u64, FrameKind, Vec<u8>)>> {
        self.prune(now);
        let first = self.entries.front().map_or(self.last + 1, |entry| entry.0);
        if seq > self.last || seq + 1 < first {
            return None;
        }
        Some(self.entries.iter().filter(|entry| entry.0 > seq).map(|entry| (entry.0, entry.2, entry.3.clone())).collect())
    }

    fn prune(&mut self, now: f64) {
        while self.entries.front().is_some_and(|entry| self.entries.len() > Self::CAPACITY || now - entry.1 > Self::AGE) {
            self.entries.pop_front();
        }
    }
}

/// A `sequenced` frame's payload: the sequence number (8 bytes, big-endian), the frame's kind, its payload.
pub fn wrap(seq: u64, kind: FrameKind, payload: &[u8]) -> Vec<u8> {
    let mut wrapped = Vec::with_capacity(9 + payload.len());
    wrapped.extend_from_slice(&seq.to_be_bytes());
    wrapped.push(kind as u8);
    wrapped.extend_from_slice(payload);
    wrapped
}

pub fn unwrap(payload: &[u8]) -> Option<(u64, FrameKind, &[u8])> {
    let kind = FrameKind::from_raw(*payload.get(8)?)?;
    Some((u64::from_be_bytes(payload[..8].try_into().ok()?), kind, &payload[9..]))
}

/// A session's latest output, by byte offset since it started on this core.
#[derive(Default)]
pub struct OutputTail {
    bytes: VecDeque<u8>,
    /// The offset just past the last byte.
    pub end: u64,
}

impl OutputTail {
    pub const CAPACITY: usize = 256 * 1024;

    pub fn append(&mut self, chunk: &[u8]) {
        self.end += chunk.len() as u64;
        self.bytes.extend(chunk);
        let extra = self.bytes.len().saturating_sub(Self::CAPACITY);
        self.bytes.drain(..extra);
    }

    /// What came after `offset`, or none when it is no longer kept.
    pub fn since(&self, offset: u64) -> Option<Vec<u8>> {
        let missing = self.end.checked_sub(offset)? as usize;
        (missing <= self.bytes.len()).then(|| self.bytes.iter().skip(self.bytes.len() - missing).copied().collect())
    }
}

pub enum Seen<Answer> {
    New,
    Running,
    Answered(Answer),
}

/// The answers to the last `CAPACITY` requests, by id: one sent again is answered again, not done twice.
pub struct Answers<Answer, Key = Uuid> {
    answers: HashMap<Key, Option<Answer>>,
    order: VecDeque<Key>,
}

impl<Answer, Key> Default for Answers<Answer, Key> {
    fn default() -> Self {
        Self { answers: HashMap::new(), order: VecDeque::new() }
    }
}

impl<Answer: Clone, Key: std::hash::Hash + Eq + Copy> Answers<Answer, Key> {
    pub const CAPACITY: usize = 1024;

    pub fn begin(&mut self, id: Key) -> Seen<Answer> {
        if let Some(known) = self.answers.get(&id) {
            return known.clone().map_or(Seen::Running, Seen::Answered);
        }
        self.answers.insert(id, None);
        self.order.push_back(id);
        if self.order.len() > Self::CAPACITY {
            if let Some(oldest) = self.order.pop_front() {
                self.answers.remove(&oldest);
            }
        }
        Seen::New
    }

    pub fn finish(&mut self, id: Key, answer: Answer) {
        if let Some(slot) = self.answers.get_mut(&id) {
            *slot = Some(answer);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_silent_line_is_pinged_then_dead() {
        let mut liveness = Liveness::new(0.0);
        assert_eq!(liveness.tick(9.0), Action::None);
        assert_eq!(liveness.tick(10.0), Action::Ping);
        assert_eq!(liveness.tick(15.0), Action::None);
        assert_eq!(liveness.tick(20.0), Action::Ping);
        assert_eq!(liveness.tick(25.0), Action::Dead);
        liveness.hear(25.0);
        assert_eq!(liveness.tick(26.0), Action::None);
    }

    #[test]
    fn the_journal_gives_the_gap_or_nothing() {
        let mut journal = Journal::default();
        for at in 0..5 {
            journal.append(FrameKind::Control, vec![at], at as f64);
        }
        let gap = journal.since(2, 5.0).unwrap();
        assert_eq!(gap.iter().map(|entry| entry.0).collect::<Vec<_>>(), vec![3, 4, 5]);
        assert!(journal.since(5, 5.0).unwrap().is_empty());
        assert!(journal.since(6, 5.0).is_none());
        // Older than five minutes: no longer kept.
        assert!(journal.since(0, 300.5).is_none());
        let mut full = Journal::default();
        for _ in 0..Journal::CAPACITY + 1 {
            full.append(FrameKind::Service, Vec::new(), 0.0);
        }
        assert!(full.since(0, 0.0).is_none());
        assert_eq!(full.since(1, 0.0).unwrap().len(), Journal::CAPACITY);
    }

    #[test]
    fn a_wrapped_frame_unwraps() {
        let wrapped = wrap(258, FrameKind::Service, b"hi");
        let (seq, kind, payload) = unwrap(&wrapped).unwrap();
        assert_eq!((seq, kind, payload), (258, FrameKind::Service, &b"hi"[..]));
    }

    #[test]
    fn the_tail_resumes_by_offset() {
        let mut tail = OutputTail::default();
        tail.append(b"hello ");
        tail.append(b"world");
        assert_eq!(tail.since(6).unwrap(), b"world");
        assert_eq!(tail.since(11).unwrap(), b"");
        assert!(tail.since(12).is_none());
        tail.append(&vec![0; OutputTail::CAPACITY]);
        assert!(tail.since(0).is_none());
    }

    #[test]
    fn a_request_sent_again_is_answered_once() {
        let mut answers = Answers::<u8>::default();
        let id = Uuid::new();
        assert!(matches!(answers.begin(id), Seen::New));
        assert!(matches!(answers.begin(id), Seen::Running));
        answers.finish(id, 7);
        assert!(matches!(answers.begin(id), Seen::Answered(7)));
    }
}
