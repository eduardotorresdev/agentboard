//! Taking over from a Swift core: the receiving half of `CoreHandoff.swift`, byte for byte. (A
//! Rust core replaces itself by exec'ing in place instead: see `core_handoff`.)
//!
//! The new core connects to the old one's socket and sends `takeOver` as a `control` frame. The
//! old one answers one byte (`ACCEPTED`), then a 4-byte big-endian length and the manifest as
//! JSON; the new one answers `MANIFEST_READ`; the old one sends the descriptors with SCM_RIGHTS
//! (one payload byte each batch): the lock file, the listener, one PTY master per running
//! session, in the manifest's order, then the service's. The new one answers `1`, and the old
//! one exits. The programs aren't children of this core, so it notices their exits another way
//! (`process_exit`) and never learns their exit codes.

use std::io::{Read, Write};
use std::os::fd::{FromRawFd, IntoRawFd, OwnedFd, RawFd};
use std::time::Duration;

use serde::Deserialize;

use crate::core_handoff::{Manifest, Session};
use crate::core_protocol::{CoreRequest, Data, FrameKind, SessionStatus, MAXIMUM_FRAME};
use crate::{core_socket, process_exit, Uuid};

/// What the old core answers `takeOver` with before anything else.
const ACCEPTED: u8 = 2;
/// What the new core sends once it has the whole manifest.
const MANIFEST_READ: u8 = 3;

/// `HandoffManifest` as Swift's synthesized `Codable` writes it.
#[derive(Deserialize)]
struct Wire {
    #[serde(rename = "processID")]
    process_id: i32,
    sessions: Vec<WireSession>,
    /// The service's state (`Orchestrator.Inherited` as JSON), base64.
    #[serde(default)]
    service: Option<Data>,
    #[serde(rename = "serviceDescriptors")]
    service_descriptors: usize,
}

#[derive(Deserialize)]
struct WireSession {
    id: Uuid,
    running: bool,
    #[serde(rename = "processID")]
    process_id: i32,
    status: SessionStatus,
    snapshot: Data,
    #[serde(default)]
    input: Option<Data>,
}

/// What an old (Swift) core handed over.
pub struct Taken {
    /// The old core's pid.
    pub process_id: i32,
    /// The lock, the listener and the sessions, ready for `CoreServer::resume`. Its `service` and
    /// `service_descriptors` are empty: the service's own are below, for the service to translate.
    pub manifest: Manifest,
    /// The old service's state, in its own format.
    pub service: Option<Vec<u8>>,
    /// The old service's descriptors, in its order, all ours now.
    pub service_descriptors: Vec<RawFd>,
}

/// Asks the core at `socket_path` to hand everything over and takes it, then waits (up to 5 s)
/// for it to exit, so what it held (the tool server's port) is free. `timeout` bounds the wait
/// for its manifest, which it sends once its tool calls in flight are done.
pub fn take_over(socket_path: &str, timeout: Duration) -> Result<Taken, String> {
    let mut stream = core_socket::connect(socket_path).map_err(|error| format!("no core answers on {socket_path}: {}", crate::error_text(&error)))?;
    stream.set_read_timeout(Some(Duration::from_secs(2))).map_err(|error| error.to_string())?;
    let request = serde_json::to_vec(&CoreRequest::TakeOver {}).map_err(|error| error.to_string())?;
    let mut frame = (1 + request.len() as u32).to_be_bytes().to_vec();
    frame.push(FrameKind::Control as u8);
    frame.extend(request);
    stream.write_all(&frame).map_err(|error| format!("couldn't ask: {}", crate::error_text(&error)))?;
    if read_exactly(&mut stream, 1)? != [ACCEPTED] {
        return Err("it can't hand over (an older build?)".into());
    }
    stream.set_read_timeout(Some(timeout)).map_err(|error| error.to_string())?;
    let size = u32::from_be_bytes(read_exactly(&mut stream, 4).map_err(|error| format!("no answer: {error}"))?.try_into().unwrap()) as usize;
    if size > MAXIMUM_FRAME {
        return Err("its answer wasn't a handoff manifest".into());
    }
    let wire: Wire = serde_json::from_slice(&read_exactly(&mut stream, size)?).map_err(|error| format!("its answer wasn't a handoff manifest: {error}"))?;
    stream.write_all(&[MANIFEST_READ]).map_err(|_| "it hung up after the manifest".to_string())?;

    let running = wire.sessions.iter().filter(|session| session.running).count();
    let expected = 2 + running + wire.service_descriptors;
    let mut fds: Vec<OwnedFd> = Vec::new();
    while fds.len() < expected {
        match receive_descriptors(&stream) {
            Some(batch) if !batch.is_empty() => fds.extend(batch),
            _ => return Err(format!("got {} of {expected} descriptors", fds.len())),
        }
    }
    let _ = stream.write_all(&[1]);

    let mut fds = fds.into_iter().map(IntoRawFd::into_raw_fd);
    let (lock, listener) = (fds.next(), fds.next().expect("two descriptors at least"));
    let sessions = wire
        .sessions
        .into_iter()
        .map(|session| {
            let fd = session.running.then(|| fds.next().expect("one per running session"));
            if let Some(fd) = fd {
                // SAFETY: only sets flags on a descriptor owned here: the worker reads until it would block.
                unsafe { libc::fcntl(fd, libc::F_SETFL, libc::fcntl(fd, libc::F_GETFL) | libc::O_NONBLOCK) };
            }
            Session { id: session.id, pid: session.process_id, fd, state: session.status.state, exit_code: session.status.exit_code, snapshot: session.snapshot, input: session.input.unwrap_or_default(), cgroup: None }
        })
        .collect();
    let manifest = Manifest { version: Manifest::VERSION, lock, listener, sessions, service: serde_json::Value::Null, service_descriptors: Vec::new() };
    // It exits right away; until then it would still answer a board that slipped in.
    process_exit::wait_exit(wire.process_id, Some(Duration::from_secs(5)));
    Ok(Taken { process_id: wire.process_id, manifest, service: wire.service.map(|data| data.0), service_descriptors: fds.collect() })
}

fn read_exactly(stream: &mut impl Read, count: usize) -> Result<Vec<u8>, String> {
    let mut bytes = vec![0; count];
    stream.read_exact(&mut bytes).map_err(|error| match error.kind() {
        std::io::ErrorKind::UnexpectedEof => "it hung up".to_string(),
        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut => "timed out".to_string(),
        _ => crate::error_text(&error),
    })?;
    Ok(bytes)
}

/// The descriptors one payload byte carries, close-on-exec; none when the line ended or the
/// message came without any.
fn receive_descriptors(stream: &impl std::os::fd::AsRawFd) -> Option<Vec<OwnedFd>> {
    const MOST: usize = 64;
    // Aligned for a `cmsghdr`.
    // SAFETY: CMSG_SPACE only computes a size.
    let mut control = vec![0u64; unsafe { libc::CMSG_SPACE((MOST * 4) as u32) } as usize / 8 + 1];
    let mut byte = 0u8;
    let mut vector = libc::iovec { iov_base: (&mut byte as *mut u8).cast(), iov_len: 1 };
    // SAFETY: zeroed msghdr is valid; the buffers it points at outlive the recvmsg.
    let mut message: libc::msghdr = unsafe { std::mem::zeroed() };
    message.msg_iov = &mut vector;
    message.msg_iovlen = 1;
    message.msg_control = control.as_mut_ptr().cast();
    message.msg_controllen = (control.len() * 8) as _;
    loop {
        // SAFETY: `message` is set up above.
        let got = unsafe { libc::recvmsg(stream.as_raw_fd(), &mut message, 0) };
        if got == 1 {
            break;
        }
        if got < 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
            continue;
        }
        return None;
    }
    let mut fds = Vec::new();
    // SAFETY: walks the control messages the kernel wrote into `control`; each SCM_RIGHTS one
    // holds whole descriptors, which this takes ownership of exactly once.
    unsafe {
        let mut header = libc::CMSG_FIRSTHDR(&message);
        while !header.is_null() {
            if (*header).cmsg_level == libc::SOL_SOCKET && (*header).cmsg_type == libc::SCM_RIGHTS {
                let count = ((*header).cmsg_len as usize - libc::CMSG_LEN(0) as usize) / 4;
                let data = libc::CMSG_DATA(header) as *const RawFd;
                for index in 0..count {
                    let fd = std::ptr::read_unaligned(data.add(index));
                    libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
                    fds.push(OwnedFd::from_raw_fd(fd));
                }
            }
            header = libc::CMSG_NXTHDR(&message, header);
        }
    }
    // Some were cut off: the sender sent more than fits, which it never does (16 a batch).
    (message.msg_flags & libc::MSG_CTRUNC == 0).then_some(fds)
}
