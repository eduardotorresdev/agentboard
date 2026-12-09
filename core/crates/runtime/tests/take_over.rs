//! Taking over from a Swift core (`core_takeover`), against a sender that speaks `CoreHandoff.swift`'s
//! framing: the golden manifest in `core/fixtures/handoff`, descriptors in batches with SCM_RIGHTS,
//! and a program on a PTY that carries on after the handover.

use std::io::{Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::mpsc::channel;
use std::time::{Duration, Instant};

use base64::Engine;
use runtime::core_takeover::take_over;
use runtime::{AgentSession, Released, SessionStatus, State, Uuid};
use serde_json::{json, Value};

fn fixture(name: &str) -> Vec<u8> {
    std::fs::read(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../fixtures/handoff").join(name)).unwrap()
}

fn base64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

/// One payload byte carrying `fds`, as `CoreHandoff.sendDescriptors` sends them.
fn send_descriptors(socket: &UnixStream, fds: &[RawFd]) {
    let mut control = vec![0u64; unsafe { libc::CMSG_SPACE((fds.len() * 4) as u32) } as usize / 8 + 1];
    let mut byte = 0u8;
    let mut vector = libc::iovec { iov_base: (&mut byte as *mut u8).cast(), iov_len: 1 };
    // SAFETY: a msghdr over buffers that outlive the sendmsg, with one SCM_RIGHTS message filled in.
    unsafe {
        let mut message: libc::msghdr = std::mem::zeroed();
        message.msg_iov = &mut vector;
        message.msg_iovlen = 1;
        message.msg_control = control.as_mut_ptr().cast();
        message.msg_controllen = libc::CMSG_SPACE((fds.len() * 4) as u32) as _;
        let header = libc::CMSG_FIRSTHDR(&message);
        (*header).cmsg_level = libc::SOL_SOCKET;
        (*header).cmsg_type = libc::SCM_RIGHTS;
        (*header).cmsg_len = libc::CMSG_LEN((fds.len() * 4) as u32) as _;
        std::ptr::copy_nonoverlapping(fds.as_ptr(), libc::CMSG_DATA(header).cast(), fds.len());
        assert_eq!(libc::sendmsg(socket.as_raw_fd(), &message, 0), 1);
    }
}

/// The old core: answers `takeOver` as `CoreServer.handOff` and `CoreHandoff.send` do.
fn swift_sender(path: &str, manifest: Value, fds: Vec<RawFd>) -> std::thread::JoinHandle<()> {
    let listener = UnixListener::bind(path).unwrap();
    std::thread::spawn(move || {
        let (mut socket, _) = listener.accept().unwrap();
        // A 4-byte big-endian length (the kind and the JSON), the `control` kind, `CoreRequest.takeOver`.
        let mut request = vec![0; 4 + 1 + br#"{"takeOver":{}}"#.len()];
        socket.read_exact(&mut request).unwrap();
        assert_eq!(request, [&[0, 0, 0, 16, 1][..], br#"{"takeOver":{}}"#].concat());
        socket.write_all(&[2]).unwrap();
        let body = serde_json::to_vec(&manifest).unwrap();
        socket.write_all(&[(body.len() >> 24) as u8, (body.len() >> 16) as u8, (body.len() >> 8) as u8, body.len() as u8]).unwrap();
        socket.write_all(&body).unwrap();
        let mut answer = [0];
        socket.read_exact(&mut answer).unwrap();
        assert_eq!(answer, [3]);
        for batch in fds.chunks(16) {
            send_descriptors(&socket, batch);
        }
        socket.read_exact(&mut answer).unwrap();
        assert_eq!(answer, [1]);
        // As the old core does: the duplicates it sent are closed, the originals' end is the core's exit.
        fds.into_iter().for_each(|fd| unsafe { _ = libc::close(fd) });
    })
}

fn socket_path(name: &str) -> String {
    std::env::temp_dir().join(format!("takeover-{name}-{}", std::process::id())).to_string_lossy().into_owned()
}

fn open_file() -> RawFd {
    let file = std::fs::File::open("/dev/null").unwrap();
    std::os::fd::IntoRawFd::into_raw_fd(file)
}

#[test]
fn the_golden_manifest_and_its_descriptors_are_taken() {
    let path = socket_path("golden");
    let mut manifest: Value = serde_json::from_slice(&fixture("manifest.json")).unwrap();
    // A pid that isn't any process's: the new core waits for the old one to exit.
    manifest["processID"] = json!(i32::MAX - 1);
    // The lock, the listener, one master for the running session, then the service's five.
    let master = unsafe {
        let (mut master, mut slave) = (0, 0);
        assert_eq!(libc::openpty(&mut master, &mut slave, std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut()), 0);
        libc::close(slave);
        master
    };
    let fds: Vec<RawFd> = [open_file(), open_file(), master].into_iter().chain((0..5).map(|_| open_file())).collect();
    let sender = swift_sender(&path, manifest, fds);

    let taken = take_over(&path, Duration::from_secs(5)).unwrap();
    sender.join().unwrap();
    assert_eq!(taken.process_id, i32::MAX - 1);
    assert_eq!(taken.service_descriptors.len(), 5);
    assert!(taken.manifest.lock.is_some());
    let (running, exited) = (&taken.manifest.sessions[0], &taken.manifest.sessions[1]);
    assert_eq!(running.id, Uuid::parse("00000001-ABCD-4EF0-8A1B-000000000001").unwrap());
    assert_eq!((running.pid, running.state.clone(), running.snapshot.0.as_slice(), running.input.0.as_slice()), (4242, State::Running, &b"\x01snapshot-bytes"[..], &b"ls\r"[..]));
    let flags = unsafe { libc::fcntl(running.fd.unwrap(), libc::F_GETFL) };
    assert_ne!(flags & libc::O_NONBLOCK, 0, "a master is read until it would block");
    assert_eq!((exited.id, exited.fd, exited.state.clone(), exited.exit_code, exited.input.0.len()), (Uuid::parse("00000002-ABCD-4EF0-8A1B-000000000002").unwrap(), None, State::Exited, Some(3), 0));
    // The service's state travels as the bytes Swift encoded.
    let state: Value = serde_json::from_slice(taken.service.as_ref().unwrap()).unwrap();
    assert_eq!(state, serde_json::from_slice::<Value>(&fixture("inherited.json")).unwrap());
    let _ = std::fs::remove_file(path);
}

#[test]
fn a_core_that_cant_hand_over_is_told_apart() {
    let path = socket_path("refused");
    let listener = UnixListener::bind(&path).unwrap();
    let old = std::thread::spawn(move || {
        // An older build: answers something else than `accepted`.
        let (mut socket, _) = listener.accept().unwrap();
        socket.read_exact(&mut [0; 20]).unwrap();
        socket.write_all(&[0]).unwrap();
    });
    let error = take_over(&path, Duration::from_secs(1)).err().unwrap();
    old.join().unwrap();
    assert!(error.contains("can't hand over"), "{error}");
    let _ = std::fs::remove_file(&path);
    assert!(take_over(&path, Duration::from_secs(1)).err().unwrap().contains("no core answers"));
}

/// A program on a PTY that isn't this process's child (its shell is gone): it reads a line and
/// answers, so what the adopting side reports shows whether it still runs and is still fed.
fn orphan_on_a_pty() -> (OwnedFd, i32) {
    let (master, slave) = unsafe {
        let (mut master, mut slave) = (0, 0);
        assert_eq!(libc::openpty(&mut master, &mut slave, std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut()), 0);
        (OwnedFd::from_raw_fd(master), OwnedFd::from_raw_fd(slave))
    };
    let mut shell = Command::new("sh");
    shell.arg("-c").arg("exec 3<&0; (read line <&3; echo got:$line) & echo $!").stdin(Stdio::from(slave.try_clone().unwrap())).stdout(Stdio::from(slave.try_clone().unwrap())).stderr(Stdio::from(slave));
    assert!(shell.status().unwrap().success());
    // Its pid is the first line the master gives.
    let mut text = String::new();
    let deadline = Instant::now() + Duration::from_secs(5);
    while !text.contains('\n') {
        assert!(Instant::now() < deadline, "no pid from the shell: {text:?}");
        let mut chunk = [0u8; 64];
        let got = unsafe { libc::read(master.as_raw_fd(), chunk.as_mut_ptr().cast(), chunk.len()) };
        assert!(got > 0);
        text.push_str(&String::from_utf8_lossy(&chunk[..got as usize]));
    }
    (master, text.trim().parse().unwrap())
}

#[test]
fn a_program_handed_over_keeps_running_is_fed_and_its_exit_is_noticed() {
    let path = socket_path("live");
    let (master, pid) = orphan_on_a_pty();
    let manifest = json!({
        "processID": i32::MAX - 1,
        "serviceDescriptors": 0,
        "sessions": [{
            "id": "00000001-ABCD-4EF0-8A1B-000000000001", "running": true, "processID": pid,
            "status": {"state": {"running": {}}, "processID": pid},
            "snapshot": base64(b""), "input": base64(b"hello\r"),
        }],
    });
    let (lock, listener) = (open_file(), open_file());
    let sender = swift_sender(&path, manifest, vec![lock, listener, std::os::fd::IntoRawFd::into_raw_fd(master)]);
    let mut taken = take_over(&path, Duration::from_secs(5)).unwrap();
    sender.join().unwrap();
    let session = taken.manifest.sessions.remove(0);

    let adopted = AgentSession::adopt(
        &session.snapshot.0,
        session.state,
        session.exit_code,
        session.fd.map(|fd| Released { master: unsafe { OwnedFd::from_raw_fd(fd) }, pid: session.pid, input: session.input.0, cgroup: None }),
    );
    let (statuses, seen) = channel::<SessionStatus>();
    adopted.set_on_status(move |status| _ = statuses.send(status));
    // What was typed and not yet taken reaches the program, and what it answers arrives.
    let deadline = Instant::now() + Duration::from_secs(10);
    let ended = loop {
        assert!(Instant::now() < deadline, "never ended: {:?}\n{}", adopted.status(), adopted.with_terminal(|terminal| terminal.screen_text().join("\n")));
        if let Ok(status) = seen.recv_timeout(Duration::from_millis(50)) {
            if status.process_id.is_none() {
                break status;
            }
        }
    };
    assert!(adopted.with_terminal(|terminal| terminal.screen_text().join("\n")).contains("got:hello"));
    // Not its child: how it ended is lost, but that it ended is not.
    assert_eq!(ended, SessionStatus { state: State::Exited, process_id: None, exit_code: None });
    let _ = std::fs::remove_file(path);
}
