//! A channel carrying `bus` (docs/bus.md, Migration step 3): one sealed channel per board and
//! host, its plaintext a stream of bus frames. `control` carries `boards` and `vault` requests
//! (JSON, with request ids) and opens `tunnel` streams to loopback ports; `tunnel` carries their
//! bytes as chunks with stream ids, under credit flow control. The host answers all of it
//! itself, as on the per-request channels: the core never sees the vault or who a board is.
//!
//! Board to host on `control`: `{"id":n,"boards":{..}}`, `{"id":n,"vault":{..}}`,
//! `{"open":{"stream":s,"port":p}}`, `{"credit":{"stream":s,"bytes":n}}`, `{"close":{"stream":s}}`.
//! Host to board: `{"bus":1}` first, `{"id":n,"reply":{..}}`, `credit` and `close` as above.
//! A tunnel chunk flagged last with no bytes ends that direction of its stream.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{Shutdown, TcpStream};
use std::path::Path;
use std::sync::{Arc, Condvar, Mutex};

use bus::{flags, Frame, Lane, INITIAL_CREDIT};
use serde_json::{json, Value};

use crate::channel::{Sealed, CHUNK};
use crate::wire::{Outgoing, Wire};

/// Tunnel chunks this host sends: small enough that a frame fits one sealed message.
const TUNNEL_CHUNK: usize = 16 * 1024;
const MOST_TUNNELS: usize = 64;

/// The sealed direction to the board, shared by the loop and every tunnel's reader.
struct Out {
    outgoing: Box<dyn Outgoing>,
    sealer: Sealed,
}

fn send(out: &Mutex<Out>, frame: &Frame) -> bool {
    let mut bytes = Vec::new();
    bus::encode(frame, &mut bytes);
    // One lock for all of a frame's messages: frames never interleave.
    let mut out = out.lock().unwrap();
    for piece in bytes.chunks(CHUNK) {
        let mut message = piece.to_vec();
        if out.sealer.seal(&mut message).is_err() || !out.outgoing.send(message) {
            return false;
        }
    }
    true
}

fn control(out: &Mutex<Out>, message: Value) -> bool {
    send(
        out,
        &Frame::new(Lane::Control, 0, message.to_string().into_bytes()),
    )
}

fn chunk(stream: u32, offset: u64, bytes: &[u8], last: bool) -> Frame {
    let payload = [&stream.to_be_bytes()[..], &offset.to_be_bytes()[..], bytes].concat();
    Frame::new(
        Lane::Tunnel,
        if last { flags::LAST_CHUNK } else { 0 },
        payload,
    )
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

    fn close(&self) {
        *self.left.lock().unwrap() = None;
        self.granted.notify_all();
    }
}

struct Tunnel {
    tcp: TcpStream,
    credit: Arc<Credit>,
    /// Bytes of the board's chunks taken so far: the next one must start here.
    received: u64,
}

/// Serves a `bus` channel until the board leaves. `caller`: the board's key, as `boards.json` has it.
pub fn serve(
    wire: Wire,
    mut from_board: Sealed,
    to_board: Sealed,
    boards: &Path,
    caller: &str,
) -> Result<(), String> {
    let Wire {
        mut incoming,
        outgoing,
        tcp,
    } = wire;
    let out = Mutex::new(Out {
        outgoing,
        sealer: to_board,
    });
    // Asked again each time: a board forgotten meanwhile gets no key.
    let trusted = || {
        crate::boards::load(boards)
            .is_ok_and(|list| list.trusted.iter().any(|board| board.key == caller))
    };
    let mut tunnels: HashMap<u32, Tunnel> = HashMap::new();
    std::thread::scope(|scope| {
        let result = (|| -> Result<(), String> {
            if !control(&out, json!({"bus": 1})) {
                return Ok(());
            }
            let mut unread = Vec::new();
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
                    // Unknown lanes and flags are skipped; nothing on this channel is compressed.
                    let Some(frame) = frame.filter(|frame| !frame.has(flags::COMPRESSED)) else {
                        continue;
                    };
                    match frame.lane {
                        Lane::Control => {
                            let Ok(request) = serde_json::from_slice::<Value>(&frame.payload)
                            else {
                                continue;
                            };
                            if !answer(
                                &request,
                                &out,
                                &mut tunnels,
                                scope,
                                boards,
                                caller,
                                &trusted,
                            ) {
                                return Ok(());
                            }
                        }
                        Lane::Tunnel => {
                            let Some((stream, offset, bytes)) = bus::parse_chunk(&frame.payload)
                            else {
                                continue;
                            };
                            let Some(tunnel) = tunnels.get_mut(&stream) else {
                                continue;
                            };
                            // shortcut: a write to a slow loopback port holds up every lane; a writer thread per tunnel if that ever shows.
                            if offset != tunnel.received || (&tunnel.tcp).write_all(bytes).is_err()
                            {
                                let tunnel = tunnels.remove(&stream).unwrap();
                                end(&tunnel);
                                control(&out, json!({"close": {"stream": stream}}));
                                continue;
                            }
                            tunnel.received += bytes.len() as u64;
                            if frame.has(flags::LAST_CHUNK) {
                                let _ = tunnel.tcp.shutdown(Shutdown::Write);
                            } else if !bytes.is_empty()
                                && !control(&out, bus::credit_message(stream, bytes.len() as u64))
                            {
                                return Ok(());
                            }
                        }
                        _ => {}
                    }
                }
                if unread.len() > 2 * CHUNK {
                    return Err("a bus frame with no end".into());
                }
            }
            Ok(())
        })();
        // Wakes every tunnel's reader, and a send to the board stuck under one: the scope waits for them.
        tunnels.values().for_each(end);
        let _ = tcp.shutdown(Shutdown::Both);
        out.lock().unwrap().outgoing.finish();
        result
    })
}

fn end(tunnel: &Tunnel) {
    tunnel.credit.close();
    let _ = tunnel.tcp.shutdown(Shutdown::Both);
}

/// One control message from the board; false ends the channel.
fn answer<'scope>(
    request: &Value,
    out: &'scope Mutex<Out>,
    tunnels: &mut HashMap<u32, Tunnel>,
    scope: &'scope std::thread::Scope<'scope, '_>,
    boards: &Path,
    caller: &str,
    trusted: &dyn Fn() -> bool,
) -> bool {
    let id = request.get("id").cloned().unwrap_or(Value::Null);
    if let Some(asked) = request.get("boards") {
        // None: the board was forgotten since, by itself or at the host's terminal.
        let Some(reply) = crate::boards::answer(
            boards,
            caller,
            asked.to_string().as_bytes(),
            crate::boards::now(),
        ) else {
            return false;
        };
        return control(
            out,
            json!({"id": id, "reply": serde_json::from_str::<Value>(&reply).unwrap_or(Value::Null)}),
        );
    }
    if let Some(asked) = request.get("vault") {
        if !trusted() {
            return false;
        }
        let reply = crate::vault::answer(boards, asked.to_string().as_bytes());
        return control(
            out,
            json!({"id": id, "reply": serde_json::from_str::<Value>(&reply).unwrap_or(Value::Null)}),
        );
    }
    if let Some(credit) = request.get("credit") {
        let stream = credit["stream"].as_u64().unwrap_or(u64::MAX);
        if let Some(tunnel) = u32::try_from(stream)
            .ok()
            .and_then(|stream| tunnels.get(&stream))
        {
            tunnel.credit.grant(credit["bytes"].as_u64().unwrap_or(0));
        }
        return true;
    }
    if let Some(stream) = request["close"]["stream"]
        .as_u64()
        .and_then(|stream| u32::try_from(stream).ok())
    {
        if let Some(tunnel) = tunnels.remove(&stream) {
            end(&tunnel);
        }
        return true;
    }
    let opened = &request["open"];
    let (Some(stream), Some(port)) = (
        opened["stream"]
            .as_u64()
            .and_then(|stream| u32::try_from(stream).ok()),
        opened["port"]
            .as_u64()
            .and_then(|port| u16::try_from(port).ok())
            .filter(|port| *port != 0),
    ) else {
        return true;
    };
    let connected = if tunnels.contains_key(&stream) || tunnels.len() >= MOST_TUNNELS {
        None
    } else {
        crate::channel::loopback(port).ok()
    };
    let Some(tcp) = connected else {
        return control(out, json!({"close": {"stream": stream}}));
    };
    let (Ok(reading), credit) = (
        tcp.try_clone(),
        Arc::new(Credit {
            left: Mutex::new(Some(INITIAL_CREDIT)),
            granted: Condvar::new(),
        }),
    ) else {
        return control(out, json!({"close": {"stream": stream}}));
    };
    let held = credit.clone();
    scope.spawn(move || pump(reading, stream, &held, out));
    tunnels.insert(
        stream,
        Tunnel {
            tcp,
            credit,
            received: 0,
        },
    );
    true
}

/// The port's bytes to the board, within the credit it grants, then the stream's last chunk.
fn pump(mut tcp: TcpStream, stream: u32, credit: &Credit, out: &Mutex<Out>) {
    let mut buffer = vec![0u8; TUNNEL_CHUNK];
    let mut offset = 0u64;
    loop {
        let count = match tcp.read(&mut buffer) {
            Ok(count) => count,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => 0,
        };
        if count == 0 {
            if credit.left.lock().unwrap().is_some() {
                send(out, &chunk(stream, offset, &[], true));
            }
            return;
        }
        if !credit.take(count as u64) || !send(out, &chunk(stream, offset, &buffer[..count], false))
        {
            return;
        }
        offset += count as u64;
    }
}
