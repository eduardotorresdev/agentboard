//! A project's own network on a Linux host (docs/project-network.md): a user and network
//! namespace per project that asks for one, `pasta` for its way out, and for `vpn` an
//! `openconnect` tunnel that is its only default route. Git, agents, runners and terminals of
//! the project run in it; the core, the host's other projects and Tailscale keep the host's.
//!
//! The types here are the shared API (serde names are the wire); the engine is in the files
//! of `project_network/`: `store` (SQLite and secrets), `files` (hosts, resolv.conf, /proc
//! parsing), `script` (openconnect's `--script`), `tunnel` (kill switch, openconnect, its
//! supervisor) and `system` (programs and processes).

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// How a project reaches the network. Replicated from the board with every intent about it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProjectNetwork {
    /// `host` (the host's network, the default), `isolated` (its own, plain way out) or `vpn`.
    pub mode: NetworkMode,
    /// For `vpn`: the profile's id.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profile: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum NetworkMode {
    Host,
    Isolated,
    Vpn,
}

/// A VPN profile, without its secret: what a board sends and the host keeps in its database.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VpnProfile {
    pub id: String,
    pub name: String,
    /// The VPN server, as `openconnect` takes it (`vpn.example.com`, `https://vpn.example.com/group`).
    pub server: String,
    /// `openconnect --protocol`: `anyconnect`, `gp`, `pulse`, `nc`, `fortinet`, `array`, `f5`;
    /// or `openvpn`, run with `openvpn` and the profile's imported `.ovpn` (`VpnSecret::config`).
    pub protocol: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
    /// `password` (password on stdin), `totp` (password plus a TOTP seed openconnect turns into
    /// codes itself) or `cookie` (a session cookie on stdin, from a sign-in made elsewhere).
    pub auth: VpnAuth,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum VpnAuth {
    Password,
    Totp,
    Cookie,
}

/// A profile's secret. Never in a database: a 0600 file in the data folder, outside every sandbox.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct VpnSecret {
    /// The password, or the cookie for `cookie`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secret: Option<String>,
    /// For `totp`: the base32 seed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub totp: Option<String>,
    /// For protocol `openvpn`: the imported `.ovpn` file's text (it may hold keys, so it is a secret).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config: Option<String>,
}

/// Where a project's network is: `down`, `connecting`, `needs_auth`, `up` or `failed`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NetworkState {
    Down,
    Connecting,
    NeedsAuth,
    Up,
    Failed,
}

impl NetworkState {
    /// The name in `state.json` and on the wire.
    pub fn as_str(self) -> &'static str {
        match self {
            NetworkState::Down => "down",
            NetworkState::Connecting => "connecting",
            NetworkState::NeedsAuth => "needs_auth",
            NetworkState::Up => "up",
            NetworkState::Failed => "failed",
        }
    }
}

/// One project's network on this host, for `network.status`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NetworkStatus {
    /// The project's key: its origin, normalized (`intents::normalized`), or its folder when it has none.
    pub project: String,
    pub mode: NetworkMode,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profile: Option<String>,
    pub state: NetworkState,
    /// Unix seconds since the state began.
    pub since: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}


mod files;
mod script;
mod store;
mod system;
mod tunnel;

use std::collections::HashMap;
use std::io::Read as _;
use std::os::unix::net::UnixStream;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};

use sha2::{Digest, Sha256};

use store::Store;
use system::{find_tool, is_holder, is_named, now, read_pid, terminate, tool_or_name};

/// How long `agentboard network-wait` keeps waiting for the project's VPN.
const WAIT_PATIENCE: Duration = Duration::from_secs(120);

/// The variable that tells a program of a namespace (and `openconnect`'s script) its folder; the
/// holder carries it too, which is how a core finds its own holders again after a restart.
const FOLDER_VARIABLE: &str = "AGENTBOARD_NETWORK_FOLDER";

/// A running namespace: the holder process every program of the project joins.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Namespace {
    /// The holder's pid (`nsenter -t <pid> -U -n`).
    pub holder: u32,
    /// The project's network folder in the data folder: `resolv.conf`, `hosts`, state.
    pub folder: PathBuf,
}

impl Namespace {
    /// The arguments that run a program in this namespace as the user (not the namespace's
    /// root): `nsenter ... -- bwrap --unshare-user --uid U --gid G ...`, ending in `--`, with
    /// the project's `resolv.conf` and `hosts` bound over `/etc`. Put the program after them.
    pub fn prefix(&self) -> Vec<String> {
        let mut list = self.enter();
        list.extend(self.user_arguments(&tool_or_name("bwrap")));
        list.extend(["--dev-bind", "/", "/", "--proc", "/proc"].map(String::from));
        list.extend(self.etc_binds());
        list.push("--".to_string());
        list
    }

    /// `enter`, then `<exe> network-wait <folder> --`: what a program of a `vpn` project starts
    /// with, so it doesn't run before the tunnel is up. `bwrap ...` follows.
    pub fn enter_when_up(&self, executable: &Path) -> Vec<String> {
        let mut list = self.enter();
        list.extend([executable.to_string_lossy().into_owned(), "network-wait".to_string(), self.folder.to_string_lossy().into_owned(), "--".to_string()]);
        list
    }

    /// The address that reaches the host's loopback from inside: pasta takes the namespace's
    /// IPv4 gateway there (`gateways.json`). None before pasta is attached.
    pub fn host_address(&self) -> Option<String> {
        let bytes = std::fs::read(self.folder.join("gateways.json")).ok()?;
        serde_json::from_slice::<tunnel::Gateways>(&bytes).ok()?.v4
    }

    /// `nsenter` into the namespace as its root (what the engine runs `ip` and `openconnect`
    /// with), ending in `--`.
    pub fn enter(&self) -> Vec<String> {
        [&tool_or_name("nsenter"), "-t", &self.holder.to_string(), "-U", "-n", "--preserve-credentials", "--"].map(String::from).to_vec()
    }

    /// `bwrap` as the real user again: the namespace's root is the user mapped to 0, and agents
    /// refuse to run as root. A sandbox's own arguments follow these.
    pub fn user_arguments(&self, bwrap: &str) -> Vec<String> {
        // SAFETY: getuid and getgid only read.
        let (uid, gid) = unsafe { (libc::getuid(), libc::getgid()) };
        vec![bwrap.to_string(), "--unshare-user".to_string(), "--uid".to_string(), uid.to_string(), "--gid".to_string(), gid.to_string()]
    }

    /// The binds of the project's DNS and hosts files over `/etc`. They come right after the
    /// root bind: later arguments hide the data folder they are read from.
    pub fn etc_binds(&self) -> Vec<String> {
        let file = |name: &str| self.folder.join(name).to_string_lossy().into_owned();
        ["--ro-bind", &file("resolv.conf"), "/etc/resolv.conf", "--ro-bind", &file("hosts"), "/etc/hosts"].map(String::from).to_vec()
    }

    /// Runs `command` (`ip ...`) in the namespace as its root.
    fn run(&self, command: &[String]) -> Result<String, String> {
        let enter = self.enter();
        let output = std::process::Command::new(&enter[0]).args(&enter[1..]).arg(tool_or_name(&command[0])).args(&command[1..]).output().map_err(|error| format!("couldn't run {}: {error}", command[0]))?;
        if output.status.success() {
            Ok(String::from_utf8_lossy(&output.stdout).into_owned())
        } else {
            Err(String::from_utf8_lossy(&output.stderr).trim().to_string())
        }
    }
}

/// Whether this machine can give projects networks of their own (Linux, `bwrap`, `nsenter`,
/// `pasta`, `ip`, a usable `/dev/net/tun`; `openconnect` for `vpn`), and if not, why.
pub fn available(mode: NetworkMode) -> Result<(), String> {
    if !cfg!(target_os = "linux") {
        return Err("Project networks need a Linux host.".to_string());
    }
    if mode == NetworkMode::Host {
        return Ok(());
    }
    // The tunnel's program depends on the profile's protocol: see `tunnel_available`.
    let needed = [("nsenter", "util-linux"), ("pasta", "passt"), ("ip", "iproute2"), ("bwrap", "bubblewrap")];
    let missing: Vec<String> = needed.iter().filter(|(program, _)| find_tool(program).is_none()).map(|(program, package)| format!("{program} ({package})")).collect();
    if !missing.is_empty() {
        return Err(format!("Project networks need {}, which {} installed on this host. Run `agentboard setup`.", missing.join(", "), if missing.len() == 1 { "isn't" } else { "aren't" }));
    }
    // pasta makes the namespace's `eth0` with it, and the VPN program its `tun0`.
    if let Err(error) = std::fs::OpenOptions::new().read(true).write(true).open("/dev/net/tun") {
        return Err(format!("Project networks need /dev/net/tun, which this user can't open ({error}). It must be readable and writable by everyone, or by this user."));
    }
    static NAMESPACES_WORK: AtomicU64 = AtomicU64::new(0);
    if NAMESPACES_WORK.load(Ordering::Relaxed) == 0 {
        let probe = std::process::Command::new(tool_or_name("bwrap")).args(HOLDER_ARGUMENTS).arg("true").output();
        match probe {
            Ok(output) if output.status.success() => NAMESPACES_WORK.store(1, Ordering::Relaxed),
            Ok(output) => return Err(format!("bwrap can't make the user namespaces project networks need ({}). On Ubuntu 24.04 this is AppArmor's restriction: run `sudo agentboard setup`, which installs the AppArmor profile that lets bwrap do it.", String::from_utf8_lossy(&output.stderr).trim())),
            Err(error) => return Err(format!("Couldn't run bwrap: {error}")),
        }
    }
    Ok(())
}

/// Whether the program that runs a profile with `protocol` is installed: `openvpn` for
/// `openvpn`, `openconnect` for the rest.
pub fn tunnel_available(protocol: &str) -> Result<(), String> {
    let (program, package) = if protocol == "openvpn" { ("openvpn", "openvpn") } else { ("openconnect", "openconnect") };
    if find_tool(program).is_some() {
        return Ok(());
    }
    Err(format!("This VPN profile needs {program} ({package}), which isn't installed on this host. Run `agentboard setup`."))
}

/// What `ensure` can tell from the entry now: `Ok` when the tunnel is up, an error when it
/// needs the user (`needs_auth`, `failed`) or when an attempt ended without reaching `up` and
/// the next one waits for its backoff (that attempt's error is the answer, not 90 more seconds
/// of waiting); `None` while an attempt is still being made.
fn answer(entry: &Entry) -> Option<Result<(), String>> {
    match entry.state {
        NetworkState::Up => Some(Ok(())),
        NetworkState::NeedsAuth | NetworkState::Failed => Some(Err(entry.error.clone().unwrap_or_else(|| "The project's VPN needs you to sign in.".to_string()))),
        NetworkState::Connecting if !entry.in_attempt && entry.error.is_some() => Some(Err(entry.error.clone().unwrap_or_default())),
        _ => None,
    }
}

/// What the core keeps in memory about a project's network.
struct Entry {
    /// Which life of the entry a supervisor thread belongs to (a stopped and restarted network gets a new one).
    epoch: u64,
    /// Bumped to make the supervisor drop its tunnel and start over.
    kick: u64,
    state: NetworkState,
    since: i64,
    error: Option<String>,
    supervising: bool,
    /// The pid of the VPN program (`openconnect` or `openvpn`) of the attempt running.
    openconnect: Option<u32>,
    /// Backoff and failure count: here and not in the supervisor's thread, so a supervisor
    /// started again can't make more attempts than the schedule allows.
    schedule: tunnel::Schedule,
    /// No attempt before this, whichever supervisor wants to make it (`None`: when it likes).
    next_attempt_at: Option<Instant>,
    /// An attempt is running (the VPN program started and hasn't ended).
    in_attempt: bool,
    /// Attempts ended so far.
    attempts: u64,
    /// Which profile and secret the last attempt used; a change is what lets a `needs_auth` or `failed` network try again.
    fingerprint: Option<String>,
    /// The network this entry was started for: a CLI in another process may change the row.
    network: Option<ProjectNetwork>,
}

/// Everything the threads share.
struct Shared {
    data_folder: PathBuf,
    store: Store,
    entries: Mutex<HashMap<String, Entry>>,
    changed: Condvar,
    /// Held while a namespace is made or taken down: one at a time.
    start: Mutex<()>,
    epochs: AtomicU64,
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

impl Shared {
    fn networks_folder(&self) -> PathBuf {
        self.data_folder.join("networks")
    }

    /// `<data folder>/networks/<short hash of the key>/`.
    fn folder(&self, key: &str) -> PathBuf {
        let digest = Sha256::digest(key.as_bytes());
        self.networks_folder().join(digest[..8].iter().map(|byte| format!("{byte:02x}")).collect::<String>())
    }

    /// The entry's kick count while `epoch` is still the entry's life.
    fn current(&self, key: &str, epoch: u64) -> Option<u64> {
        locked(&self.entries).get(key).filter(|entry| entry.epoch == epoch).map(|entry| entry.kick)
    }

    fn report(&self, key: &str, epoch: u64, state: NetworkState, error: Option<String>) {
        let mut current = false;
        if let Some(entry) = locked(&self.entries).get_mut(key).filter(|entry| entry.epoch == epoch) {
            if entry.state != state {
                entry.state = state;
                entry.since = now();
            }
            entry.error = error.clone();
            current = true;
        }
        if current {
            self.write_state(&self.folder(key), state, error);
        }
        self.changed.notify_all();
    }

    /// Leaves the project's state in `state.json` (`{"state", "error"?, "since"}`) for programs
    /// waiting on it and a core that restarts. Not rewritten when it already says so (the
    /// script's `up` keeps the address and DNS it wrote); not made for a folder that is gone.
    fn write_state(&self, folder: &Path, state: NetworkState, error: Option<String>) {
        if !folder.is_dir() {
            return;
        }
        let file = folder.join("state.json");
        let before = std::fs::read(&file).ok().and_then(|bytes| serde_json::from_slice::<script::ScriptState>(&bytes).ok());
        if before.is_some_and(|before| before.state == state.as_str() && before.error == error) {
            return;
        }
        let text = serde_json::to_string(&script::ScriptState { state: state.as_str().to_string(), error, since: now(), address: None, dns: Vec::new() }).unwrap_or_default();
        let _ = script::write_atomically(&file, &text);
    }

    fn set_openconnect(&self, key: &str, epoch: u64, pid: Option<u32>) {
        if let Some(entry) = locked(&self.entries).get_mut(key).filter(|entry| entry.epoch == epoch) {
            entry.openconnect = pid;
        }
    }

    fn finished(&self, key: &str, epoch: u64) {
        if let Some(entry) = locked(&self.entries).get_mut(key).filter(|entry| entry.epoch == epoch) {
            entry.supervising = false;
        }
        self.changed.notify_all();
    }

    /// Makes (or finds again) the holder of project `key`'s namespace, with `pasta` attached and
    /// its files written. Reuses a live holder, as after the core restarted in place.
    fn start_holder(&self, key: &str) -> Result<Namespace, String> {
        let _one_at_a_time = locked(&self.start);
        let row = self.store.row(key)?.ok_or("This project has no network recorded on this host.")?;
        let folder = self.folder(key);
        make_private_folder(&folder)?;
        let mut fresh = false;
        let holder = match read_pid(&folder.join("holder.pid")).filter(|&pid| is_holder(pid, &folder)) {
            Some(pid) => pid,
            None => {
                stop_leftovers(&folder);
                fresh = true;
                spawn_holder(&folder)?
            }
        };
        let namespace = Namespace { holder, folder: folder.clone() };
        let has_interface = std::fs::read_to_string(format!("/proc/{holder}/net/dev")).is_ok_and(|table| table.contains("eth0:"));
        if !has_interface {
            fresh = true;
            if let Err(error) = attach_pasta(&namespace) {
                terminate(holder);
                let _ = std::fs::remove_file(folder.join("holder.pid"));
                return Err(error);
            }
        }
        if fresh || !folder.join("hosts").exists() || !folder.join("resolv.conf").exists() {
            let resolv = if row.network.mode == NetworkMode::Vpn { files::WAITING_RESOLV } else { files::ISOLATED_RESOLV };
            script::write_atomically(&folder.join("resolv.conf"), resolv).map_err(|error| format!("Couldn't write the project's resolv.conf: {error}"))?;
            script::write_atomically(&folder.join("hosts"), &hosts_for_namespace()).map_err(|error| format!("Couldn't write the project's hosts file: {error}"))?;
        }
        Ok(namespace)
    }

    /// Ends the processes of `folder`'s namespace and forgets it.
    fn stop_folder(&self, folder: &Path) {
        let _one_at_a_time = locked(&self.start);
        stop_leftovers(folder);
        let _ = std::fs::remove_dir_all(folder);
    }

    /// Takes project `key`'s network down: its supervisor, tunnel, pasta and holder.
    fn stop(&self, key: &str) {
        locked(&self.entries).remove(key);
        self.changed.notify_all();
        self.stop_folder(&self.folder(key));
    }

    /// The profile of project `key` or its secret changed: start the tunnel over, at once and
    /// with a fresh schedule (the one case besides a new user action that lifts a backoff).
    fn restart(self: &Arc<Self>, key: &str) {
        let mut entries = locked(&self.entries);
        let Some(entry) = entries.get_mut(key) else { return };
        entry.schedule = tunnel::Schedule::default();
        entry.next_attempt_at = None;
        entry.kick += 1;
        if let Some(pid) = entry.openconnect {
            // Only asks: the supervisor sees the kick and waits for it to end.
            // SAFETY: kill only signals.
            unsafe { libc::kill(pid as i32, libc::SIGTERM) };
        }
        if !entry.supervising {
            self.spawn_supervisor(key, entry);
        }
    }

    fn spawn_supervisor(self: &Arc<Self>, key: &str, entry: &mut Entry) {
        entry.supervising = true;
        entry.state = NetworkState::Connecting;
        entry.since = now();
        entry.error = None;
        // Written now, not by the thread: a program that waits mustn't read the last life's `up`.
        self.write_state(&self.folder(key), NetworkState::Connecting, None);
        let (shared, key, epoch) = (self.clone(), key.to_string(), entry.epoch);
        std::thread::spawn(move || tunnel::supervise(shared, key, epoch));
    }

    /// What the project's VPN signs in with: its profile and secret, as one string to compare.
    fn fingerprint(&self, key: &str) -> Option<String> {
        let id = self.store.row(key).ok()??.network.profile?;
        let profile = self.store.profile(&id).ok()??;
        let secret = self.store.secret(&id).ok()?;
        Some(format!("{}\u{0}{}", serde_json::to_string(&profile).ok()?, serde_json::to_string(&secret).ok()?))
    }

    /// An attempt starts: `connecting`, no error, and the next one not before the backoff.
    fn begin_attempt(&self, key: &str, epoch: u64) {
        let fingerprint = self.fingerprint(key);
        let mut current = false;
        if let Some(entry) = locked(&self.entries).get_mut(key).filter(|entry| entry.epoch == epoch) {
            if entry.state != NetworkState::Connecting {
                entry.state = NetworkState::Connecting;
                entry.since = now();
            }
            entry.error = None;
            entry.in_attempt = true;
            entry.fingerprint = fingerprint;
            entry.next_attempt_at = Some(Instant::now() + entry.schedule.backoff);
            current = true;
        }
        if current {
            self.write_state(&self.folder(key), NetworkState::Connecting, None);
        }
        self.changed.notify_all();
    }

    /// An attempt that went nowhere ended with `reason`: what the schedule says to do next
    /// (the error stays on the entry, `connecting`, for `ensure` to return).
    fn failed_attempt(&self, key: &str, epoch: u64, was_up: bool, uptime: Duration, reason: String) -> Option<tunnel::Next> {
        let mut entries = locked(&self.entries);
        let entry = entries.get_mut(key).filter(|entry| entry.epoch == epoch)?;
        entry.in_attempt = false;
        entry.attempts += 1;
        entry.error = Some(reason.clone());
        let next = entry.schedule.after_drop(was_up, uptime);
        match next {
            tunnel::Next::Wait(wait) => entry.next_attempt_at = Some(Instant::now() + wait),
            tunnel::Next::GiveUp => {
                entry.next_attempt_at = Some(Instant::now() + tunnel::LAST_BACKOFF);
                entry.state = NetworkState::Failed;
                entry.since = now();
                entry.supervising = false;
            }
        }
        drop(entries);
        if next == tunnel::Next::GiveUp {
            self.write_state(&self.folder(key), NetworkState::Failed, Some(reason));
        }
        self.changed.notify_all();
        Some(next)
    }

    /// Nothing the schedule can fix (no profile, no tool): `failed` with `reason`, until the
    /// profile changes or a user action asks again (not before the quiet minute is over).
    fn give_up(&self, key: &str, epoch: u64, reason: String) {
        if let Some(entry) = locked(&self.entries).get_mut(key).filter(|entry| entry.epoch == epoch) {
            entry.in_attempt = false;
            entry.attempts += 1;
            entry.error = Some(reason.clone());
            entry.state = NetworkState::Failed;
            entry.since = now();
            entry.supervising = false;
            entry.next_attempt_at = Some(Instant::now() + tunnel::LAST_BACKOFF);
        }
        self.write_state(&self.folder(key), NetworkState::Failed, Some(reason));
        self.changed.notify_all();
    }

    /// An attempt ended without a verdict on the schedule (cancelled by a kick).
    fn ended_attempt(&self, key: &str, epoch: u64) {
        if let Some(entry) = locked(&self.entries).get_mut(key).filter(|entry| entry.epoch == epoch) {
            entry.in_attempt = false;
            entry.attempts += 1;
        }
        self.changed.notify_all();
    }

    /// The kick count and when the next attempt may be made, while `epoch` is the entry's life.
    fn turn(&self, key: &str, epoch: u64) -> Option<(u64, Option<Instant>)> {
        locked(&self.entries).get(key).filter(|entry| entry.epoch == epoch).map(|entry| (entry.kick, entry.next_attempt_at))
    }

    fn new_entry(&self, state: NetworkState) -> Entry {
        Entry { epoch: self.epochs.fetch_add(1, Ordering::Relaxed), kick: 0, state, since: now(), error: None, supervising: false, openconnect: None, schedule: tunnel::Schedule::default(), next_attempt_at: None, in_attempt: false, attempts: 0, fingerprint: None, network: None }
    }

    /// Records a failure the user should read, for `network.status`.
    fn fail(&self, key: &str, error: &str) {
        let mut entries = locked(&self.entries);
        let entry = entries.entry(key.to_string()).or_insert_with(|| self.new_entry(NetworkState::Failed));
        if entry.state != NetworkState::Failed {
            entry.state = NetworkState::Failed;
            entry.since = now();
        }
        entry.error = Some(error.to_string());
        drop(entries);
        self.write_state(&self.folder(key), NetworkState::Failed, Some(error.to_string()));
        self.changed.notify_all();
    }
}

fn make_private_folder(folder: &Path) -> Result<(), String> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(folder).map_err(|error| format!("Couldn't create {}: {error}", folder.display()))?;
    let _ = std::fs::set_permissions(folder, std::fs::Permissions::from_mode(0o700));
    Ok(())
}

/// Ends whatever of the namespace in `folder` still runs: what is inside it (programs and
/// servers a project left, which would keep the namespace alive), `openconnect`, `pasta`, the
/// holder, each only when the pid in its file is still that program.
fn stop_leftovers(folder: &Path) {
    if let Some(holder) = read_pid(&folder.join("holder.pid")).filter(|&pid| is_holder(pid, folder)) {
        system::terminate_all(&system::namespace_members(holder));
    }
    for (file, name) in [("openconnect.pid", "openconnect"), ("openvpn.pid", "openvpn")] {
        if let Some(pid) = read_pid(&folder.join(file)).filter(|&pid| is_named(pid, name) && system::has_environment(pid, FOLDER_VARIABLE, &folder.to_string_lossy())) {
            terminate(pid);
        }
    }
    if let Some(pid) = read_pid(&folder.join("pasta.pid")).filter(|&pid| is_named(pid, "pasta")) {
        terminate(pid);
    }
    if let Some(pid) = read_pid(&folder.join("holder.pid")).filter(|&pid| is_holder(pid, folder)) {
        terminate(pid);
    }
    for name in ["openconnect.pid", "openvpn.pid", "pasta.pid", "holder.pid"] {
        let _ = std::fs::remove_file(folder.join(name));
    }
}

/// How the holder is made: a user namespace where the user is root, and a network namespace.
/// Through `bwrap`, not `unshare`: Ubuntu 24.04 lets only programs AppArmor allows make user
/// namespaces, and `agentboard setup` already allows `bwrap` for the worktree sandbox.
const HOLDER_ARGUMENTS: [&str; 10] = ["--unshare-user", "--uid", "0", "--gid", "0", "--unshare-net", "--dev-bind", "/", "/", "--"];

/// `bwrap ... sleep infinity`, in a session of its own so it outlives the thread, and the core,
/// that started it. The holder is bwrap's child `sleep`, the process in the namespaces.
fn spawn_holder(folder: &Path) -> Result<u32, String> {
    use std::os::unix::process::CommandExt;
    let mut command = std::process::Command::new(tool_or_name("bwrap"));
    command.args(HOLDER_ARGUMENTS).args(["sleep", "infinity"]).env(FOLDER_VARIABLE, folder).stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::piped());
    // SAFETY: setsid is async-signal-safe and touches nothing of ours.
    unsafe {
        command.pre_exec(|| {
            libc::setsid();
            Ok(())
        })
    };
    let mut child = command.spawn().map_err(|error| format!("Couldn't start bwrap: {error}"))?;
    let launcher = child.id();
    let ours = system::namespace_id("self", "net");
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let holder = system::children_of(launcher).into_iter().chain([launcher]).find(|&pid| is_holder(pid, folder) && system::namespace_id(&pid.to_string(), "net") != ours);
        if let Some(pid) = holder {
            std::fs::write(folder.join("holder.pid"), pid.to_string()).map_err(|error| format!("Couldn't record the namespace's holder: {error}"))?;
            // bwrap is this core's child and ends with the holder: reaped here, never a zombie.
            let _ = std::thread::Builder::new().name("agentboard.network-holder".into()).spawn(move || drop(child.wait()));
            return Ok(pid);
        }
        if let Ok(Some(status)) = child.try_wait() {
            let mut message = String::new();
            if let Some(mut stderr) = child.stderr.take() {
                let _ = stderr.read_to_string(&mut message);
            }
            return Err(format!("Couldn't make the project's network namespace ({status}): {}", message.trim()));
        }
        if Instant::now() > deadline {
            terminate(launcher);
            return Err("Couldn't make the project's network namespace: bwrap took too long.".to_string());
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// `pasta` gives the namespace `eth0` with NAT to the host's network (and nothing listening on
/// the host's ports). It forks into the background once it is ready.
fn attach_pasta(namespace: &Namespace) -> Result<(), String> {
    let log = namespace.folder.join("pasta.log");
    let stderr = std::fs::File::create(&log).map(std::process::Stdio::from).unwrap_or_else(|_| std::process::Stdio::null());
    let status = std::process::Command::new(tool_or_name("pasta"))
        .args(["--config-net", "--quiet", "-I", "eth0", "-P"])
        .arg(namespace.folder.join("pasta.pid"))
        .args(["-t", "none", "-u", "none", "-T", "none", "-U", "none", "--dns-forward", "169.254.0.53"])
        .arg(namespace.holder.to_string())
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(stderr)
        .status()
        .map_err(|error| format!("Couldn't run pasta: {error}"))?;
    if !status.success() {
        let message = std::fs::read_to_string(&log).unwrap_or_default();
        return Err(format!("Couldn't give the project's network a way out (pasta {status}): {}", message.trim()));
    }
    // The way out as pasta set it, kept for the VPN's routes once the default is gone.
    let gateway = |family: &str| namespace.run(&["ip", "-j", family, "route", "show", "default"].map(String::from)).ok().and_then(|json| tunnel::default_gateway(&json));
    let gateways = tunnel::Gateways { v4: gateway("-4"), v6: gateway("-6") };
    let _ = script::write_atomically(&namespace.folder.join("gateways.json"), &serde_json::to_string(&gateways).unwrap_or_default());
    Ok(())
}

/// `tailscale status --json`, if Tailscale is here and answers soon.
fn tailscale_status() -> Option<String> {
    let mut child = std::process::Command::new(find_tool("tailscale")?).args(["status", "--json"]).stdin(std::process::Stdio::null()).stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::null()).spawn().ok()?;
    let mut stdout = child.stdout.take()?;
    let reader = std::thread::spawn(move || {
        let mut text = String::new();
        let _ = stdout.read_to_string(&mut text);
        text
    });
    let deadline = Instant::now() + Duration::from_secs(3);
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return status.success().then(|| reader.join().unwrap_or_default()),
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(20)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
}

/// The host's `/etc/hosts` with the tailnet's machines, which the namespace has no resolver for.
fn hosts_for_namespace() -> String {
    let host = std::fs::read_to_string("/etc/hosts").unwrap_or_else(|_| "127.0.0.1 localhost\n::1 localhost\n".to_string());
    let peers = tailscale_status().map(|json| files::tailscale_peers(&json)).unwrap_or_default();
    files::hosts_text(&host, &peers)
}

/// Whether `folder` (a worktree, a clone or something inside either) belongs to the project
/// whose clone is `repository`: inside it, or inside its `<name>-worktrees` sibling.
fn belongs_to(folder: &Path, repository: &Path) -> bool {
    if folder.starts_with(repository) {
        return true;
    }
    repository.file_name().is_some_and(|name| folder.starts_with(repository.with_file_name(format!("{}-worktrees", name.to_string_lossy()))))
}

/// The clone a linked worktree's `.git` file points at (`gitdir: <clone>/.git/worktrees/<n>`).
fn clone_of_worktree(folder: &Path) -> Option<PathBuf> {
    let text = std::fs::read_to_string(folder.join(".git")).ok()?;
    let git_dir = PathBuf::from(text.strip_prefix("gitdir:")?.trim());
    let common = git_dir.parent().filter(|parent| parent.ends_with(".git/worktrees") || parent.file_name().is_some_and(|name| name == "worktrees"))?.parent()?;
    common.parent().map(Path::to_path_buf)
}

/// The host's project networks: profiles, which project uses which, and the namespaces running.
/// One per core; every method is safe from any thread.
pub struct Networks {
    data_folder: PathBuf,
    shared: Arc<Shared>,
}

/// The core's one `Networks`, over `runtime::data_folder::url()`.
pub fn shared() -> &'static Networks {
    static SHARED: OnceLock<Networks> = OnceLock::new();
    SHARED.get_or_init(|| Networks::new(&runtime::data_folder::url()))
}

impl Networks {
    pub fn new(data_folder: &Path) -> Networks {
        let shared = Shared {
            data_folder: data_folder.to_path_buf(),
            store: Store::new(data_folder),
            entries: Mutex::new(HashMap::new()),
            changed: Condvar::new(),
            start: Mutex::new(()),
            epochs: AtomicU64::new(1),
        };
        Networks { data_folder: data_folder.to_path_buf(), shared: Arc::new(shared) }
    }

    /// Keeps `profile` (and its secret when given; `None` keeps the one already here) and
    /// restarts the tunnels that use it.
    pub fn set_profile(&self, profile: VpnProfile, secret: Option<VpnSecret>) -> Result<(), String> {
        store::validate_profile(&profile)?;
        // The Mac app sends the profile on every connect: the same profile and secret change
        // nothing, so they don't restart the tunnel (which would sign in again).
        let profile_changed = self.shared.store.profile(&profile.id)?.as_ref() != Some(&profile);
        let secret_changed = match &secret {
            Some(secret) => self.shared.store.secret(&profile.id)?.as_ref() != Some(secret),
            None => false,
        };
        if !profile_changed && !secret_changed {
            return Ok(());
        }
        if let Some(secret) = &secret {
            self.shared.store.put_secret(&profile.id, secret)?;
        }
        self.shared.store.put_profile(&profile)?;
        for row in self.shared.store.rows()?.into_iter().filter(|row| row.network.profile.as_deref() == Some(profile.id.as_str())) {
            self.shared.restart(&row.key);
        }
        Ok(())
    }

    /// Forgets a profile and its secret; projects on it go `down`.
    pub fn remove_profile(&self, id: &str) -> Result<(), String> {
        if !store::valid_profile_id(id) {
            return Err(format!("\"{id}\" is not a valid VPN profile id."));
        }
        let users = self.shared.store.delete_profile(id)?;
        self.shared.store.delete_secret(id)?;
        for key in users {
            self.shared.stop(&key);
        }
        Ok(())
    }

    /// Records the network of the project known by `key` (normalized origin, or folder), and of
    /// its clone at `repository` when there is one yet. Brings a namespace down when the mode
    /// becomes `host`.
    pub fn set_project(&self, key: &str, repository: Option<&Path>, network: ProjectNetwork) -> Result<(), String> {
        if key.is_empty() {
            return Err("A project's network needs the project's key.".to_string());
        }
        let network = match network.mode {
            NetworkMode::Vpn => {
                let profile = network.profile.filter(|profile| !profile.is_empty()).ok_or("Choose a VPN profile for this project's network.")?;
                if !store::valid_profile_id(&profile) {
                    return Err(format!("\"{profile}\" is not a valid VPN profile id."));
                }
                ProjectNetwork { mode: NetworkMode::Vpn, profile: Some(profile) }
            }
            mode => ProjectNetwork { mode, profile: None },
        };
        let before = self.shared.store.row(key)?.map(|row| row.network);
        self.shared.store.put_project(key, repository, &network)?;
        if before.as_ref().is_some_and(|before| *before != network) || network.mode == NetworkMode::Host {
            self.shared.stop(key);
        }
        Ok(())
    }

    /// The network recorded for the project whose clone (or worktree of it) is `folder`.
    pub fn for_folder(&self, folder: &Path) -> Option<(String, ProjectNetwork)> {
        let rows = self.shared.store.rows().ok()?;
        if rows.is_empty() {
            return None;
        }
        let owner = |folder: &Path| {
            rows.iter().find(|row| {
                let clone = row.repository.as_deref().map(Path::new);
                // A project without an origin is keyed by its folder.
                let by_key = Some(Path::new(&row.key)).filter(|key| key.is_absolute());
                clone.into_iter().chain(by_key).any(|clone| belongs_to(folder, clone))
            })
        };
        let row = owner(folder)
            .or_else(|| clone_of_worktree(folder).and_then(|clone| owner(&clone)))
            .or_else(|| std::fs::canonicalize(folder).ok().filter(|real| real != folder).and_then(|real| owner(&real)))?;
        Some((row.key.clone(), row.network.clone()))
    }

    /// The namespace of project `key`, made (or found) and, for `vpn`, with its tunnel being
    /// brought up by the supervisor: it does NOT wait for the tunnel (a sign-in may take long).
    /// What runs in it must wait for `Up` first (`agentboard network-wait`). `Ok(None)` for
    /// `host`. An error says why there is no namespace, as the user should read it.
    pub fn start(&self, key: &str) -> Result<Option<Namespace>, String> {
        Ok(self.begin(key)?.map(|(namespace, _)| namespace))
    }

    fn begin(&self, key: &str) -> Result<Option<(Namespace, NetworkMode)>, String> {
        let shared = &self.shared;
        let Some(row) = shared.store.row(key)? else { return Ok(None) };
        let mode = row.network.mode;
        if mode == NetworkMode::Host {
            return Ok(None);
        }
        available(mode)?;
        if mode == NetworkMode::Vpn {
            let protocol = row.network.profile.as_deref().and_then(|id| shared.store.profile(id).ok().flatten()).map(|profile| profile.protocol);
            if let Some(protocol) = protocol {
                tunnel_available(&protocol)?;
            }
        }
        // The database is the truth (a CLI in another process writes it): a running network
        // started for another mode or profile is taken down first.
        let changed = locked(&shared.entries).get(key).is_some_and(|entry| entry.network.as_ref().is_some_and(|started| *started != row.network));
        if changed {
            shared.stop(key);
        }
        let namespace = match shared.start_holder(key) {
            Ok(namespace) => namespace,
            Err(error) => {
                eprintln!("agentboard core: project network {key}: {error}");
                shared.fail(key, &error);
                return Err(error);
            }
        };
        if mode == NetworkMode::Isolated {
            {
                let mut entries = locked(&shared.entries);
                let entry = entries.entry(key.to_string()).or_insert_with(|| shared.new_entry(NetworkState::Up));
                entry.state = NetworkState::Up;
                entry.error = None;
                entry.network = Some(row.network.clone());
            }
            shared.write_state(&namespace.folder, NetworkState::Up, None);
            return Ok(Some((namespace, mode)));
        }

        // The tunnel of a namespace this core didn't start (it restarted in place) is gone with
        // its supervisor: a fresh one signs in again.
        if !locked(&shared.entries).contains_key(key) {
            for (file, name) in [("openconnect.pid", "openconnect"), ("openvpn.pid", "openvpn")] {
                if let Some(pid) = read_pid(&namespace.folder.join(file)).filter(|&pid| is_named(pid, name) && system::has_environment(pid, FOLDER_VARIABLE, &namespace.folder.to_string_lossy())) {
                    terminate(pid);
                }
            }
        }
        let fingerprint = shared.fingerprint(key);
        let mut entries = locked(&shared.entries);
        let entry = entries.entry(key.to_string()).or_insert_with(|| shared.new_entry(NetworkState::Down));
        entry.network = Some(row.network.clone());
        if !entry.supervising {
            // When a stopped network tries again (see `tunnel::Schedule`):
            // - `down` (never started, or ended): at once.
            // - `needs_auth`: only after its profile or secret changed (the sign-in would be refused again).
            // - `failed`: after its profile or secret changed, or when a user action asks again
            //   (this call) once its 60 s of quiet are over, for one attempt.
            let changed = entry.fingerprint != fingerprint;
            let quiet = entry.next_attempt_at.is_none_or(|at| at <= Instant::now());
            let retry = match entry.state {
                NetworkState::NeedsAuth => changed,
                NetworkState::Failed => changed || quiet,
                _ => true,
            };
            if retry {
                if changed {
                    entry.schedule = tunnel::Schedule::default();
                    entry.next_attempt_at = None;
                } else if entry.state == NetworkState::Failed {
                    entry.schedule.one_more_attempt();
                }
                shared.spawn_supervisor(key, entry);
            }
        }
        Ok(Some((namespace, mode)))
    }

    /// `start`, then waits for the tunnel, at most `patience`. An error says why it isn't up
    /// (sign-in needed, no profile, the tunnel failed). Blocks: never on a core's main thread.
    pub fn ensure(&self, key: &str, patience: Duration) -> Result<Option<Namespace>, String> {
        let deadline = Instant::now() + patience;
        let Some((namespace, mode)) = self.begin(key)? else { return Ok(None) };
        if mode == NetworkMode::Isolated {
            return Ok(Some(namespace));
        }
        let shared = &self.shared;
        let mut entries = locked(&shared.entries);
        loop {
            let Some(entry) = entries.get(key) else { return Err("The project's network was taken down.".to_string()) };
            match answer(entry) {
                Some(Ok(())) => return Ok(Some(namespace)),
                Some(Err(error)) => return Err(error),
                None => {}
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                let detail = entry.error.as_deref().map(|error| format!(" ({error})")).unwrap_or_default();
                return Err(format!("The project's VPN isn't up yet after {} seconds{detail}.", patience.as_secs()));
            }
            entries = shared.changed.wait_timeout(entries, left).unwrap_or_else(|poisoned| poisoned.into_inner()).0;
        }
    }

    /// Every project's network here, for `network.status`. Projects on the host's network have none.
    pub fn statuses(&self) -> Vec<NetworkStatus> {
        let rows = self.shared.store.rows().unwrap_or_default();
        let entries = locked(&self.shared.entries);
        rows.into_iter()
            .filter(|row| row.network.mode != NetworkMode::Host)
            .map(|row| {
                let (state, since, error) = match entries.get(&row.key) {
                    Some(entry) => (entry.state, entry.since, entry.error.clone()),
                    None => {
                        let folder = self.shared.folder(&row.key);
                        let alive = read_pid(&folder.join("holder.pid")).is_some_and(|pid| is_holder(pid, &folder));
                        // A namespace kept from before a restart in place is up as far as `isolated` goes.
                        let state = if alive && row.network.mode == NetworkMode::Isolated { NetworkState::Up } else { NetworkState::Down };
                        let since = std::fs::metadata(folder.join("holder.pid")).and_then(|meta| meta.modified()).ok().and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok()).map_or_else(now, |elapsed| elapsed.as_secs() as i64);
                        // Another process (the core, for `agentboard network status`) runs it: what
                        // its state file says, error included.
                        let written = std::fs::read(folder.join("state.json")).ok().and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok());
                        let written_state = written.as_ref().and_then(|value| serde_json::from_value::<NetworkState>(value.get("state")?.clone()).ok());
                        match (alive, written_state) {
                            (true, Some(written_state)) => (
                                written_state,
                                written.as_ref().and_then(|value| value.get("since")?.as_i64()).unwrap_or(since),
                                written.as_ref().and_then(|value| value.get("error")?.as_str().map(String::from)),
                            ),
                            _ => (state, since, written.as_ref().and_then(|value| value.get("error")?.as_str().map(String::from))),
                        }
                    }
                };
                NetworkStatus { project: row.key, mode: row.network.mode, profile: row.network.profile, state, since, error }
            })
            .collect()
    }

    /// The holders of the namespaces running here, found by their folders (so also those a core
    /// that restarted in place left).
    fn running(&self) -> Vec<Namespace> {
        let Ok(folders) = std::fs::read_dir(self.shared.networks_folder()) else { return Vec::new() };
        folders
            .flatten()
            .map(|entry| entry.path())
            .filter_map(|folder| read_pid(&folder.join("holder.pid")).filter(|&pid| is_holder(pid, &folder)).map(|holder| Namespace { holder, folder }))
            .collect()
    }

    /// A connection to `127.0.0.1:port` inside whichever running namespace listens on it, for a
    /// board's tunnel to a runner's localhost: one end of a Unix socket pair whose other end a
    /// helper inside the namespace (`agentboard network-connect <port>`) splices to the port.
    pub fn dial_loopback(&self, port: u16) -> Option<UnixStream> {
        let namespace = self.running().into_iter().find(|namespace| ["tcp", "tcp6"].iter().any(|table| std::fs::read_to_string(format!("/proc/{}/net/{table}", namespace.holder)).is_ok_and(|text| files::listens_on(&text, port))))?;
        let executable = system::helper_executable().ok()?;
        let (ours, theirs) = UnixStream::pair().ok()?;
        let input: std::os::fd::OwnedFd = theirs.try_clone().ok()?.into();
        let output: std::os::fd::OwnedFd = theirs.into();
        let enter = namespace.enter();
        let mut child = std::process::Command::new(&enter[0]).args(&enter[1..]).arg(executable).arg("network-connect").arg(port.to_string()).stdin(std::process::Stdio::from(input)).stdout(std::process::Stdio::from(output)).stderr(std::process::Stdio::null()).spawn().ok()?;
        std::thread::spawn(move || {
            let _ = child.wait();
        });
        Some(ours)
    }

    /// Ends every namespace (the core is leaving for good, not restarting in place).
    pub fn shutdown(&self) {
        locked(&self.shared.entries).clear();
        self.shared.changed.notify_all();
        let Ok(folders) = std::fs::read_dir(self.shared.networks_folder()) else { return };
        for folder in folders.flatten().map(|entry| entry.path()).filter(|path| path.is_dir() && path.file_name().is_some_and(|name| name != "secrets")) {
            self.shared.stop_folder(&folder);
        }
        let _ = &self.data_folder;
    }
}

/// `agentboard network-script`: openconnect's `--script`, run inside the namespace with
/// openconnect's environment (`reason`, `TUNDEV`, `VPNGATEWAY`, `INTERNAL_IP4_*`,
/// `CISCO_SPLIT_INC_*`, ...) and `AGENTBOARD_NETWORK_FOLDER`. Sets the tunnel's address,
/// routes (kill switch, tailnet through `eth0`) and DNS files. Returns the exit status.
pub fn script_main() -> i32 {
    script::run()
}

/// The `agentboard` program the namespace's helpers run (`network-script`, `network-connect`,
/// `network-wait`): this process's, or the one `AGENTBOARD_EXE` names (in a test, the test
/// binary is not it).
pub fn helper_executable() -> Result<PathBuf, String> {
    system::helper_executable()
}

/// What `state.json` says, for `agentboard network-wait`.
#[derive(Debug, PartialEq, Eq)]
enum Waiting {
    Go,
    Wait,
    Refused(String),
}

fn read_waiting(folder: &Path) -> Waiting {
    let Some(state) = std::fs::read(folder.join("state.json")).ok().and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok()) else { return Waiting::Wait };
    let error = state.get("error").and_then(|error| error.as_str()).filter(|error| !error.is_empty());
    match state.get("state").and_then(|state| state.as_str()) {
        Some("up") => Waiting::Go,
        Some("needs_auth") => Waiting::Refused(error.unwrap_or("The project's VPN needs you to sign in.").to_string()),
        Some("failed") => Waiting::Refused(error.unwrap_or("The project's VPN failed.").to_string()),
        _ => Waiting::Wait,
    }
}

/// Polls `folder`'s `state.json` every `poll` until the network is `up` (`Ok`), refused (`Err`
/// with the reason) or `patience` is over. `waiting` is called once, when the wait begins.
fn wait_until_up(folder: &Path, patience: Duration, poll: Duration, waiting: impl FnOnce()) -> Result<(), String> {
    let deadline = Instant::now() + patience;
    let mut waiting = Some(waiting);
    loop {
        // `start` makes the folder before the waiter runs; gone means the network was stopped.
        if !folder.is_dir() {
            return Err("The project's network was stopped.".to_string());
        }
        match read_waiting(folder) {
            Waiting::Go => return Ok(()),
            Waiting::Refused(reason) => return Err(reason),
            Waiting::Wait => {
                if let Some(notify) = waiting.take() {
                    notify();
                }
            }
        }
        if Instant::now() >= deadline {
            return Err(format!("The project's VPN isn't up yet after {} seconds.", patience.as_secs()));
        }
        std::thread::sleep(poll);
    }
}

/// `agentboard network-wait <network folder> -- <command...>`: waits until the project's VPN is
/// up (`state.json`), then becomes `command` (exec: it keeps the terminal and the pid). Exits 1
/// with the reason when the sign-in is needed, the tunnel failed or 120 seconds passed.
pub fn wait_main(arguments: &[String]) -> i32 {
    use std::os::unix::process::CommandExt;
    let (Some(folder), Some(command)) = (arguments.first(), arguments.get(2..).filter(|rest| !rest.is_empty() && arguments.get(1).map(String::as_str) == Some("--"))) else {
        eprintln!("usage: agentboard network-wait <network folder> -- <command...>");
        return 2;
    };
    let waited = wait_until_up(Path::new(folder), WAIT_PATIENCE, Duration::from_millis(250), || eprintln!("Waiting for the project's VPN…"));
    if let Err(reason) = waited {
        eprintln!("{reason}");
        return 1;
    }
    let error = std::process::Command::new(&command[0]).args(&command[1..]).exec();
    eprintln!("agentboard network-wait: couldn't run {}: {error}", command[0]);
    127
}

/// `agentboard network-connect <port>`: inside a namespace, connects to `127.0.0.1:<port>` and
/// splices it with stdin/stdout. Returns the exit status.
pub fn connect_main(port: u16) -> i32 {
    let socket = std::net::TcpStream::connect(("127.0.0.1", port)).or_else(|_| std::net::TcpStream::connect(("::1", port)));
    let socket = match socket {
        Ok(socket) => socket,
        Err(error) => {
            eprintln!("agentboard network-connect: couldn't connect to port {port}: {error}");
            return 1;
        }
    };
    let (Ok(mut reader), Ok(mut writer)) = (socket.try_clone(), socket.try_clone()) else { return 1 };
    // What the board sends goes in; when it hangs up the socket is told, and what comes back
    // goes out until the port closes.
    std::thread::spawn(move || {
        let _ = std::io::copy(&mut std::io::stdin().lock(), &mut writer);
        let _ = writer.shutdown(std::net::Shutdown::Write);
    });
    let mut stdout = std::io::stdout().lock();
    let _ = std::io::copy(&mut reader, &mut stdout);
    let _ = std::io::Write::flush(&mut stdout);
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    fn namespace() -> Namespace {
        Namespace { holder: 4242, folder: PathBuf::from("/data/networks/abcd") }
    }

    #[test]
    fn the_prefix_runs_the_program_as_the_user_with_the_projects_dns() {
        let prefix = namespace().prefix();
        assert!(prefix[0].ends_with("nsenter"));
        let text = prefix.join(" ");
        assert!(text.contains(" -t 4242 -U -n --preserve-credentials -- "));
        assert!(text.contains("--unshare-user --uid "));
        assert!(text.contains("--ro-bind /data/networks/abcd/resolv.conf /etc/resolv.conf --ro-bind /data/networks/abcd/hosts /etc/hosts"));
        assert_eq!(prefix.last().unwrap(), "--");
        assert!(text.contains(" --dev-bind / / --proc /proc --ro-bind /data/networks/abcd/resolv.conf "), "a plain writable view of the system: {text}");
        assert!(!text.contains("--unshare-pid") && !text.contains("--tmpfs"), "no restrictions");
        let root = prefix.iter().position(|word| word == "--dev-bind").unwrap();
        let etc = prefix.iter().position(|word| word == "/etc/resolv.conf").unwrap();
        assert!(root < etc, "the binds over /etc come after the root bind");
    }

    #[test]
    fn a_projects_folder_name_is_a_short_hash_of_its_key() {
        let shared = Networks::new(Path::new("/data")).shared;
        let one = shared.folder("github.com/a/b");
        assert_eq!(one, shared.folder("github.com/a/b"));
        assert_ne!(one, shared.folder("github.com/a/c"));
        assert_eq!(one.parent().unwrap(), Path::new("/data/networks"));
        assert_eq!(one.file_name().unwrap().len(), 16);
    }

    #[test]
    fn a_worktree_belongs_to_its_clones_project() {
        let clone = Path::new("/home/u/agentboard/projects/app");
        assert!(belongs_to(Path::new("/home/u/agentboard/projects/app"), clone));
        assert!(belongs_to(Path::new("/home/u/agentboard/projects/app/src"), clone));
        assert!(belongs_to(Path::new("/home/u/agentboard/projects/app-worktrees/fix"), clone));
        assert!(!belongs_to(Path::new("/home/u/agentboard/projects/app2"), clone));
        assert!(!belongs_to(Path::new("/home/u/agentboard/projects/other-worktrees/fix"), clone));
    }

    fn vpn_profile(id: &str, protocol: &str) -> VpnProfile {
        VpnProfile { id: id.into(), name: "Office".into(), server: "vpn.example.com".into(), protocol: protocol.into(), username: Some("me".into()), auth: VpnAuth::Password }
    }

    #[test]
    fn the_same_profile_and_secret_again_change_nothing() {
        let folder = std::env::temp_dir().join(format!("pn-profile-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        let networks = Networks::new(&folder);
        networks.set_project("proj", None, ProjectNetwork { mode: NetworkMode::Vpn, profile: Some("office".into()) }).unwrap();
        {
            // A supervisor "running", so restarts only count kicks.
            let mut entries = locked(&networks.shared.entries);
            let mut entry = networks.shared.new_entry(NetworkState::Connecting);
            entry.supervising = true;
            entry.schedule.failures = 3;
            entries.insert("proj".to_string(), entry);
        }
        let kicks = || locked(&networks.shared.entries).get("proj").map(|entry| (entry.kick, entry.schedule.failures)).unwrap();
        let secret = VpnSecret { secret: Some("pw".into()), totp: None, config: None };
        networks.set_profile(vpn_profile("office", "anyconnect"), Some(secret.clone())).unwrap();
        assert_eq!(kicks(), (1, 0), "a new profile restarts the tunnel with a fresh schedule");
        locked(&networks.shared.entries).get_mut("proj").unwrap().schedule.failures = 3;
        for _ in 0..3 {
            networks.set_profile(vpn_profile("office", "anyconnect"), Some(secret.clone())).unwrap();
            networks.set_profile(vpn_profile("office", "anyconnect"), None).unwrap();
        }
        assert_eq!(kicks(), (1, 3), "the Mac app sending it again on every connect is not a change");
        networks.set_profile(vpn_profile("office", "anyconnect"), Some(VpnSecret { secret: Some("other".into()), ..secret.clone() })).unwrap();
        assert_eq!(kicks().0, 2, "a new password is");
        let mut renamed = vpn_profile("office", "anyconnect");
        renamed.server = "other.example.com".into();
        networks.set_profile(renamed, None).unwrap();
        assert_eq!(kicks().0, 3, "so is a new server");
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn ensure_answers_with_the_error_of_an_attempt_that_ended() {
        let networks = Networks::new(&std::env::temp_dir().join("pn-answer-unused"));
        let mut entry = networks.shared.new_entry(NetworkState::Connecting);
        assert_eq!(answer(&entry), None, "just started: wait");
        entry.in_attempt = true;
        assert_eq!(answer(&entry), None, "an attempt is running: wait");
        entry.in_attempt = false;
        entry.error = Some("Failed to open HTTPS connection to vpn.example.com".into());
        assert_eq!(answer(&entry), Some(Err("Failed to open HTTPS connection to vpn.example.com".into())), "the attempt failed and the next waits its backoff: say why now");
        entry.in_attempt = true;
        assert_eq!(answer(&entry), None, "the next attempt began");
        entry.state = NetworkState::NeedsAuth;
        assert!(answer(&entry).unwrap().is_err());
        entry.state = NetworkState::Failed;
        assert!(answer(&entry).unwrap().is_err());
        entry.state = NetworkState::Up;
        assert_eq!(answer(&entry), Some(Ok(())));
    }

    #[test]
    fn a_tunnel_program_is_found_per_protocol() {
        assert_eq!(tunnel_available("anyconnect").is_ok(), find_tool("openconnect").is_some());
        match tunnel_available("openvpn") {
            Ok(()) => assert!(find_tool("openvpn").is_some()),
            Err(error) => assert!(error.contains("needs openvpn (openvpn)") && error.contains("agentboard setup"), "{error}"),
        }
    }

    #[test]
    fn projects_are_recorded_and_found_by_folder() {
        let folder = std::env::temp_dir().join(format!("pn-main-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        let networks = Networks::new(&folder);
        assert_eq!(networks.for_folder(Path::new("/home/u/agentboard/projects/app")), None);
        assert!(!folder.join("networks.db").exists());
        let isolated = ProjectNetwork { mode: NetworkMode::Isolated, profile: Some("ignored".into()) };
        networks.set_project("github.com/a/app", Some(Path::new("/home/u/agentboard/projects/app")), isolated).unwrap();
        networks.set_project("/work/plain", None, ProjectNetwork { mode: NetworkMode::Isolated, profile: None }).unwrap();
        let found = networks.for_folder(Path::new("/home/u/agentboard/projects/app-worktrees/fix")).unwrap();
        assert_eq!(found, ("github.com/a/app".to_string(), ProjectNetwork { mode: NetworkMode::Isolated, profile: None }));
        assert_eq!(networks.for_folder(Path::new("/work/plain/sub")).unwrap().0, "/work/plain");
        assert_eq!(networks.for_folder(Path::new("/elsewhere")), None);
        assert!(networks.set_project("k", None, ProjectNetwork { mode: NetworkMode::Vpn, profile: None }).is_err());
        assert!(networks.set_project("k", None, ProjectNetwork { mode: NetworkMode::Vpn, profile: Some("../x".into()) }).is_err());
        assert_eq!(networks.statuses().len(), 2);
        networks.set_project("/work/plain", None, ProjectNetwork { mode: NetworkMode::Host, profile: None }).unwrap();
        assert_eq!(networks.statuses().len(), 1, "host-mode projects have no network to report");
        assert_eq!(networks.ensure("/work/plain", Duration::from_secs(1)), Ok(None));
        assert_eq!(networks.ensure("unknown", Duration::from_secs(1)), Ok(None));
        let _ = std::fs::remove_dir_all(folder);
    }

    /// Needs a Linux host with the tools of `available(Isolated)`; run by hand:
    /// `cargo test -p orchestration --lib smoke_isolated -- --ignored`.
    #[test]
    #[ignore]
    fn smoke_isolated_namespace_runs_a_program_as_the_user() {
        let folder = std::env::temp_dir().join(format!("pn-smoke-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        let networks = Networks::new(&folder);
        networks.set_project("smoke/app", None, ProjectNetwork { mode: NetworkMode::Isolated, profile: None }).unwrap();
        let namespace = networks.ensure("smoke/app", Duration::from_secs(10)).unwrap().unwrap();
        let run = |namespace: &Namespace, script: &str| {
            let mut command = namespace.prefix();
            command.extend(["sh", "-c", script].map(String::from));
            let output = std::process::Command::new(&command[0]).args(&command[1..]).output().unwrap();
            assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
            String::from_utf8_lossy(&output.stdout).into_owned()
        };
        let text = run(&namespace, "id -u; cat /etc/resolv.conf; ip -o link show | cut -d: -f2");
        // SAFETY: getuid only reads.
        assert!(text.starts_with(&format!("{}\n", unsafe { libc::getuid() })), "{text}");
        assert!(text.contains("nameserver 169.254.0.53") && text.contains("eth0"), "{text}");
        assert_eq!(networks.statuses()[0].state, NetworkState::Up);
        // A listener on the namespace's loopback is found by its port.
        let listener = run(&namespace, "(python3 -m http.server 18431 --bind 127.0.0.1 >/dev/null 2>&1 &) ; sleep 1; echo started");
        assert!(listener.contains("started"));
        assert!(networks.running().iter().any(|running| std::fs::read_to_string(format!("/proc/{}/net/tcp", running.holder)).is_ok_and(|table| files::listens_on(&table, 18431))));
        // A second core finds the same holder instead of making another.
        let again = Networks::new(&folder).ensure("smoke/app", Duration::from_secs(10)).unwrap().unwrap();
        assert_eq!(again.holder, namespace.holder);
        networks.shutdown();
        assert!(!system::is_running(namespace.holder));
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn waiting_follows_state_json() {
        let folder = std::env::temp_dir().join(format!("pn-wait-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        std::fs::create_dir_all(&folder).unwrap();
        let write = |text: &str| std::fs::write(folder.join("state.json"), text).unwrap();
        assert_eq!(read_waiting(&folder), Waiting::Wait, "no file yet");
        for text in [r#"{"state":"connecting","since":1}"#, r#"{"state":"down","since":1}"#, "half a fi"] {
            write(text);
            assert_eq!(read_waiting(&folder), Waiting::Wait, "{text}");
        }
        write(r#"{"state":"up","since":1,"address":"10.0.0.2"}"#);
        assert_eq!(read_waiting(&folder), Waiting::Go);
        write(r#"{"state":"needs_auth","error":"The profile has no password.","since":1}"#);
        assert_eq!(read_waiting(&folder), Waiting::Refused("The profile has no password.".into()));
        write(r#"{"state":"failed","since":1}"#);
        assert!(matches!(read_waiting(&folder), Waiting::Refused(_)));

        // The wait ends when the state flips, says so once, and gives up after its patience.
        write(r#"{"state":"connecting","since":1}"#);
        let flipper = {
            let folder = folder.clone();
            std::thread::spawn(move || {
                std::thread::sleep(Duration::from_millis(150));
                std::fs::write(folder.join("state.json"), r#"{"state":"up","since":2}"#).unwrap();
            })
        };
        let told = std::cell::Cell::new(0);
        assert_eq!(wait_until_up(&folder, Duration::from_secs(5), Duration::from_millis(20), || told.set(told.get() + 1)), Ok(()));
        flipper.join().unwrap();
        assert_eq!(told.get(), 1);
        write(r#"{"state":"connecting","since":3}"#);
        assert!(wait_until_up(&folder, Duration::from_millis(100), Duration::from_millis(20), || {}).unwrap_err().contains("isn't up yet"));
        assert_eq!(wait_main(&["x".to_string()]), 2);
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_vpn_programs_prefix_waits_for_the_tunnel_first() {
        let list = namespace().enter_when_up(Path::new("/opt/agentboard"));
        assert_eq!(&list[list.len() - 4..], ["/opt/agentboard", "network-wait", "/data/networks/abcd", "--"]);
        assert!(list[0].ends_with("nsenter") && list.contains(&"--preserve-credentials".to_string()));
    }

    /// The `agentboard` the helpers run in the smoke tests (`cargo build -p agentboard` first):
    /// `AGENTBOARD_EXE`, else this workspace's debug build.
    fn built_agentboard() -> PathBuf {
        let path = std::env::var_os("AGENTBOARD_EXE").map(PathBuf::from).unwrap_or_else(|| Path::new(env!("CARGO_MANIFEST_DIR")).join("../../target/debug/agentboard"));
        let path = std::fs::canonicalize(&path).unwrap_or_else(|error| panic!("build it with `cargo build -p agentboard`: {}: {error}", path.display()));
        std::env::set_var("AGENTBOARD_EXE", &path);
        path
    }

    /// Run by hand as a regular user (see `smoke_isolated`), after `cargo build -p agentboard`:
    /// `cargo test -p orchestration --lib smoke_dial_loopback -- --ignored`.
    #[test]
    #[ignore]
    fn smoke_dial_loopback_reaches_a_listener_inside_the_namespace() {
        use std::io::Write as _;
        built_agentboard();
        let folder = std::env::temp_dir().join(format!("pn-dial-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        let networks = Networks::new(&folder);
        networks.set_project("smoke/dial", None, ProjectNetwork { mode: NetworkMode::Isolated, profile: None }).unwrap();
        let namespace = networks.ensure("smoke/dial", Duration::from_secs(10)).unwrap().unwrap();
        let mut command = namespace.prefix();
        command.extend(["sh", "-c", "python3 -m http.server 18432 --bind 127.0.0.1 >/dev/null 2>&1 & echo $!"].map(String::from));
        let output = std::process::Command::new(&command[0]).args(&command[1..]).stdin(std::process::Stdio::null()).output().unwrap();
        assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
        let server: u32 = String::from_utf8_lossy(&output.stdout).trim().parse().unwrap();
        let deadline = Instant::now() + Duration::from_secs(10);
        let mut stream = loop {
            if let Some(stream) = networks.dial_loopback(18432) {
                break stream;
            }
            assert!(Instant::now() < deadline, "nothing listens on the namespace's 18432");
            std::thread::sleep(Duration::from_millis(100));
        };
        stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        stream.write_all(b"GET / HTTP/1.0\r\n\r\n").unwrap();
        let mut reply = String::new();
        let _ = stream.read_to_string(&mut reply);
        assert!(reply.starts_with("HTTP/1.0 200"), "{reply:?}");
        // The leftover server dies with the namespace, which would otherwise outlive its holder.
        assert!(system::is_running(server));
        networks.shutdown();
        assert!(!system::is_running(namespace.holder));
        assert!(!system::is_running(server), "a server left in the namespace is ended with it");
        let _ = std::fs::remove_dir_all(folder);
    }

    /// `agentboard network-wait` waits on `state.json` and then becomes the command. Run by
    /// hand after `cargo build -p agentboard`: `cargo test -p orchestration --lib smoke_network_wait -- --ignored`.
    #[test]
    #[ignore]
    fn smoke_network_wait_runs_the_command_once_the_state_is_up() {
        let executable = built_agentboard();
        let folder = std::env::temp_dir().join(format!("pn-waiter-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        std::fs::create_dir_all(&folder).unwrap();
        let state = |text: &str| std::fs::write(folder.join("state.json"), text).unwrap();
        let spawn = || {
            std::process::Command::new(&executable).arg("network-wait").arg(&folder).args(["--", "sh", "-c", "echo ran as $$"]).stdin(std::process::Stdio::null()).stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::piped()).spawn().unwrap()
        };
        // connecting, then up: the command runs (as the waiter's own pid: exec).
        state(r#"{"state":"connecting","since":1}"#);
        let child = spawn();
        let pid = child.id();
        std::thread::sleep(Duration::from_millis(700));
        state(r#"{"state":"up","since":2}"#);
        let output = child.wait_with_output().unwrap();
        assert!(output.status.success());
        assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), format!("ran as {pid}"));
        assert_eq!(String::from_utf8_lossy(&output.stderr).matches("Waiting for the project's VPN…").count(), 1, "{}", String::from_utf8_lossy(&output.stderr));
        // needs_auth: the error is printed and the command never runs.
        state(r#"{"state":"needs_auth","error":"The VPN profile Office has no password.","since":3}"#);
        let output = spawn().wait_with_output().unwrap();
        assert_eq!(output.status.code(), Some(1));
        assert!(output.stdout.is_empty() && String::from_utf8_lossy(&output.stderr).contains("has no password"));
        let _ = std::fs::remove_dir_all(folder);
    }

    // ---- OpenVPN end to end ----
    //
    // Need the server of `core/scripts/openvpn-e2e.sh up` (as root) and a regular user:
    //   AGENTBOARD_OPENVPN_E2E=/tmp/openvpn-e2e AGENTBOARD_EXE=<agentboard> <test binary> --ignored --test-threads=1 smoke_openvpn
    // They skip (pass) without that variable. The last one stops the server.

    /// The folder `AGENTBOARD_OPENVPN_E2E` names, or `None` (the test skips).
    fn openvpn_e2e() -> Option<PathBuf> {
        let Some(folder) = std::env::var_os("AGENTBOARD_OPENVPN_E2E").map(PathBuf::from) else {
            eprintln!("skipped: AGENTBOARD_OPENVPN_E2E names the folder of core/scripts/openvpn-e2e.sh");
            return None;
        };
        built_agentboard();
        Some(folder)
    }

    fn e2e_profile(protocol: &str, server: &str) -> VpnProfile {
        VpnProfile { id: "work".into(), name: "Work".into(), server: server.into(), protocol: protocol.into(), username: Some("alice".into()), auth: VpnAuth::Password }
    }

    fn e2e_secret(e2e: &Path, password: &str) -> VpnSecret {
        VpnSecret { secret: Some(password.into()), totp: None, config: Some(std::fs::read_to_string(e2e.join("client.ovpn")).unwrap()) }
    }

    fn e2e_networks(name: &str, profile: VpnProfile, secret: VpnSecret) -> (Networks, PathBuf) {
        let folder = std::env::temp_dir().join(format!("pn-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        let networks = Networks::new(&folder);
        networks.set_profile(profile, Some(secret)).unwrap();
        networks.set_project("e2e/app", None, ProjectNetwork { mode: NetworkMode::Vpn, profile: Some("work".into()) }).unwrap();
        (networks, folder)
    }

    /// Runs `script` as the user inside the namespace: `(success, stdout and stderr)`.
    fn in_namespace(namespace: &Namespace, script: &str) -> (bool, String) {
        let mut command = namespace.prefix();
        command.extend(["sh", "-c", script].map(String::from));
        let output = std::process::Command::new(&command[0]).args(&command[1..]).stdin(std::process::Stdio::null()).output().unwrap();
        (output.status.success(), format!("{}{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr)))
    }

    fn auth_attempts(e2e: &Path) -> usize {
        std::fs::read_to_string(e2e.join("auth-attempts.log")).unwrap_or_default().lines().count()
    }

    /// Everything the tunnel must give: the server's own network, its DNS, the kill switch.
    fn assert_tunnel_is_the_only_way(namespace: &Namespace) {
        let (ok, page) = in_namespace(namespace, "curl -s --max-time 10 http://10.8.0.1:8080/");
        assert!(ok && page.trim() == "reachable-only-through-the-vpn", "{page}");
        let (_, resolv) = in_namespace(namespace, "cat /etc/resolv.conf");
        assert!(resolv.contains("nameserver 10.8.0.1"), "{resolv}");
        let (_, defaults) = in_namespace(namespace, "ip route show default; ip -6 route show default; echo ---; ip route; ip -6 route");
        let default_routes = defaults.split("---").next().unwrap_or_default();
        assert!(default_routes.contains("default dev tun0") && !default_routes.contains("eth0"), "the default route is the tunnel's only: {defaults}");
        let (_, elsewhere) = in_namespace(namespace, "ip route get 1.1.1.1");
        assert!(elsewhere.contains("dev tun0"), "{elsewhere}");
        let (_, server) = in_namespace(namespace, "ip route get 10.99.0.2");
        assert!(server.contains("dev eth0"), "the server itself is reached outside the tunnel: {server}");
    }

    #[test]
    #[ignore]
    fn smoke_openvpn_a_signs_in_and_everything_goes_through_the_tunnel() {
        let Some(e2e) = openvpn_e2e() else { return };
        let (networks, folder) = e2e_networks("ovpn-up", e2e_profile("openvpn", "vpn.test"), e2e_secret(&e2e, "secret"));
        let started = Instant::now();
        let namespace = networks.ensure("e2e/app", Duration::from_secs(60)).unwrap().unwrap();
        eprintln!("up after {:?}", started.elapsed());
        assert_eq!(networks.statuses()[0].state, NetworkState::Up);
        assert_tunnel_is_the_only_way(&namespace);
        networks.shutdown();
        assert!(!system::is_running(namespace.holder));
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    #[ignore]
    fn smoke_openvpn_b_a_refused_password_is_needs_auth_and_never_retried() {
        let Some(e2e) = openvpn_e2e() else { return };
        let (networks, folder) = e2e_networks("ovpn-auth", e2e_profile("openvpn", "vpn.test"), e2e_secret(&e2e, "wrong"));
        let before = auth_attempts(&e2e);
        let started = Instant::now();
        let error = networks.ensure("e2e/app", Duration::from_secs(60)).unwrap_err();
        eprintln!("ensure answered after {:?}: {error}", started.elapsed());
        assert!(started.elapsed() < Duration::from_secs(20), "{:?}", started.elapsed());
        assert!(error.contains("refused the username or password"), "{error}");
        assert_eq!(networks.statuses()[0].state, NetworkState::NeedsAuth);
        // Asking again changes nothing and neither does time: the same password would be refused again.
        assert!(networks.ensure("e2e/app", Duration::from_secs(5)).is_err());
        std::thread::sleep(Duration::from_secs(20));
        assert_eq!(auth_attempts(&e2e) - before, 1, "the server saw more than one sign-in");
        assert_eq!(networks.statuses()[0].state, NetworkState::NeedsAuth);
        // The right password, saved, signs in at once.
        networks.set_profile(e2e_profile("openvpn", "vpn.test"), Some(e2e_secret(&e2e, "secret"))).unwrap();
        let namespace = networks.ensure("e2e/app", Duration::from_secs(60)).unwrap().unwrap();
        assert_eq!(networks.statuses()[0].state, NetworkState::Up);
        assert_eq!(auth_attempts(&e2e) - before, 2);
        assert_tunnel_is_the_only_way(&namespace);
        networks.shutdown();
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    #[ignore]
    fn smoke_openvpn_c_an_openvpn_server_asked_as_anyconnect_ends_with_the_protocol_hint() {
        let Some(e2e) = openvpn_e2e() else { return };
        let (networks, folder) = e2e_networks("ovpn-wrong", e2e_profile("anyconnect", "https://vpn.test:1194"), e2e_secret(&e2e, "secret"));
        let before = auth_attempts(&e2e);
        let started = Instant::now();
        // The server speaks OpenVPN on TCP or UDP 1194 (the script's E2E_PROTO); openconnect dials TCP.
        let tcp = std::fs::read_to_string(e2e.join("client.ovpn")).unwrap().lines().any(|line| line.trim() == "proto tcp");
        if !tcp {
            // Nothing listens on TCP 1194: pasta doesn't pass the refusal on, so each attempt waits out the kernel's SYN retries (~2 min).
            eprintln!("skipped: needs the server on TCP (E2E_PROTO=tcp)");
            return;
        }
        let first = networks.ensure("e2e/app", Duration::from_secs(90)).unwrap_err();
        eprintln!("ensure answered after {:?}: {first}", started.elapsed());
        // It tries a bounded number of times (5, backing off 1+2+4+8 s) and then says `failed`.
        let deadline = Instant::now() + Duration::from_secs(60);
        while !matches!(networks.statuses()[0].state, NetworkState::Failed | NetworkState::NeedsAuth) {
            assert!(Instant::now() < deadline, "still trying after 60 s: {:?}", networks.statuses()[0]);
            std::thread::sleep(Duration::from_millis(250));
        }
        eprintln!("ended after {:?}: {:?}", started.elapsed(), networks.statuses()[0]);
        std::thread::sleep(Duration::from_secs(15));
        let after = networks.statuses()[0].clone();
        assert!(matches!(after.state, NetworkState::Failed | NetworkState::NeedsAuth), "{after:?}");
        let error = after.error.unwrap_or_default();
        assert!(error.contains("Check the profile's protocol"), "{error}");
        assert_eq!(auth_attempts(&e2e), before, "no OpenVPN sign-in happened");
        // `ensure` on a failed network is a user action: one more attempt at most, not before the quiet minute.
        assert!(networks.ensure("e2e/app", Duration::from_secs(5)).is_err());
        assert!(matches!(networks.statuses()[0].state, NetworkState::Failed | NetworkState::NeedsAuth));
        networks.shutdown();
        let _ = std::fs::remove_dir_all(folder);
    }

    /// A server that restarts (its management socket takes `signal SIGUSR1`): the connection drops,
    /// openvpn restarts itself in place and the network leaves `up` and comes back to it.
    #[test]
    #[ignore]
    fn smoke_openvpn_y_a_server_that_restarts_is_followed_down_and_up_again() {
        let Some(e2e) = openvpn_e2e() else { return };
        let (networks, folder) = e2e_networks("ovpn-restart", e2e_profile("openvpn", "vpn.test"), e2e_secret(&e2e, "secret"));
        let namespace = networks.ensure("e2e/app", Duration::from_secs(60)).unwrap().unwrap();
        let before = auth_attempts(&e2e);
        let mut management = UnixStream::connect(e2e.join("mgmt")).expect("the server's management socket");
        std::io::Write::write_all(&mut management, b"signal SIGUSR1\nquit\n").unwrap();
        let started = Instant::now();
        let mut left = None;
        while started.elapsed() < Duration::from_secs(90) {
            let state = networks.statuses()[0].state;
            if state != NetworkState::Up && left.is_none() {
                left = Some(started.elapsed());
                eprintln!("left up after {:?}: {state:?}", started.elapsed());
            }
            if left.is_some() && state == NetworkState::Up {
                break;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        eprintln!("up again after {:?}, sign-ins: {}", started.elapsed(), auth_attempts(&e2e) - before);
        assert!(left.is_some(), "the network never left up");
        assert_eq!(networks.statuses()[0].state, NetworkState::Up, "the network didn't come back");
        assert_tunnel_is_the_only_way(&namespace);
        networks.shutdown();
        let _ = std::fs::remove_dir_all(folder);
    }

    /// Last: it stops the server (through its management socket), as a provider going away.
    #[test]
    #[ignore]
    fn smoke_openvpn_z_a_server_that_goes_away_takes_the_network_down_and_nothing_leaks() {
        let Some(e2e) = openvpn_e2e() else { return };
        let (networks, folder) = e2e_networks("ovpn-gone", e2e_profile("openvpn", "vpn.test"), e2e_secret(&e2e, "secret"));
        let namespace = networks.ensure("e2e/app", Duration::from_secs(60)).unwrap().unwrap();
        assert_tunnel_is_the_only_way(&namespace);
        let mut management = UnixStream::connect(e2e.join("mgmt")).expect("the server's management socket");
        std::io::Write::write_all(&mut management, b"signal SIGTERM\nquit\n").unwrap();
        let stopped = Instant::now();
        while networks.statuses()[0].state == NetworkState::Up {
            assert!(stopped.elapsed() < Duration::from_secs(90), "the network is still up 90 s after the server went away");
            std::thread::sleep(Duration::from_millis(500));
        }
        eprintln!("left up after {:?}: {:?}", stopped.elapsed(), networks.statuses()[0]);
        // Whatever the tunnel does now, nothing may reach the world through eth0.
        for _ in 0..10 {
            let (_, routes) = in_namespace(&namespace, "ip route show default; ip -6 route show default");
            assert!(!routes.contains("eth0"), "a default route leaks through eth0: {routes}");
            let (reached, text) = in_namespace(&namespace, "curl -s --max-time 3 http://1.1.1.1/ -o /dev/null");
            assert!(!reached, "reached the internet with the VPN down: {text}");
            std::thread::sleep(Duration::from_millis(500));
        }
        networks.shutdown();
        assert!(!system::is_running(namespace.holder));
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_worktrees_git_file_leads_to_its_clone() {
        let folder = std::env::temp_dir().join(format!("pn-git-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::write(folder.join(".git"), "gitdir: /srv/repos/app/.git/worktrees/fix\n").unwrap();
        assert_eq!(clone_of_worktree(&folder), Some(PathBuf::from("/srv/repos/app")));
        std::fs::write(folder.join(".git"), "not a pointer").unwrap();
        assert_eq!(clone_of_worktree(&folder), None);
        let _ = std::fs::remove_dir_all(folder);
    }
}
