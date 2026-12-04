//! Bus framing (docs/bus.md "Lines and lanes", "Framing", "Session"): byte-exact with the Swift
//! core. Not wired into the core server yet.

pub mod chunk;
pub mod codec;
pub mod flow;
pub mod frame;
pub mod scheduler;
pub mod session;

pub use chunk::{chunk_stream, parse_chunk, ChunkError, Reassembler};
pub use codec::{worth_compressing, LaneCodec};
pub use flow::{credit_message, Credits, INITIAL_CREDIT};
pub use frame::{decode, encode, flags, Frame, FrameError, Lane, MAX_PAYLOAD};
pub use scheduler::{chunk_size_for, Scheduler};
pub use session::{join_message, join_proof, session_key, session_message, verify_join_proof};
