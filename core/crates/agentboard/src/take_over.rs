//! `agentboard core --take-over`: replaces the core running on the socket (the Mac app's Swift
//! one) with this one without ending its programs, restarts a Rust one in place (see
//! restart.rs), or starts one when none runs. The same flow
//! as `AgentBoardCore --take-over`: from a terminal it starts the core again detached and says
//! how that went (exit 0, or 1 when it couldn't take over); the detached one reports through
//! `AGENTBOARD_CORE_READY_FD` once it serves: byte 1 started fresh, 2 took over (0 or end of
//! file: failed). What it receives is turned into a `Manifest` and resumed as a core exec'd in
//! place resumes (`AGENTBOARD_RESUME`), so the rest of `serve` doesn't know the difference.

use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::process::CommandExt;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use runtime::core_handoff::RESUME_VARIABLE;
use runtime::{core_takeover, data_folder};

const DETACHED: &str = "AGENTBOARD_CORE_DETACHED";
const READY_FD: &str = "AGENTBOARD_CORE_READY_FD";
/// How long the old core may take to send its manifest: it first lets the tool calls it is answering finish.
const MANIFEST_WAIT: Duration = Duration::from_secs(15);

static TOOK_OVER: AtomicBool = AtomicBool::new(false);

/// Called by `core --take-over` with the socket to serve. Returns when this process is the
/// detached core and is ready to `serve`: either nothing runs on the socket, or what ran has
/// handed over and `AGENTBOARD_RESUME` says where. Exits otherwise.
pub fn prepare(socket_path: &str, log: impl Fn(&str)) {
    if std::env::var(DETACHED).as_deref() != Ok("1") {
        // A Rust core hands nothing over: it execs itself in place, so one command replaces either.
        if crate::restart::runs_swift(socket_path) == Some(false) {
            match crate::restart::restart(socket_path) {
                Ok(()) => println!("The core restarted in place; every agent kept running."),
                Err(message) => {
                    eprintln!("{message}");
                    std::process::exit(1);
                }
            }
            std::process::exit(0);
        }
        detach();
    }
    let lock = std::fs::OpenOptions::new().create(true).truncate(false).write(true).mode(0o600).open(format!("{socket_path}.lock"));
    // SAFETY: flock only takes a descriptor, open for as long as `lock` lives; it is let go of at the end of this block.
    if lock.as_ref().is_ok_and(|lock| unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0) {
        return;
    }
    drop(lock);
    let taken = match core_takeover::take_over(socket_path, MANIFEST_WAIT) {
        Ok(taken) => taken,
        Err(message) => {
            log(&format!("taking over: {message}"));
            log("the running core didn't hand over");
            std::process::exit(1);
        }
    };
    log(&format!("took over {} sessions from core[{}]", taken.manifest.sessions.len(), taken.process_id));
    let mut manifest = taken.manifest;
    // The old tool server's listener is first: the agents' calls waiting in its backlog are
    // answered here. The connections and event streams after it can't be carried (the Swift
    // core's half-read requests are in its memory): closed, so a call in flight fails and the
    // agent's client retries, and a stream reconnects.
    let mut descriptors = taken.service_descriptors.into_iter();
    manifest.service_descriptors = descriptors.next().into_iter().collect();
    // SAFETY: the old core handed these over to be owned here; nothing else holds them.
    let dropped = descriptors.map(|fd| unsafe { libc::close(fd) }).count();
    if dropped > 0 {
        log(&format!("closed {dropped} tool connections of the old core: calls in flight fail and are retried by their agents"));
    }
    manifest.service = match taken.service.as_deref().map(orchestration::state_from_swift) {
        Some(Ok(state)) => state,
        Some(Err(message)) => {
            log(&format!("taking over: {message}; carrying on without its state"));
            serde_json::Value::Null
        }
        None => serde_json::Value::Null,
    };
    let path = data_folder::url().join("handoff.json");
    if let Err(error) = serde_json::to_vec(&manifest).map_err(std::io::Error::other).and_then(|json| std::fs::write(&path, json)) {
        // What the old core handed over would end with this process: nothing to do but say so.
        log(&format!("couldn't write {}: {error}", path.display()));
        std::process::exit(1);
    }
    std::env::set_var(RESUME_VARIABLE, &path);
    TOOK_OVER.store(true, Ordering::Relaxed);
}

/// Tells the process that started this one it serves (see the module's note); does nothing
/// when nobody asked.
pub fn ready() {
    let Some(fd) = std::env::var(READY_FD).ok().and_then(|fd| fd.parse::<i32>().ok()) else { return };
    let byte = if TOOK_OVER.load(Ordering::Relaxed) { 2u8 } else { 1 };
    // SAFETY: one byte from a live buffer into a descriptor the starter gave this process for it, closed once.
    unsafe {
        libc::write(fd, (&byte as *const u8).cast(), 1);
        libc::close(fd);
    }
}

/// Starts this executable again with the same arguments in a session of its own, logging to
/// `core.log`, and waits for it to say how it went.
fn detach() -> ! {
    let folder = data_folder::url();
    let _ = std::fs::create_dir_all(&folder);
    let log_path = folder.join("core.log");
    let Ok(log) = std::fs::OpenOptions::new().create(true).append(true).mode(0o600).open(&log_path) else {
        eprintln!("Couldn't open {}.", log_path.display());
        std::process::exit(1);
    };
    let mut pipe = [0; 2];
    // SAFETY: pipe fills two descriptors, owned from here; both are close-on-exec so only the dup2 below reaches the child.
    unsafe {
        if libc::pipe(pipe.as_mut_ptr()) != 0 {
            std::process::exit(1);
        }
        pipe.iter().for_each(|&fd| _ = libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC));
    }
    let writer = pipe[1];
    let mut command = std::process::Command::new(std::env::current_exe().unwrap_or_default());
    command.args(std::env::args_os().skip(1)).env(DETACHED, "1").env(READY_FD, "3").stdin(std::process::Stdio::null()).stdout(log.try_clone().unwrap()).stderr(log);
    // SAFETY: only async-signal-safe calls between fork and exec.
    unsafe {
        command.pre_exec(move || {
            libc::setsid();
            if libc::dup2(writer, 3) < 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let child = command.spawn();
    // SAFETY: closes the write end this process no longer needs.
    unsafe { libc::close(writer) };
    let Ok(child) = child else {
        eprintln!("Couldn't start the new core.");
        std::process::exit(1);
    };
    let mut byte = 0u8;
    // SAFETY: reads one byte into a live buffer; end of file (the child ended) reads none.
    let got = unsafe { libc::read(pipe[0], (&mut byte as *mut u8).cast(), 1) };
    if got != 1 || byte == 0 {
        eprintln!("The new core couldn't take over; see {}.", log_path.display());
        std::process::exit(1);
    }
    if byte == 2 {
        println!("The new core (pid {}) took over; every agent kept running.", child.id());
    } else {
        println!("No core was running; started one (pid {}).", child.id());
    }
    std::process::exit(0)
}
