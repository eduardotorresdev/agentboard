//! `agentboard core --restart [--socket <path>]`: has the core serving a socket exec its binary
//! again in place (its programs keep running) and waits until the new one answers. Works where
//! there is no service manager: the Mac app and its scripts call this, not `systemctl`.

use std::os::fd::AsRawFd;
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError};
use std::time::{Duration, Instant};

use runtime::core_protocol::{self, VERSION};
use runtime::{core_socket, CoreEvent, CoreRequest, CoreSocket, FrameKind};

/// The core drains tool calls for up to 30 s before it execs.
const EXEC_WAIT: Duration = Duration::from_secs(45);
const ANSWER_WAIT: Duration = Duration::from_secs(20);

/// The socket `--restart` names (the default one when no `--socket`), or none when `arguments`
/// (what follows `core`) aren't a restart.
pub fn parse(arguments: &[String]) -> Option<String> {
    let mut rest: Vec<&str> = arguments.iter().map(String::as_str).collect();
    let position = rest.iter().position(|argument| *argument == "--restart")?;
    rest.remove(position);
    match rest[..] {
        [] => Some(core_protocol::socket_path()),
        ["--socket", path] => Some(path.to_string()),
        _ => None,
    }
}

/// The process on the other end of a connected socket: the core, which keeps its pid across an exec.
fn peer_pid(socket: &impl AsRawFd) -> Option<i32> {
    let fd = socket.as_raw_fd();
    #[cfg(target_os = "linux")]
    let (level, name) = (libc::SOL_SOCKET, libc::SO_PEERCRED);
    #[cfg(target_os = "macos")]
    let (level, name) = (libc::SOL_LOCAL, libc::LOCAL_PEERPID);
    let mut buffer = [0u8; 16];
    let mut length = buffer.len() as libc::socklen_t;
    // SAFETY: getsockopt writes at most `length` bytes into `buffer`, which is larger than either option.
    if unsafe { libc::getsockopt(fd, level, name, buffer.as_mut_ptr().cast(), &mut length) } != 0 {
        return None;
    }
    // ucred is { pid, uid, gid } and LOCAL_PEERPID is the pid alone: either way it comes first.
    Some(i32::from_ne_bytes(buffer[..4].try_into().ok()?)).filter(|pid| *pid > 0)
}

/// A board connection the core has welcomed; `closed` disconnects when the core hangs up.
struct Line {
    socket: CoreSocket,
    closed: Receiver<()>,
    pid: Option<i32>,
}

fn open(path: &str, wait: Duration) -> Option<Line> {
    let deadline = Instant::now() + wait;
    loop {
        if let Some(line) = hello(path, deadline) {
            return Some(line);
        }
        if Instant::now() >= deadline {
            return None;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

fn hello(path: &str, deadline: Instant) -> Option<Line> {
    let stream = core_socket::connect(path).ok()?;
    let pid = peer_pid(&stream);
    let socket = CoreSocket::new(stream);
    let (welcomed, welcome) = channel();
    let (sender, closed) = channel::<()>();
    socket.start(
        move |kind, payload| {
            if kind == FrameKind::Control && matches!(serde_json::from_slice(payload), Ok(CoreEvent::Welcome { .. })) {
                let _ = welcomed.send(());
            }
        },
        move || drop(sender),
    );
    socket.send_message(&CoreRequest::Hello { version: VERSION, oldest: None, answers_questions: None, resume: None });
    welcome.recv_timeout(deadline.saturating_duration_since(Instant::now())).ok()?;
    Some(Line { socket, closed, pid })
}

/// The executable `pid` runs, when the system tells.
fn executable(pid: i32) -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        let mut buffer = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
        // SAFETY: the buffer is the size proc_pidpath asks for.
        let count = unsafe { libc::proc_pidpath(pid, buffer.as_mut_ptr().cast(), buffer.len() as u32) };
        (count > 0).then(|| String::from_utf8_lossy(&buffer[..count as usize]).into_owned())
    }
    #[cfg(not(target_os = "macos"))]
    std::fs::read_link(format!("/proc/{pid}/exe")).ok().map(|path| path.to_string_lossy().into_owned())
}

/// Whether the core answering on `path` is the Swift one; none when no core answers.
pub fn runs_swift(path: &str) -> Option<bool> {
    let line = open(path, Duration::from_secs(2))?;
    let swift = line.pid.and_then(executable).is_some_and(|path| path.ends_with("/AgentBoardCore"));
    line.socket.close();
    Some(swift)
}

/// Restarts the core on `path`: Ok once a new one answers there.
pub fn restart(path: &str) -> Result<(), String> {
    let line = open(path, ANSWER_WAIT).ok_or_else(|| format!("no core answers on {path}"))?;
    let pid = line.pid.ok_or("can't tell which process serves the socket")?;
    // The Swift core dies of SIGUSR2, and its programs with it: it is replaced by `--take-over`.
    if executable(pid).is_some_and(|path| path.ends_with("/AgentBoardCore")) {
        return Err("the running core is the Swift one; replace it with `agentboard core --take-over`".into());
    }
    // SAFETY: signals the process serving the socket, which handles SIGUSR2 by exec'ing itself.
    if unsafe { libc::kill(pid, libc::SIGUSR2) } != 0 {
        return Err(format!("couldn't signal the core (pid {pid}): {}", std::io::Error::last_os_error()));
    }
    // The exec closes every board's connection: that is how we know the old core is gone.
    match line.closed.recv_timeout(EXEC_WAIT) {
        Err(RecvTimeoutError::Disconnected) => {}
        _ => return Err("the core didn't restart in time (it keeps running as it was)".into()),
    }
    line.socket.close();
    open(path, ANSWER_WAIT).map(drop).ok_or_else(|| format!("the core didn't answer on {path} after restarting"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn arguments(list: &[&str]) -> Vec<String> {
        list.iter().map(|argument| argument.to_string()).collect()
    }

    #[test]
    fn parses_a_restart_with_or_without_a_socket() {
        assert_eq!(parse(&arguments(&["--restart"])), Some(core_protocol::socket_path()));
        assert_eq!(parse(&arguments(&["--restart", "--socket", "/a"])), Some("/a".into()));
        assert_eq!(parse(&arguments(&["--socket", "/a", "--restart"])), Some("/a".into()));
        assert_eq!(parse(&arguments(&["--socket", "/a"])), None);
        assert_eq!(parse(&arguments(&["--restart", "--bogus"])), None);
    }

    #[test]
    fn finds_the_pid_serving_a_socket() {
        let path = std::env::temp_dir().join(format!("abpeer-{}.sock", std::process::id()));
        let _listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        let client = std::os::unix::net::UnixStream::connect(&path).unwrap();
        assert_eq!(peer_pid(&client), Some(std::process::id() as i32));
        let _ = std::fs::remove_file(path);
    }
}
