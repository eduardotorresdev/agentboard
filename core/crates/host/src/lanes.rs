//! Channels carrying `bus` (docs/bus.md "Lines and lanes", "Session, liveness and resuming"): a
//! board holds a session per host over two sealed channels, an interactive line and a background
//! line, each a stream of bus frames compressed per lane (`LaneCodec`). The host answers all of
//! it itself: the core never sees the vault or who a board is.
//!
//! Every `bus` channel starts with the host's `{"bus":1,"session":id}` on `control`. The session
//! key is derived from that channel's keys (`Accepted::session_key`); the board derives the same.
//! The board's first message says what the channel is:
//! - `{"join":{"session":s,"proof":p}}`: the background line of session `s` (proof: `bus::join_proof`
//!   with `s`'s key). Answered `{"joined":true}`, or the channel ends.
//! - `{"resume":{"session":s,"proof":p,"seq":n}}`: the interactive line again, after a dropped one.
//!   Answered `{"resumed":true}` and every reply numbered above `n`, or `{"resumed":false}` when `s`
//!   is gone: the line then goes on as the fresh session of its hello.
//! - anything else: the interactive line of the fresh session, and that message is its first.
//!
//! Interactive line: `{"id":n,"boards":{..}}` on `control`; `{"ping":ms}`/`{"pong":ms}` on `status`.
//! Background line: `{"id":n,"vault":{..}}` on `sync`; on `control` `{"open":{"stream":s,"port":p}}`,
//! `{"credit":{"stream":s,"bytes":n}}`, `{"close":{"stream":s}}`; tunnel bytes on `tunnel` as chunks.
//! Replies, on the lane asked: `{"seq":n,"id":n,"reply":{..}}`. A request id already answered in the
//! session gets the same reply again (idempotent: the board resends unanswered ones after resuming).
//! JSON messages over 64 KiB are split into frames, the last flagged. Tunnels die with their line:
//! the board sees them fail and opens new ones. A tunnel chunk flagged last with no bytes ends that
//! direction of its stream.

use std::collections::{HashMap, VecDeque};
use std::io::{Read, Write};
use std::net::Shutdown;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

use bus::{flags, Frame, Lane, LaneCodec, Scheduler, INITIAL_CREDIT, MAX_PAYLOAD};
use serde_json::{json, Value};

use crate::channel::{Sealed, CHUNK};
use crate::wire::{Outgoing, Wire};

const MOST_TUNNELS: usize = 64;
/// Replies a session keeps to answer a repeated request id or a resuming line.
const KEPT_REPLIES: usize = 256;
/// How long a session waits for its board to resume after its interactive line dropped.
const RESUMABLE: Duration = Duration::from_secs(120);

/// The sealed direction to the board, shared by the loop and every tunnel's reader.
struct Out {
    outgoing: Box<dyn Outgoing>,
    sealer: Sealed,
    codec: LaneCodec,
}

fn send(out: &Mutex<Out>, frame: Frame) -> bool {
    // One lock for all of a frame's messages: frames never interleave, and compression stays in order.
    let mut out = out.lock().unwrap();
    let mut bytes = Vec::new();
    let frame = out.codec.seal(frame, None);
    bus::encode(&frame, &mut bytes);
    for piece in bytes.chunks(CHUNK) {
        let mut message = piece.to_vec();
        if out.sealer.seal(&mut message).is_err() || !out.outgoing.send(message) {
            return false;
        }
    }
    true
}

/// A JSON message on `lane`, split into frames of at most 64 KiB, the last flagged.
fn say(out: &Mutex<Out>, lane: Lane, message: &Value) -> bool {
    let bytes = message.to_string().into_bytes();
    let pieces: Vec<&[u8]> = bytes.chunks(MAX_PAYLOAD).collect();
    let count = pieces.len();
    pieces.into_iter().enumerate().all(|(index, piece)| {
        let last = if index + 1 == count { flags::LAST_CHUNK } else { 0 };
        send(out, Frame::new(lane, last, piece.to_vec()))
    })
}

fn chunk(stream: u32, offset: u64, bytes: &[u8], last: bool) -> Frame {
    let payload = [&stream.to_be_bytes()[..], &offset.to_be_bytes()[..], bytes].concat();
    Frame::new(Lane::Tunnel, if last { flags::LAST_CHUNK } else { 0 }, payload)
}

fn now_ms() -> i64 {
    static START: OnceLock<Instant> = OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_millis() as i64
}

/// A board's session with this host: what its lines share.
struct Session {
    key: [u8; 32],
    caller: String,
    state: Mutex<SessionState>,
    /// Round trip and bandwidth: the background class slows when the interactive round trip rises.
    polite: Mutex<Scheduler>,
}

#[derive(Default)]
struct SessionState {
    seq: u64,
    /// (seq, request id, reply message), oldest first.
    replies: VecDeque<(u64, Value, Value)>,
    /// When its interactive line ended; None while one is open.
    left: Option<Instant>,
}

impl Session {
    fn cached(&self, id: &Value) -> Option<Value> {
        let state = self.state.lock().unwrap();
        state.replies.iter().find(|(_, asked, _)| asked == id).map(|(_, _, reply)| reply.clone())
    }

    fn record(&self, id: Value, reply: Value) -> Value {
        let mut state = self.state.lock().unwrap();
        state.seq += 1;
        let message = json!({"seq": state.seq, "id": id, "reply": reply});
        let seq = state.seq;
        state.replies.push_back((seq, id, message.clone()));
        if state.replies.len() > KEPT_REPLIES {
            state.replies.pop_front();
        }
        message
    }

    fn since(&self, seq: u64) -> Vec<Value> {
        let state = self.state.lock().unwrap();
        state.replies.iter().filter(|(kept, _, _)| *kept > seq).map(|(_, _, reply)| reply.clone()).collect()
    }

    fn paused(&self) -> bool {
        self.polite.lock().unwrap().background_paused()
    }
}

fn sessions() -> &'static Mutex<HashMap<String, Arc<Session>>> {
    static SESSIONS: OnceLock<Mutex<HashMap<String, Arc<Session>>>> = OnceLock::new();
    SESSIONS.get_or_init(Default::default)
}

/// The session `id` names, when `proof` was made with its key by the same board.
fn proven(id: &str, proof: &str, caller: &str) -> Option<Arc<Session>> {
    let session = sessions().lock().unwrap().get(id).cloned()?;
    (session.caller == caller && bus::verify_join_proof(&session.key, id, proof)).then_some(session)
}

/// Bytes the board still lets this host send on a stream; None once the stream is closed.
struct Credit {
    left: Mutex<Option<u64>>,
    granted: Condvar,
}

impl Credit {
    fn take(&self, wanted: u64) -> bool {
        let mut left = self.left.lock().unwrap();
        loop {
            match *left {
                None => return false,
                Some(have) if have >= wanted => {
                    *left = Some(have - wanted);
                    return true;
                }
                Some(_) => left = self.granted.wait(left).unwrap(),
            }
        }
    }

    fn grant(&self, bytes: u64) {
        if let Some(have) = self.left.lock().unwrap().as_mut() {
            *have = have.saturating_add(bytes);
        }
        self.granted.notify_all();
    }

    fn is_open(&self) -> bool {
        self.left.lock().unwrap().is_some()
    }

    fn close(&self) {
        *self.left.lock().unwrap() = None;
        self.granted.notify_all();
    }
}

struct Tunnel {
    tcp: crate::channel::Loopback,
    credit: Arc<Credit>,
    /// Bytes of the board's chunks taken so far: the next one must start here.
    received: u64,
}

#[derive(PartialEq)]
enum Role {
    /// Before the board's first message.
    Unsaid,
    Interactive,
    Background,
}

/// Serves a `bus` channel until the board leaves. `caller`: the board's key, as `boards.json` has it.
pub fn serve(wire: Wire, mut from_board: Sealed, to_board: Sealed, boards: &Path, caller: &str, session_key: [u8; 32]) -> Result<(), String> {
    let Wire { mut incoming, outgoing, tcp } = wire;
    let out = Mutex::new(Out { outgoing, sealer: to_board, codec: LaneCodec::default() });
    // Asked again each time: a board forgotten meanwhile gets no key.
    let trusted = || crate::boards::load(boards).is_ok_and(|list| list.trusted.iter().any(|board| board.key == caller));
    let fresh_id = {
        let mut bytes = [0u8; 16];
        getrandom::getrandom(&mut bytes).map_err(|_| "no random bytes")?;
        bytes.iter().map(|byte| format!("{byte:02x}")).collect::<String>()
    };
    let fresh = Arc::new(Session { key: session_key, caller: caller.to_string(), state: Mutex::default(), polite: Mutex::default() });
    {
        let mut all = sessions().lock().unwrap();
        all.retain(|_, session| session.state.lock().unwrap().left.is_none_or(|left| left.elapsed() < RESUMABLE));
        all.insert(fresh_id.clone(), fresh.clone());
    }
    let mut session = fresh.clone();
    let mut role = Role::Unsaid;
    let stop = AtomicBool::new(false);
    let mut tunnels: HashMap<u32, Tunnel> = HashMap::new();
    let result = std::thread::scope(|scope| {
        let result = (|| -> Result<(), String> {
            if !say(&out, Lane::Control, &json!({"bus": 1, "session": fresh_id})) {
                return Ok(());
            }
            let mut unread = Vec::new();
            let mut inbound = LaneCodec::default();
            let mut partial: HashMap<Lane, Vec<u8>> = HashMap::new();
            while let Some(mut message) = incoming.next() {
                from_board.open(&mut message)?;
                unread.extend(message);
                loop {
                    let (frame, used) = match bus::decode(&unread) {
                        Ok(Some(found)) => found,
                        Ok(None) => break,
                        Err(error) => return Err(format!("a broken bus frame: {error:?}")),
                    };
                    unread.drain(..used);
                    let Some(frame) = frame else { continue };
                    let frame = inbound.open(frame).map_err(|error| format!("a bus frame that doesn't inflate: {error}"))?;
                    if frame.lane == Lane::Tunnel {
                        if !tunnel_chunk(&frame, &out, &mut tunnels) {
                            return Ok(());
                        }
                        continue;
                    }
                    let whole = partial.entry(frame.lane).or_default();
                    whole.extend_from_slice(&frame.payload);
                    if whole.len() > 4 * 1024 * 1024 {
                        return Err("a bus message with no end".into());
                    }
                    if !frame.has(flags::LAST_CHUNK) {
                        continue;
                    }
                    let whole = partial.remove(&frame.lane).unwrap_or_default();
                    let Ok(message) = serde_json::from_slice::<Value>(&whole) else { continue };
                    if role == Role::Unsaid {
                        role = Role::Interactive;
                        if let Some(join) = message.get("join") {
                            let joined = proven(join["session"].as_str().unwrap_or(""), join["proof"].as_str().unwrap_or(""), caller);
                            let Some(joined) = joined else { return Ok(()) };
                            sessions().lock().unwrap().remove(&fresh_id);
                            session = joined;
                            role = Role::Background;
                            if !say(&out, Lane::Control, &json!({"joined": true})) {
                                return Ok(());
                            }
                            continue;
                        }
                        if let Some(resume) = message.get("resume") {
                            let found = proven(resume["session"].as_str().unwrap_or(""), resume["proof"].as_str().unwrap_or(""), caller);
                            let resumed = found.is_some();
                            if let Some(found) = found {
                                sessions().lock().unwrap().remove(&fresh_id);
                                found.state.lock().unwrap().left = None;
                                session = found;
                            }
                            if !say(&out, Lane::Control, &json!({"resumed": resumed})) {
                                return Ok(());
                            }
                            if resumed {
                                for reply in session.since(resume["seq"].as_u64().unwrap_or(0)) {
                                    if !say(&out, Lane::Control, &reply) {
                                        return Ok(());
                                    }
                                }
                            }
                            scope.spawn(|| ping(&out, &stop));
                            continue;
                        }
                        scope.spawn(|| ping(&out, &stop));
                    }
                    if frame.lane == Lane::Status {
                        if let Some(ms) = message["ping"].as_i64() {
                            if !say(&out, Lane::Status, &json!({"pong": ms})) {
                                return Ok(());
                            }
                        } else if let Some(ms) = message["pong"].as_i64() {
                            let rtt = Duration::from_millis(now_ms().saturating_sub(ms).max(0) as u64);
                            session.polite.lock().unwrap().record_rtt(rtt);
                        }
                        continue;
                    }
                    if !answer(&message, frame.lane, &out, &session, &mut tunnels, scope, boards, &trusted) {
                        return Ok(());
                    }
                }
            }
            Ok(())
        })();
        // Wakes the pinger, every tunnel's reader, and a send to the board stuck under one: the scope waits for them.
        stop.store(true, Ordering::SeqCst);
        tunnels.values().for_each(end);
        let _ = tcp.shutdown(Shutdown::Both);
        out.lock().unwrap().outgoing.finish();
        result
    });
    match role {
        Role::Background => {}
        // The board may come back for it.
        Role::Interactive => session.state.lock().unwrap().left = Some(Instant::now()),
        Role::Unsaid => {
            sessions().lock().unwrap().remove(&fresh_id);
        }
    }
    result
}

/// Pings the board every second on `status`, for the round trip the background class watches.
fn ping(out: &Mutex<Out>, stop: &AtomicBool) {
    while !stop.load(Ordering::SeqCst) {
        if !say(out, Lane::Status, &json!({"ping": now_ms()})) {
            return;
        }
        // shortcut: polled for the stop flag every 100 ms; a condvar if the wake-up ever matters.
        for _ in 0..10 {
            if stop.load(Ordering::SeqCst) {
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
    }
}

/// The board's bytes for one of its tunnels; false ends the channel.
fn tunnel_chunk(frame: &Frame, out: &Mutex<Out>, tunnels: &mut HashMap<u32, Tunnel>) -> bool {
    let Some((stream, offset, bytes)) = bus::parse_chunk(&frame.payload) else { return true };
    let Some(tunnel) = tunnels.get_mut(&stream) else { return true };
    // shortcut: a write to a slow loopback port holds up every lane; a writer thread per tunnel if that ever shows.
    if offset != tunnel.received || (&tunnel.tcp).write_all(bytes).is_err() {
        let tunnel = tunnels.remove(&stream).unwrap();
        end(&tunnel);
        return say(out, Lane::Control, &json!({"close": {"stream": stream}}));
    }
    tunnel.received += bytes.len() as u64;
    if frame.has(flags::LAST_CHUNK) {
        let _ = tunnel.tcp.shutdown(Shutdown::Write);
        return true;
    }
    bytes.is_empty() || say(out, Lane::Control, &bus::credit_message(stream, bytes.len() as u64))
}

fn end(tunnel: &Tunnel) {
    tunnel.credit.close();
    let _ = tunnel.tcp.shutdown(Shutdown::Both);
}

/// One JSON message from the board, on `lane`; false ends the channel.
#[allow(clippy::too_many_arguments)]
fn answer<'scope>(
    request: &Value,
    lane: Lane,
    out: &'scope Mutex<Out>,
    session: &Arc<Session>,
    tunnels: &mut HashMap<u32, Tunnel>,
    scope: &'scope std::thread::Scope<'scope, '_>,
    boards: &Path,
    trusted: &dyn Fn() -> bool,
) -> bool {
    let id = request.get("id").cloned().unwrap_or(Value::Null);
    if request.get("boards").is_some() || request.get("vault").is_some() {
        // A request answered before (resent after resuming): the same answer, not a second effect.
        if let Some(reply) = (!id.is_null()).then(|| session.cached(&id)).flatten() {
            return say(out, lane, &reply);
        }
        let reply = if let Some(asked) = request.get("boards") {
            // None: the board was forgotten since, by itself or at the host's terminal.
            let Some(reply) = crate::boards::answer(boards, &session.caller, asked.to_string().as_bytes(), crate::boards::now()) else {
                return false;
            };
            reply
        } else {
            if !trusted() {
                return false;
            }
            crate::vault::answer(boards, request["vault"].to_string().as_bytes())
        };
        let reply = session.record(id, serde_json::from_str::<Value>(&reply).unwrap_or(Value::Null));
        return say(out, lane, &reply);
    }
    if let Some(credit) = request.get("credit") {
        let stream = credit["stream"].as_u64().unwrap_or(u64::MAX);
        if let Some(tunnel) = u32::try_from(stream).ok().and_then(|stream| tunnels.get(&stream)) {
            let bytes = credit["bytes"].as_u64().unwrap_or(0);
            tunnel.credit.grant(bytes);
            session.polite.lock().unwrap().note_granted(bytes, Instant::now());
        }
        return true;
    }
    if let Some(stream) = request["close"]["stream"].as_u64().and_then(|stream| u32::try_from(stream).ok()) {
        if let Some(tunnel) = tunnels.remove(&stream) {
            end(&tunnel);
        }
        return true;
    }
    let opened = &request["open"];
    let (Some(stream), Some(port)) = (
        opened["stream"].as_u64().and_then(|stream| u32::try_from(stream).ok()),
        opened["port"].as_u64().and_then(|port| u16::try_from(port).ok()).filter(|port| *port != 0),
    ) else {
        return true;
    };
    let connected = if tunnels.contains_key(&stream) || tunnels.len() >= MOST_TUNNELS { None } else { crate::channel::loopback(port).ok() };
    let Some(tcp) = connected else {
        return say(out, Lane::Control, &json!({"close": {"stream": stream}}));
    };
    let (Ok(reading), credit) = (tcp.try_clone(), Arc::new(Credit { left: Mutex::new(Some(INITIAL_CREDIT)), granted: Condvar::new() })) else {
        return say(out, Lane::Control, &json!({"close": {"stream": stream}}));
    };
    let (held, polite) = (credit.clone(), session.clone());
    scope.spawn(move || pump(reading, stream, &held, out, &polite));
    tunnels.insert(stream, Tunnel { tcp, credit, received: 0 });
    true
}

/// The port's bytes to the board, within the credit it grants and while the interactive round trip
/// stays low, in chunks sized by the measured bandwidth; then the stream's last chunk.
fn pump(mut tcp: crate::channel::Loopback, stream: u32, credit: &Credit, out: &Mutex<Out>, session: &Session) {
    let mut buffer = vec![0u8; bus::chunk::MAX_CHUNK];
    let mut offset = 0u64;
    loop {
        // shortcut: polled every 20 ms while the round trip is high; a condvar on `record_rtt` if that ever costs.
        while session.paused() && credit.is_open() {
            std::thread::sleep(Duration::from_millis(20));
        }
        let size = session.polite.lock().unwrap().chunk_size();
        let count = match tcp.read(&mut buffer[..size]) {
            Ok(count) => count,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => 0,
        };
        if count == 0 {
            if credit.is_open() {
                send(out, chunk(stream, offset, &[], true));
            }
            return;
        }
        if !credit.take(count as u64) || !send(out, chunk(stream, offset, &buffer[..count], false)) {
            return;
        }
        offset += count as u64;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session() -> Session {
        Session { key: [7; 32], caller: "board".into(), state: Mutex::default(), polite: Mutex::default() }
    }

    #[test]
    fn a_repeated_request_id_gets_the_same_reply_and_a_resumed_line_the_ones_it_missed() {
        let session = session();
        let first = session.record(json!(1), json!({"ok": 1}));
        let second = session.record(json!(2), json!({"ok": 2}));
        assert_eq!(session.cached(&json!(1)), Some(first));
        assert_eq!(session.cached(&json!(3)), None);
        assert_eq!(session.since(1), vec![second]);
        assert!(session.since(2).is_empty());
    }

    #[test]
    fn only_old_replies_fall_out() {
        let session = session();
        for id in 0..(KEPT_REPLIES as u64 + 10) {
            session.record(json!(id), json!(id));
        }
        assert_eq!(session.cached(&json!(0)), None);
        assert!(session.cached(&json!(KEPT_REPLIES as u64 + 9)).is_some());
        assert_eq!(session.since(0).len(), KEPT_REPLIES);
    }

    #[test]
    fn a_join_needs_the_proof_of_the_session_key_and_the_same_board() {
        let key = bus::session_key(&[9u8; 64]);
        sessions().lock().unwrap().insert(
            "join-test".into(),
            Arc::new(Session { key, caller: "board".into(), state: Mutex::default(), polite: Mutex::default() }),
        );
        let proof = bus::join_proof(&key, "join-test");
        assert!(proven("join-test", &proof, "board").is_some());
        assert!(proven("join-test", &proof, "another board").is_none());
        assert!(proven("join-test", &bus::join_proof(&[1; 32], "join-test"), "board").is_none());
        sessions().lock().unwrap().remove("join-test");
    }
}
