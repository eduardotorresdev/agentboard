//! A project's own network on a Linux host (docs/project-network.md): a user and network
//! namespace per project that asks for one, `pasta` for its way out, and for `vpn` an
//! `openconnect` tunnel that is its only default route. Git, agents, runners and terminals of
//! the project run in it; the core, the host's other projects and Tailscale keep the host's.
//!
//! This file is the shared API (types and entry points); the engine fills it in.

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
        todo!()
    }
}

/// Whether this machine can give projects networks of their own (Linux, `unshare`, `nsenter`,
/// `pasta`, `ip`, a usable `/dev/net/tun`; `openconnect` for `vpn`), and if not, why.
pub fn available(mode: NetworkMode) -> Result<(), String> {
    let _ = mode;
    todo!()
}

/// The host's project networks: profiles, which project uses which, and the namespaces running.
/// One per core; every method is safe from any thread.
pub struct Networks {
    data_folder: PathBuf,
}

/// The core's one `Networks`, over `runtime::data_folder::url()`.
pub fn shared() -> &'static Networks {
    todo!()
}

impl Networks {
    pub fn new(data_folder: &Path) -> Networks {
        Networks { data_folder: data_folder.to_path_buf() }
    }

    /// Keeps `profile` (and its secret when given; `None` keeps the one already here) and
    /// restarts the tunnels that use it.
    pub fn set_profile(&self, profile: VpnProfile, secret: Option<VpnSecret>) -> Result<(), String> {
        let _ = (profile, secret, &self.data_folder);
        todo!()
    }

    /// Forgets a profile and its secret; projects on it go `down`.
    pub fn remove_profile(&self, id: &str) -> Result<(), String> {
        let _ = id;
        todo!()
    }

    /// Records the network of the project known by `key` (normalized origin, or folder), and of
    /// its clone at `repository` when there is one yet. Brings a namespace down when the mode
    /// becomes `host`.
    pub fn set_project(&self, key: &str, repository: Option<&Path>, network: ProjectNetwork) -> Result<(), String> {
        let _ = (key, repository, network);
        todo!()
    }

    /// The network recorded for the project whose clone (or worktree of it) is `folder`.
    pub fn for_folder(&self, folder: &Path) -> Option<(String, ProjectNetwork)> {
        let _ = folder;
        todo!()
    }

    /// The namespace of project `key`, started (and its tunnel up) if it isn't, waiting at most
    /// `patience`. `Ok(None)` for `host`. An error says why it isn't up (sign-in needed, no
    /// profile, the tunnel failed), as the user should read it.
    pub fn ensure(&self, key: &str, patience: std::time::Duration) -> Result<Option<Namespace>, String> {
        let _ = (key, patience);
        todo!()
    }

    /// Every project's network here, for `network.status`.
    pub fn statuses(&self) -> Vec<NetworkStatus> {
        todo!()
    }

    /// A connection to `127.0.0.1:port` inside whichever running namespace listens on it, for a
    /// board's tunnel to a runner's localhost: one end of a Unix socket pair whose other end a
    /// helper inside the namespace (`agentboard network-connect <port>`) splices to the port.
    pub fn dial_loopback(&self, port: u16) -> Option<std::os::unix::net::UnixStream> {
        let _ = port;
        todo!()
    }

    /// Ends every namespace (the core is leaving for good, not restarting in place).
    pub fn shutdown(&self) {
        todo!()
    }
}

/// `agentboard network-script`: openconnect's `--script`, run inside the namespace with
/// openconnect's environment (`reason`, `TUNDEV`, `VPNGATEWAY`, `INTERNAL_IP4_*`,
/// `CISCO_SPLIT_INC_*`, ...) and `AGENTBOARD_NETWORK_FOLDER`. Sets the tunnel's address,
/// routes (kill switch, tailnet through `eth0`) and DNS files. Returns the exit status.
pub fn script_main() -> i32 {
    todo!()
}

/// `agentboard network-connect <port>`: inside a namespace, connects to `127.0.0.1:<port>` and
/// splices it with stdin/stdout. Returns the exit status.
pub fn connect_main(port: u16) -> i32 {
    let _ = port;
    todo!()
}
