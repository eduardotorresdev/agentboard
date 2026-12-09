//! A core that execs itself (SIGUSR2) keeps its pid, its programs and their screens.

use std::collections::HashMap;
use std::process::{Command, Stdio};
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError};
use std::time::{Duration, Instant};

use runtime::{core_socket, CoreEvent, CoreRequest, CoreSocket, FrameKind, LaunchSpec, Uuid};
use terminal::Terminal;

const TIMEOUT: Duration = Duration::from_secs(20);

struct Board {
    socket: CoreSocket,
    frames: Receiver<(FrameKind, Vec<u8>)>,
}

impl Board {
    fn open(path: &str) -> (Self, Vec<(Uuid, runtime::SessionStatus)>) {
        let deadline = Instant::now() + TIMEOUT;
        let stream = loop {
            match core_socket::connect(path) {
                Ok(stream) => break stream,
                Err(_) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(20)),
                Err(error) => panic!("no core on {path}: {error}"),
            }
        };
        let socket = CoreSocket::new(stream);
        let (sender, frames) = channel();
        socket.start(
            move |kind, payload| {
                let _ = sender.send((kind, payload.to_vec()));
            },
            || {},
        );
        let board = Self { socket, frames };
        board.socket.send_message(&CoreRequest::Hello { version: 8, oldest: Some(2), answers_questions: None, resume: None });
        let sessions = board.until(|kind, payload| match (kind == FrameKind::Control).then(|| serde_json::from_slice(payload).ok()).flatten() {
            Some(CoreEvent::Welcome { sessions, .. }) => Some(sessions),
            _ => None,
        });
        (board, sessions.expect("hung up"))
    }

    /// Reads frames until `wanted` picks one; none when the core hung up.
    fn until<T>(&self, mut wanted: impl FnMut(FrameKind, &[u8]) -> Option<T>) -> Option<T> {
        loop {
            match self.frames.recv_timeout(TIMEOUT) {
                Ok((kind, payload)) => {
                    if let Some(found) = wanted(kind, &payload) {
                        return Some(found);
                    }
                }
                Err(RecvTimeoutError::Disconnected) => return None,
                Err(RecvTimeoutError::Timeout) => panic!("the core sent nothing for {TIMEOUT:?}"),
            }
        }
    }

    /// Feeds session `id`'s output (and snapshots) into `terminal` until it shows `text`.
    fn until_shows(&self, id: Uuid, terminal: &mut Terminal, text: &str) {
        self.until(|kind, payload| {
            if Uuid::from_prefix(payload) == Some(id) {
                match kind {
                    FrameKind::Data => terminal.feed(&payload[16..]),
                    FrameKind::Snapshot => assert!(terminal.restore(&payload[16..])),
                    _ => {}
                }
            }
            terminal.screen_text().join("\n").contains(text).then_some(())
        })
        .unwrap_or_else(|| panic!("hung up before {text:?}"));
    }
}

#[test]
fn an_exec_keeps_the_pid_the_programs_and_their_screens() {
    let folder = std::env::temp_dir().join(format!("abexec-{}", &Uuid::new().to_string()[..8]));
    std::fs::create_dir_all(&folder).unwrap();
    let path = folder.join("core.sock").to_string_lossy().into_owned();
    let mut core = Command::new(env!("CARGO_BIN_EXE_agentboard"))
        .args(["core", "--socket", &path])
        .env("AGENTBOARD_HOME", folder.join("home"))
        .stdin(Stdio::null())
        .spawn()
        .unwrap();

    let (board, _) = Board::open(&path);
    let id = Uuid::new();
    let environment: HashMap<String, String> = [("PATH", "/usr/bin:/bin"), ("TERM", "xterm-256color")].map(|(key, value)| (key.to_string(), value.to_string())).into();
    let spec = LaunchSpec { executable: "/bin/sh".into(), arguments: vec!["-c".into(), "printf 'ready\\n'; exec cat".into()], environment, directory: "/".into() };
    board.socket.send_message(&CoreRequest::Start { id, spec, cols: 40, rows: 8 });
    let mut terminal = Terminal::new(40, 8);
    board.until_shows(id, &mut terminal, "ready");
    board.socket.send_to(FrameKind::Data, id, b"before\r");
    board.until_shows(id, &mut terminal, "before");

    let port = std::fs::read_to_string(folder.join("home/tools.port")).unwrap();
    // SAFETY: signals the core this test started.
    assert_eq!(unsafe { libc::kill(core.id() as i32, libc::SIGUSR2) }, 0);
    // The exec closes every board's connection.
    assert!(board.until(|_, _| None::<()>).is_none());

    let (board, sessions) = Board::open(&path);
    assert!(core.try_wait().unwrap().is_none(), "the core is the same process, still running");
    assert_eq!(std::fs::read_to_string(folder.join("home/tools.port")).unwrap(), port, "agents reach the tools where they did");
    let [(resumed, status)] = sessions.as_slice() else { panic!("{sessions:?}") };
    assert_eq!(*resumed, id);
    let pid = status.process_id.expect("the program runs");
    // SAFETY: signal 0 only asks whether the process exists.
    assert_eq!(unsafe { libc::kill(pid, 0) }, 0);
    board.socket.send_message(&CoreRequest::Attach { id });
    let mut terminal = Terminal::new(40, 8);
    board.until_shows(id, &mut terminal, "before");
    assert!(terminal.screen_text().join("\n").contains("ready"));
    board.socket.send_to(FrameKind::Data, id, b"after\r");
    board.until_shows(id, &mut terminal, "after");

    board.socket.send_message(&CoreRequest::Shutdown {});
    let deadline = Instant::now() + TIMEOUT;
    while core.try_wait().unwrap().is_none() {
        assert!(Instant::now() < deadline, "the core never exited");
        std::thread::sleep(Duration::from_millis(20));
    }
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn core_restart_execs_the_core_and_keeps_its_programs() {
    replaces_the_running_core_keeping_its_programs("--restart");
}

/// The scripts and the app always ask for `--take-over`: on a Rust core that is a restart in place.
#[test]
fn core_take_over_of_a_rust_core_restarts_it_in_place() {
    replaces_the_running_core_keeping_its_programs("--take-over");
}

fn replaces_the_running_core_keeping_its_programs(flag: &str) {
    let folder = std::env::temp_dir().join(format!("abrestart-{}", &Uuid::new().to_string()[..8]));
    std::fs::create_dir_all(&folder).unwrap();
    let path = folder.join("core.sock").to_string_lossy().into_owned();
    let mut core = Command::new(env!("CARGO_BIN_EXE_agentboard")).args(["core", "--socket", &path]).env("AGENTBOARD_HOME", folder.join("home")).stdin(Stdio::null()).spawn().unwrap();

    let (board, _) = Board::open(&path);
    let id = Uuid::new();
    let environment: HashMap<String, String> = [("PATH", "/usr/bin:/bin"), ("TERM", "xterm-256color")].map(|(key, value)| (key.to_string(), value.to_string())).into();
    let spec = LaunchSpec { executable: "/bin/sh".into(), arguments: vec!["-c".into(), "printf 'ready\\n'; exec cat".into()], environment, directory: "/".into() };
    board.socket.send_message(&CoreRequest::Start { id, spec, cols: 40, rows: 8 });
    let mut terminal = Terminal::new(40, 8);
    board.until_shows(id, &mut terminal, "ready");

    let restart = Command::new(env!("CARGO_BIN_EXE_agentboard")).args(["core", flag, "--socket", &path]).env("AGENTBOARD_HOME", folder.join("home")).output().unwrap();
    assert!(restart.status.success(), "{}", String::from_utf8_lossy(&restart.stderr));
    assert!(core.try_wait().unwrap().is_none(), "the core is the same process, still running");

    let (board, sessions) = Board::open(&path);
    let [(resumed, status)] = sessions.as_slice() else { panic!("{sessions:?}") };
    assert_eq!(*resumed, id);
    assert!(status.process_id.is_some());

    board.socket.send_message(&CoreRequest::Shutdown {});
    let deadline = Instant::now() + TIMEOUT;
    while core.try_wait().unwrap().is_none() {
        assert!(Instant::now() < deadline, "the core never exited");
        std::thread::sleep(Duration::from_millis(20));
    }
    let _ = std::fs::remove_dir_all(&folder);
}
