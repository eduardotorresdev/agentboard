//! `agentboard core`: runs the agents' programs on behalf of the board, and keeps the cards, the
//! lines between them and the agents' tools, so all of it survives the board quitting. Serves
//! boards on its socket until told to exit or idle. Logs to stderr, which whoever launches it
//! points at `core.log`. `--socket-path` prints where the core serves.

use std::os::fd::AsRawFd;
use std::os::unix::process::CommandExt;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::Path;

use orchestration::{Options, Orchestrator};
use runtime::core_handoff::{Manifest, RESUME_VARIABLE};
use crate::take_over;
use runtime::{core_protocol, data_folder, CoreServer};

pub const USAGE: &str = "usage: agentboard <command>
  login        sign this machine in to your account, as a host
  logout       sign it out and forget it
  setup        install what agents need here (git, Node, Docker, Chromium, the agent CLIs)
  service      run the host in the background from now on (service remove: stop doing so)
  status       who is signed in, and whether the host is up
  vault pull   apply the account's vault (skills, MCP servers, GitHub login) to this home
  vault status which vault version is applied, and whether its key is here
  boards       the computers this host trusts, and the ones waiting to be
  trust <fingerprint or key>    let that computer use this host
  untrust <fingerprint or key>  stop letting it
  host         run the host here, in the foreground
  relay [--core <socket>]       serve boards for a core already running here (the Mac app's)
  core [--socket <path>] [--socket-path]
  core --restart [--socket <path>]  exec the running core's binary in place, its programs kept (no service manager)
  core --take-over [--socket <path>]  replace the Swift core running there, its programs kept
  network status                every project's network on this host, and where it is
  network profile add <id> --name <name> --server <server> --protocol <protocol> [--user <user>] [--auth password|totp|cookie]
                                save a VPN profile; the secret is read from stdin
  network profile remove <id>   forget a VPN profile and its secret
  network project <origin or folder> host|isolated|vpn:<profile id>  the network a project's git and agents run in
  update       install the latest release and restart the host in place (its programs keep running)
  data-folder  print where the host keeps its data
  version      the release installed here (also --version, -V)";

/// The time as ISO 8601 with milliseconds, in UTC.
fn timestamp() -> String {
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default();
    let seconds = now.as_secs() as libc::time_t;
    // SAFETY: gmtime_r writes only into `time`, which is plain data.
    let time = unsafe {
        let mut time: libc::tm = std::mem::zeroed();
        libc::gmtime_r(&seconds, &mut time);
        time
    };
    format!("{:04}-{:02}-{:02}T{:02}:{:02}:{:02}.{:03}Z", time.tm_year + 1900, time.tm_mon + 1, time.tm_mday, time.tm_hour, time.tm_min, time.tm_sec, now.subsec_millis())
}

fn log(message: &str) {
    eprintln!("{} core[{}] {message}", timestamp(), std::process::id());
}

/// `agentboard host`: the core as a host's service. It also keeps the line to the account
/// server, and never exits for being idle: boards come and go over the relay.
pub fn host() {
    block_restart_signal();
    runtime::isolate_programs();
    let socket_path = core_protocol::socket_path();
    host::pull_vault_at_start();
    std::thread::spawn({
        let socket_path = socket_path.clone();
        move || host::serve_relay(Path::new(&socket_path))
    });
    serve(socket_path, 1e9);
}

/// `agentboard relay`: what `host` adds to a core, for a core this binary didn't start (the Mac
/// app's Swift one, on its default socket unless `--core` says otherwise).
pub fn relay(arguments: &[String]) {
    let core = match arguments {
        [] => core_protocol::socket_path(),
        [flag, path] if flag == "--core" => path.clone(),
        _ => {
            eprintln!("{USAGE}");
            std::process::exit(2);
        }
    };
    // The host's files in a folder of their own: the app keeps its own token, board key and
    // vault key beside its core's, and a host's `vault.key` or `boards.json` must not meet them.
    std::env::set_var("AGENTBOARD_HOME", data_folder::url().join("host"));
    if let Err(message) = host::sign_in_as_host() {
        eprintln!("{message}");
        std::process::exit(1);
    }
    host::serve_relay(Path::new(&core));
}

pub fn run(arguments: &[String]) {
    if let Some(path) = crate::restart::parse(arguments) {
        match crate::restart::restart(&path) {
            Ok(()) => println!("the core on {path} restarted in place"),
            Err(message) => {
                eprintln!("{message}");
                std::process::exit(1);
            }
        }
        return;
    }
    let taking_over = arguments.iter().any(|argument| argument == "--take-over");
    let arguments: Vec<String> = arguments.iter().filter(|argument| *argument != "--take-over").cloned().collect();
    let socket_path = match arguments.as_slice() {
        [] => core_protocol::socket_path(),
        [flag] if flag == "--socket-path" => {
            println!("{}", core_protocol::socket_path());
            return;
        }
        [flag, path] if flag == "--socket" => {
            // A core on a socket of its own is another instance: it never shares the default
            // one's cards, key and tool port.
            if *path != core_protocol::socket_path() && std::env::var_os("AGENTBOARD_HOME").is_none_or(|home| home.is_empty()) {
                std::env::set_var("AGENTBOARD_HOME", format!("{path}.data"));
            }
            path.clone()
        }
        _ => {
            eprintln!("{USAGE}");
            std::process::exit(2);
        }
    };
    if taking_over {
        take_over::prepare(&socket_path, log);
    }
    block_restart_signal();
    serve(socket_path, 60.0);
}

/// SIGUSR2 asks the core to exec its binary again, a newer build when one was put in its place.
/// Blocked in every thread (call this before any starts) and taken by one that waits for it.
fn block_restart_signal() {
    // SAFETY: builds a signal set and blocks it in this thread, which every later one inherits.
    unsafe {
        let mut signals: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut signals);
        libc::sigaddset(&mut signals, libc::SIGUSR2);
        libc::pthread_sigmask(libc::SIG_BLOCK, &signals, std::ptr::null_mut());
    }
}

/// `agentboard update`: installs the latest release over this binary and has the running host
/// exec it (SIGUSR2 to the service's main process).
pub fn update() -> Result<(), String> {
    // shortcut: on a Mac the app replaces the bundle and calls `core --restart`; there is no host service to update.
    if cfg!(target_os = "macos") {
        return Err("on a Mac the app updates itself and restarts its core in place".into());
    }
    let was = orchestration::update::installed();
    let version = orchestration::update::install_latest()?;
    println!("installed {version} (was {})", was.as_deref().unwrap_or("unknown"));
    let status = std::process::Command::new("systemctl").args(["--user", "kill", "--kill-whom=main", "--signal=SIGUSR2", "agentboard.service"]).status();
    match status {
        Ok(status) if status.success() => Ok(println!("the host restarts in place once open tool calls finish (at most 30 s)")),
        _ => Err("couldn't reach the host service: it runs the new version once restarted".into()),
    }
}

fn serve(socket_path: String, idle_timeout: f64) {
    if let Some(folder) = Path::new(&socket_path).parent() {
        let _ = std::fs::DirBuilder::new().recursive(true).mode(0o700).create(folder);
    }
    // A board's tunnel to a runner's localhost reaches a project network's own loopback when the host's has nothing there.
    let _ = host::LOOPBACK_FALLBACK.set(|port| orchestration::project_network::shared().dial_loopback(port));
    let mut server = CoreServer::<Orchestrator>::new(socket_path.as_str(), idle_timeout);
    server.on_log = Box::new(log);
    let started = match std::env::var(RESUME_VARIABLE) {
        // Exec'd by the core before this one (see `CoreServer::exec`): its lock, socket and programs are ours.
        Ok(path) => {
            let manifest = Manifest::read(&path).unwrap_or_else(|message| {
                log(&format!("can't resume: {message}"));
                // The binary before the update can: its programs are never left unwatched.
                // shortcut: inside a Mac app bundle nothing writes agentboard.prev, so there is no fallback there.
                let executable = std::env::current_exe().unwrap_or_default();
                let previous = executable.with_file_name("agentboard.prev");
                if executable.file_name() != previous.file_name() && previous.exists() {
                    let error = std::process::Command::new(&previous).args(std::env::args_os().skip(1)).exec();
                    log(&format!("couldn't exec {}: {error}", previous.display()));
                }
                std::process::exit(1)
            });
            std::env::remove_var(RESUME_VARIABLE);
            let _ = std::fs::remove_file(&path);
            log(&format!("resumed {} programs", manifest.sessions.len()));
            server.resume(manifest)
        }
        Err(_) => {
            // One core per socket: a second one (two boards launching at once) leaves quietly instead
            // of taking the socket file from the first. The lock is held until the process ends.
            let lock = std::fs::OpenOptions::new().create(true).truncate(false).write(true).mode(0o600).open(format!("{socket_path}.lock"));
            // SAFETY: flock only takes a descriptor, open for as long as `lock` lives.
            if !lock.as_ref().is_ok_and(|lock| unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0) {
                log(&format!("another core already serves {socket_path}"));
                return;
            }
            server.lock = lock.ok().map(Into::into);
            server.start()
        }
    };
    if let Err(error) = started {
        log(&format!("could not listen on {socket_path}: {error}"));
        std::process::exit(1);
    }
    let handle = server.handle();
    std::thread::spawn(move || loop {
        let mut signals: libc::sigset_t = unsafe { std::mem::zeroed() };
        let mut signal = 0;
        // SAFETY: sigwait fills `signal` from a set built just here.
        if unsafe { libc::sigemptyset(&mut signals) == 0 && libc::sigaddset(&mut signals, libc::SIGUSR2) == 0 && libc::sigwait(&signals, &mut signal) == 0 } {
            handle.post(|orchestrator, _| orchestrator.restart(std::time::Duration::from_secs(30), None));
        }
    });
    // What a board runs about a project runs in that project's sandbox (see `sandbox.rs`).
    server.run_sandbox = Some(std::sync::Arc::new(|about, executable, arguments, directory| {
        orchestration::wrap_command(about, executable, arguments, directory, &data_folder::url())
    }));
    let orchestrator = Orchestrator::new(server.handle(), Options::new(data_folder::url()));
    log(&format!("listening on {socket_path}"));
    take_over::ready();
    server.run(orchestrator);
    // `run` only returns when the core leaves for good (a restart in place execs instead, keeping
    // the project networks' namespaces for the next one).
    if data_folder::url().join("networks.db").exists() {
        orchestration::project_network::shared().shutdown();
    }
    log("exiting");
    let _ = std::fs::remove_file(&socket_path);
}
