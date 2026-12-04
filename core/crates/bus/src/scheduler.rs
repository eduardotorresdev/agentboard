//! Interactive frames first, lower lane first; background yields to a rising round trip and to credit.

use std::collections::{BTreeMap, VecDeque};
use std::time::{Duration, Instant};

use crate::chunk::{parse_chunk, HEADER, MAX_CHUNK, MIN_CHUNK};
use crate::flow::Credits;
use crate::frame::{flags, Frame, Lane};

const POLITE_MARGIN: Duration = Duration::from_millis(25);

#[derive(Default)]
pub struct Scheduler {
    queues: BTreeMap<Lane, VecDeque<Frame>>,
    pub credits: Credits,
    min_rtt: Option<Duration>,
    last_rtt: Option<Duration>,
    /// Bytes a second the receiver consumed, from its credit grants (smoothed).
    bandwidth: Option<f64>,
    last_grant: Option<Instant>,
}

/// A chunk takes about 10 ms of the measured bandwidth, within 16..=64 KiB: on a slow link a key never
/// waits long behind one.
pub fn chunk_size_for(bytes_per_second: Option<f64>) -> usize {
    bytes_per_second.map_or(MIN_CHUNK, |rate| ((rate * 0.01) as usize).clamp(MIN_CHUNK, MAX_CHUNK))
}

impl Scheduler {
    /// Background frames are queued before compression, with their stream header readable.
    pub fn push(&mut self, frame: Frame) {
        self.queues.entry(frame.lane).or_default().push_back(frame);
    }

    /// An interactive round trip (ping/pong).
    // The minimum is the lowest seen over the whole line (matches the Swift core).
    pub fn record_rtt(&mut self, rtt: Duration) {
        self.min_rtt = Some(self.min_rtt.map_or(rtt, |min| min.min(rtt)));
        self.last_rtt = Some(rtt);
    }

    /// The receiver granted `bytes` more: it consumed that much since its last grant.
    pub fn note_granted(&mut self, bytes: u64, now: Instant) {
        if let Some(last) = self.last_grant {
            let rate = bytes as f64 / now.duration_since(last).as_secs_f64().max(0.001);
            self.bandwidth = Some(self.bandwidth.map_or(rate, |old| old * 0.75 + rate * 0.25));
        }
        self.last_grant = Some(now);
    }

    /// The chunk size for the next background stream (16..=64 KiB by measured bandwidth).
    pub fn chunk_size(&self) -> usize {
        chunk_size_for(self.bandwidth)
    }

    pub fn background_paused(&self) -> bool {
        matches!((self.min_rtt, self.last_rtt), (Some(min), Some(last)) if last > min + POLITE_MARGIN)
    }

    pub fn next_frame(&mut self) -> Option<Frame> {
        let paused = self.background_paused();
        // BTreeMap order is lane number order; every interactive lane is below every background one.
        // shortcut: a stream out of credit blocks its own lane; per-stream queues if lanes carry many streams.
        for (lane, queue) in self.queues.iter_mut() {
            let Some(front) = queue.front() else { continue };
            if lane.is_interactive() {
                return queue.pop_front();
            }
            if paused {
                return None;
            }
            let Some((stream, _, _)) = parse_chunk(&front.payload) else {
                return queue.pop_front();
            };
            let bytes = (front.payload.len() - HEADER) as u64;
            if self.credits.spend(stream, bytes) {
                if front.has(flags::LAST_CHUNK) {
                    self.credits.close(stream);
                }
                return queue.pop_front();
            }
        }
        None
    }
}
