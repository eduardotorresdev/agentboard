//! Background streams: `stream id u32 BE | offset u64 BE | bytes`, the last chunk flagged.

use std::collections::HashMap;

use crate::frame::{flags, Frame, Lane};

pub const HEADER: usize = 12;
pub const MIN_CHUNK: usize = 16 * 1024;
/// A chunk and its header fit in one 64 KiB payload.
pub const MAX_CHUNK: usize = 64 * 1024 - HEADER;

/// Splits `data` into frames of `chunk_size` bytes (clamped to 16..=64 KiB) for `stream`.
pub fn chunk_stream(lane: Lane, stream: u32, data: &[u8], chunk_size: usize) -> Vec<Frame> {
    assert!(!lane.is_interactive(), "streams go on a background lane");
    let size = chunk_size.clamp(MIN_CHUNK, MAX_CHUNK);
    let pieces: Vec<&[u8]> = if data.is_empty() { vec![&[]] } else { data.chunks(size).collect() };
    let count = pieces.len();
    pieces
        .into_iter()
        .enumerate()
        .map(|(index, piece)| {
            let mut payload = Vec::with_capacity(HEADER + piece.len());
            payload.extend_from_slice(&stream.to_be_bytes());
            payload.extend_from_slice(&((index * size) as u64).to_be_bytes());
            payload.extend_from_slice(piece);
            let last = if index + 1 == count { flags::LAST_CHUNK } else { 0 };
            Frame::new(lane, last, payload)
        })
        .collect()
}

/// Stream id, offset and bytes of an uncompressed background payload.
pub fn parse_chunk(payload: &[u8]) -> Option<(u32, u64, &[u8])> {
    if payload.len() < HEADER {
        return None;
    }
    let stream = u32::from_be_bytes(payload[0..4].try_into().unwrap());
    let offset = u64::from_be_bytes(payload[4..12].try_into().unwrap());
    Some((stream, offset, &payload[HEADER..]))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChunkError {
    Malformed,
    UnknownStream(u32),
    /// A gap, an overlap, a size other than announced, or over the limit: the stream is dropped.
    Broken(u32),
}

struct Incoming {
    size: Option<u64>,
    bytes: Vec<u8>,
}

/// Collects chunks of opened streams; a stream comes out whole or not at all.
pub struct Reassembler {
    limit: u64,
    streams: HashMap<u32, Incoming>,
}

impl Reassembler {
    /// `limit`: the most bytes one stream may hold (e.g. 64 MiB for a picture).
    pub fn new(limit: u64) -> Reassembler {
        Reassembler { limit, streams: HashMap::new() }
    }

    /// Called for the control message `{"stream":{"id":n,"size":n?,...}}`.
    pub fn open(&mut self, stream: u32, size: Option<u64>) {
        self.streams.insert(stream, Incoming { size, bytes: Vec::new() });
    }

    pub fn abort(&mut self, stream: u32) {
        self.streams.remove(&stream);
    }

    pub fn is_open(&self, stream: u32) -> bool {
        self.streams.contains_key(&stream)
    }

    /// Takes a decompressed background frame; returns the stream's bytes once its last chunk lands.
    pub fn push(&mut self, frame: &Frame) -> Result<Option<(u32, Vec<u8>)>, ChunkError> {
        let (stream, offset, bytes) = parse_chunk(&frame.payload).ok_or(ChunkError::Malformed)?;
        let incoming = self.streams.get_mut(&stream).ok_or(ChunkError::UnknownStream(stream))?;
        let length = incoming.bytes.len() as u64 + bytes.len() as u64;
        let max = incoming.size.unwrap_or(self.limit).min(self.limit);
        if offset != incoming.bytes.len() as u64 || length > max {
            self.streams.remove(&stream);
            return Err(ChunkError::Broken(stream));
        }
        incoming.bytes.extend_from_slice(bytes);
        if !frame.has(flags::LAST_CHUNK) {
            return Ok(None);
        }
        let incoming = self.streams.remove(&stream).unwrap();
        if incoming.size.is_some_and(|size| size != length) {
            return Err(ChunkError::Broken(stream));
        }
        Ok(Some((stream, incoming.bytes)))
    }
}
