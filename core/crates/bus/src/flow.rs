//! Per-stream credit: a sender keeps at most the granted bytes in flight.

use std::collections::HashMap;

pub const INITIAL_CREDIT: u64 = 256 * 1024;

#[derive(Default)]
pub struct Credits {
    available: HashMap<u32, u64>,
}

impl Credits {
    pub fn available(&self, stream: u32) -> u64 {
        self.available.get(&stream).copied().unwrap_or(INITIAL_CREDIT)
    }

    /// Spends `bytes` of the stream's credit; false (nothing spent) when it has too little.
    pub fn spend(&mut self, stream: u32, bytes: u64) -> bool {
        let credit = self.available.entry(stream).or_insert(INITIAL_CREDIT);
        if *credit < bytes {
            return false;
        }
        *credit -= bytes;
        true
    }

    /// Applies `{"credit":{"stream":id,"bytes":n}}` from the receiver.
    pub fn grant(&mut self, stream: u32, bytes: u64) {
        let credit = self.available.entry(stream).or_insert(INITIAL_CREDIT);
        *credit = credit.saturating_add(bytes);
    }

    pub fn close(&mut self, stream: u32) {
        self.available.remove(&stream);
    }
}

pub fn credit_message(stream: u32, bytes: u64) -> serde_json::Value {
    serde_json::json!({"credit": {"stream": stream, "bytes": bytes}})
}
