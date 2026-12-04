//! Interactive frames first, lower lane first; background yields to a rising round trip and to credit.

use std::collections::{BTreeMap, VecDeque};
use std::time::Duration;

use crate::chunk::{parse_chunk, HEADER};
use crate::flow::Credits;
use crate::frame::{flags, Frame, Lane};

const POLITE_MARGIN: Duration = Duration::from_millis(25);

#[derive(Default)]
pub struct Scheduler {
    queues: BTreeMap<Lane, VecDeque<Frame>>,
    pub credits: Credits,
    min_rtt: Option<Duration>,
    last_rtt: Option<Duration>,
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
