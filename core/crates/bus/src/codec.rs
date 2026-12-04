//! zstd with one context per lane per direction; only payloads over 512 B, only when smaller.
//! Each frame is a complete zstd frame, so a receiver never depends on earlier frames.

use std::collections::hash_map::Entry;
use std::collections::HashMap;

use crate::frame::{flags, Frame, Lane};

const THRESHOLD: usize = 512;
/// The most a compressed payload may inflate to, so a small frame cannot become a bomb.
const MAX_INFLATED: usize = 8 * 1024 * 1024;

#[derive(Default)]
pub struct LaneCodec {
    compressors: HashMap<Lane, zstd::bulk::Compressor<'static>>,
    decompressors: HashMap<Lane, zstd::bulk::Decompressor<'static>>,
}

/// Content that is already compressed is never compressed again.
pub fn worth_compressing(content_type: Option<&str>) -> bool {
    let Some(kind) = content_type else { return true };
    !(kind.starts_with("image/")
        || kind.starts_with("video/")
        || matches!(kind, "application/zip" | "application/gzip" | "application/zstd"))
}

impl LaneCodec {
    /// Compresses an outgoing frame when that pays off. `content_type`: the bulk stream's type.
    pub fn seal(&mut self, mut frame: Frame, content_type: Option<&str>) -> Frame {
        if frame.has(flags::COMPRESSED) || frame.payload.len() <= THRESHOLD || !worth_compressing(content_type) {
            return frame;
        }
        let compressor = match self.compressors.entry(frame.lane) {
            Entry::Occupied(entry) => entry.into_mut(),
            Entry::Vacant(entry) => match zstd::bulk::Compressor::new(3) {
                Ok(compressor) => entry.insert(compressor),
                Err(_) => return frame,
            },
        };
        if let Ok(packed) = compressor.compress(&frame.payload) {
            if packed.len() < frame.payload.len() {
                frame.payload = packed;
                frame.flags |= flags::COMPRESSED;
            }
        }
        frame
    }

    /// Inflates an incoming compressed frame; an error means drop the frame.
    pub fn open(&mut self, mut frame: Frame) -> std::io::Result<Frame> {
        if !frame.has(flags::COMPRESSED) {
            return Ok(frame);
        }
        let decompressor = match self.decompressors.entry(frame.lane) {
            Entry::Occupied(entry) => entry.into_mut(),
            Entry::Vacant(entry) => entry.insert(zstd::bulk::Decompressor::new()?),
        };
        frame.payload = decompressor.decompress(&frame.payload, MAX_INFLATED)?;
        frame.flags &= !flags::COMPRESSED;
        Ok(frame)
    }
}
