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
    /// `openconnect --protocol`: `anyconnect`, `gp`, `pulse`, `nc`, `fortinet`, `array`, `f5`.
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

/// Whether this machine can give projects networks of their own (Linux, `unshare`, `nsenter`,
/// `pasta`, `ip`, a usable `/dev/net/tun`; `openconnect` for `vpn`), and if not, why.
pub fn available(mode: NetworkMode) -> Result<(), String> {
    if !cfg!(target_os = "linux") {
        return Err("Project networks need a Linux host.".to_string());
    }
    if mode == NetworkMode::Host {
        return Ok(());
    }
    let mut needed = vec![("unshare", "util-linux"), ("nsenter", "util-linux"), ("pasta", "passt"), ("ip", "iproute2"), ("bwrap", "bubblewrap")];
    if mode == NetworkMode::Vpn {
        needed.push(("openconnect", "openconnect"));
    }
    let missing: Vec<String> = needed.iter().filter(|(program, _)| find_tool(program).is_none()).map(|(program, package)| format!("{program} ({package})")).collect();
    if !missing.is_empty() {
        return Err(format!("Project networks need {}, which {} installed on this host. Run `agentboard setup`.", missing.join(", "), if missing.len() == 1 { "isn't" } else { "aren't" }));
    }
    if let Err(error) = std::fs::OpenOptions::new().read(true).write(true).open("/dev/net/tun") {
        return Err(format!("Project networks need /dev/net/tun, which this user can't open ({error}). It must be readable and writable by everyone, or by this user."));
    }
    static NAMESPACES_WORK: AtomicU64 = AtomicU64::new(0);
    if NAMESPACES_WORK.load(Ordering::Relaxed) == 0 {
        let unshare = tool_or_name("unshare");
        let probe = std::process::Command::new(unshare).args(["--user", "--map-root-user", "--net", "true"]).output();
        match probe {
            Ok(output) if output.status.success() => NAMESPACES_WORK.store(1, Ordering::Relaxed),
            Ok(output) => return Err(format!("This host doesn't allow unprivileged user namespaces, which project networks need ({}). On Ubuntu 24.04, run `agentboard setup`.", String::from_utf8_lossy(&output.stderr).trim())),
            Err(error) => return Err(format!("Couldn't run unshare: {error}")),
        }
    }
    Ok(())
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
    openconnect: Option<u32>,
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
        if let Some(entry) = locked(&self.entries).get_mut(key).filter(|entry| entry.epoch == epoch) {
            if entry.state != state {
                entry.state = state;
                entry.since = now();
            }
            entry.error = error;
        }
        self.changed.notify_all();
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

    /// Makes the supervisor start the tunnel over (or start, when none runs).
    fn restart(self: &Arc<Self>, key: &str) {
        let mut entries = locked(&self.entries);
        let Some(entry) = entries.get_mut(key) else { return };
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
        let (shared, key, epoch) = (self.clone(), key.to_string(), entry.epoch);
        std::thread::spawn(move || tunnel::supervise(shared, key, epoch));
    }

    fn new_entry(&self, state: NetworkState) -> Entry {
        Entry { epoch: self.epochs.fetch_add(1, Ordering::Relaxed), kick: 0, state, since: now(), error: None, supervising: false, openconnect: None, network: None }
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
        self.changed.notify_all();
    }
}

fn make_private_folder(folder: &Path) -> Result<(), String> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(folder).map_err(|error| format!("Couldn't create {}: {error}", folder.display()))?;
    let _ = std::fs::set_permissions(folder, std::fs::Permissions::from_mode(0o700));
    Ok(())
}

/// Ends whatever of the namespace in `folder` still runs: `openconnect`, `pasta`, the holder,
/// each only when the pid in its file is still that program.
fn stop_leftovers(folder: &Path) {
    if let Some(pid) = read_pid(&folder.join("openconnect.pid")).filter(|&pid| is_named(pid, "openconnect") && system::has_environment(pid, FOLDER_VARIABLE, &folder.to_string_lossy())) {
        terminate(pid);
    }
    if let Some(pid) = read_pid(&folder.join("pasta.pid")).filter(|&pid| is_named(pid, "pasta")) {
        terminate(pid);
    }
    if let Some(pid) = read_pid(&folder.join("holder.pid")).filter(|&pid| is_holder(pid, folder)) {
        terminate(pid);
    }
    for name in ["openconnect.pid", "pasta.pid", "holder.pid"] {
        let _ = std::fs::remove_file(folder.join(name));
    }
}

/// `unshare --user --map-root-user --net sleep infinity`, in a session of its own so it outlives
/// the thread, and the core, that started it.
fn spawn_holder(folder: &Path) -> Result<u32, String> {
    use std::os::unix::process::CommandExt;
    let mut command = std::process::Command::new(tool_or_name("unshare"));
    command.args(["--user", "--map-root-user", "--net", "sleep", "infinity"]).env(FOLDER_VARIABLE, folder).stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::piped());
    // SAFETY: setsid is async-signal-safe and touches nothing of ours.
    unsafe {
        command.pre_exec(|| {
            libc::setsid();
            Ok(())
        })
    };
    let mut child = command.spawn().map_err(|error| format!("Couldn't start unshare: {error}"))?;
    let pid = child.id();
    let ours = system::namespace_id("self", "net");
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if is_holder(pid, folder) && system::namespace_id(&pid.to_string(), "net") != ours {
            std::fs::write(folder.join("holder.pid"), pid.to_string()).map_err(|error| format!("Couldn't record the namespace's holder: {error}"))?;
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
            terminate(pid);
            return Err("Couldn't make the project's network namespace: unshare took too long.".to_string());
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

    /// The namespace of project `key`, started (and its tunnel up) if it isn't, waiting at most
    /// `patience`. `Ok(None)` for `host`. An error says why it isn't up (sign-in needed, no
    /// profile, the tunnel failed), as the user should read it.
    pub fn ensure(&self, key: &str, patience: Duration) -> Result<Option<Namespace>, String> {
        let shared = &self.shared;
        let Some(row) = shared.store.row(key)? else { return Ok(None) };
        let mode = row.network.mode;
        if mode == NetworkMode::Host {
            return Ok(None);
        }
        available(mode)?;
        // The database is the truth (a CLI in another process writes it): a running network
        // started for another mode or profile is taken down first.
        let changed = locked(&shared.entries).get(key).is_some_and(|entry| entry.network.as_ref().is_some_and(|started| *started != row.network));
        if changed {
            shared.stop(key);
        }
        let deadline = Instant::now() + patience;
        let namespace = match shared.start_holder(key) {
            Ok(namespace) => namespace,
            Err(error) => {
                eprintln!("agentboard core: project network {key}: {error}");
                shared.fail(key, &error);
                return Err(error);
            }
        };
        if mode == NetworkMode::Isolated {
            let mut entries = locked(&shared.entries);
            let entry = entries.entry(key.to_string()).or_insert_with(|| shared.new_entry(NetworkState::Up));
            entry.state = NetworkState::Up;
            entry.error = None;
            entry.network = Some(row.network.clone());
            return Ok(Some(namespace));
        }

        // The tunnel of a namespace this core didn't start (it restarted in place) is gone with
        // its supervisor: a fresh one signs in again.
        if !locked(&shared.entries).contains_key(key) {
            if let Some(pid) = read_pid(&namespace.folder.join("openconnect.pid")).filter(|&pid| is_named(pid, "openconnect") && system::has_environment(pid, FOLDER_VARIABLE, &namespace.folder.to_string_lossy())) {
                terminate(pid);
            }
        }
        let mut entries = locked(&shared.entries);
        let entry = entries.entry(key.to_string()).or_insert_with(|| shared.new_entry(NetworkState::Down));
        entry.network = Some(row.network.clone());
        if !entry.supervising && entry.state != NetworkState::NeedsAuth {
            shared.spawn_supervisor(key, entry);
        }
        loop {
            let Some(entry) = entries.get(key) else { return Err("The project's network was taken down.".to_string()) };
            match entry.state {
                NetworkState::Up => return Ok(Some(namespace)),
                NetworkState::NeedsAuth | NetworkState::Failed => return Err(entry.error.clone().unwrap_or_else(|| "The project's VPN needs you to sign in.".to_string())),
                _ => {}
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
                        (state, std::fs::metadata(folder.join("holder.pid")).and_then(|meta| meta.modified()).ok().and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok()).map_or_else(now, |elapsed| elapsed.as_secs() as i64), None)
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
        let executable = std::env::current_exe().ok()?;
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
