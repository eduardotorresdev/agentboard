//! `lane u8 | flags u8 | LEB128 payload length | payload`.

pub mod flags {
    pub const COMPRESSED: u8 = 1 << 0;
    pub const LAST_CHUNK: u8 = 1 << 1;
    pub const SEQUENCE: u8 = 1 << 2;
    pub const KNOWN: u8 = COMPRESSED | LAST_CHUNK | SEQUENCE;
}

/// Largest payload a line accepts (after compression).
pub const MAX_PAYLOAD: usize = 64 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
#[repr(u8)]
pub enum Lane {
    Terminal = 0x01,
    Status = 0x02,
    Control = 0x03,
    Tunnel = 0x11,
    Bulk = 0x12,
    Sync = 0x13,
}

impl Lane {
    pub const ALL: [Lane; 6] = [Lane::Terminal, Lane::Status, Lane::Control, Lane::Tunnel, Lane::Bulk, Lane::Sync];

    pub fn from_u8(byte: u8) -> Option<Lane> {
        Lane::ALL.into_iter().find(|lane| *lane as u8 == byte)
    }

    pub fn from_name(name: &str) -> Option<Lane> {
        Lane::ALL.into_iter().find(|lane| lane.name() == name)
    }

    pub fn name(self) -> &'static str {
        match self {
            Lane::Terminal => "terminal",
            Lane::Status => "status",
            Lane::Control => "control",
            Lane::Tunnel => "tunnel",
            Lane::Bulk => "bulk",
            Lane::Sync => "sync",
        }
    }

    pub fn is_interactive(self) -> bool {
        (self as u8) < 0x10
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    pub lane: Lane,
    pub flags: u8,
    pub payload: Vec<u8>,
}

impl Frame {
    pub fn new(lane: Lane, flags: u8, payload: Vec<u8>) -> Frame {
        Frame { lane, flags, payload }
    }

    pub fn has(&self, flag: u8) -> bool {
        self.flags & flag != 0
    }

    /// A frame carrying a sequence number: u64 big-endian before the body.
    pub fn with_sequence(lane: Lane, seq: u64, body: &[u8]) -> Frame {
        let mut payload = seq.to_be_bytes().to_vec();
        payload.extend_from_slice(body);
        Frame::new(lane, flags::SEQUENCE, payload)
    }

    /// The sequence number and the body after it, when the frame carries one.
    pub fn sequence(&self) -> Option<(u64, &[u8])> {
        if !self.has(flags::SEQUENCE) || self.payload.len() < 8 {
            return None;
        }
        let (seq, body) = self.payload.split_at(8);
        Some((u64::from_be_bytes(seq.try_into().unwrap()), body))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FrameError {
    /// The payload is over 64 KiB: close the line.
    TooLarge,
    /// The length varint is longer than any allowed length needs: close the line.
    BadLength,
}

pub fn encode(frame: &Frame, out: &mut Vec<u8>) {
    out.push(frame.lane as u8);
    out.push(frame.flags);
    let mut length = frame.payload.len() as u64;
    loop {
        let byte = (length & 0x7f) as u8;
        length >>= 7;
        if length == 0 {
            out.push(byte);
            break;
        }
        out.push(byte | 0x80);
    }
    out.extend_from_slice(&frame.payload);
}

/// Decodes the frame at the start of `buf`. `Ok(None)`: more bytes needed.
/// `Ok(Some((None, n)))`: an unknown lane or flag bit; skip `n` bytes and keep the line.
pub fn decode(buf: &[u8]) -> Result<Option<(Option<Frame>, usize)>, FrameError> {
    let mut length: u64 = 0;
    let mut index = 2;
    loop {
        let Some(&byte) = buf.get(index) else { return Ok(None) };
        // Three varint bytes already cover MAX_PAYLOAD; a fourth means a hostile or broken line.
        if index - 2 >= 3 {
            return Err(FrameError::BadLength);
        }
        length |= u64::from(byte & 0x7f) << (7 * (index - 2));
        index += 1;
        if byte & 0x80 == 0 {
            break;
        }
    }
    if length > MAX_PAYLOAD as u64 {
        return Err(FrameError::TooLarge);
    }
    let end = index + length as usize;
    if buf.len() < end {
        return Ok(None);
    }
    let (lane, flags) = (Lane::from_u8(buf[0]), buf[1]);
    let frame = match lane {
        Some(lane) if flags & !flags::KNOWN == 0 => Some(Frame::new(lane, flags, buf[index..end].to_vec())),
        _ => None,
    };
    Ok(Some((frame, end)))
}
