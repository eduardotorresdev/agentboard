//! The `vpn` mode's tunnel: the kill switch and routes set before `openconnect` (or `openvpn`)
//! starts, its command line, the retry schedule and the thread that keeps it running (`supervise`).

use std::collections::{BTreeMap, VecDeque};
use std::io::{BufRead, BufReader, Write};
use std::net::{IpAddr, ToSocketAddrs};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use super::script::{write_atomically, ScriptState};
use super::system::{self, tool_or_name};
use super::{Namespace, NetworkState, Shared, VpnAuth, VpnProfile, VpnSecret};

const FIRST_BACKOFF: Duration = Duration::from_secs(1);
pub(super) const LAST_BACKOFF: Duration = Duration::from_secs(60);
/// A tunnel that stayed up this long starts its next backoff from the beginning.
const STABLE: Duration = Duration::from_secs(30);

/// The namespace's way out through `eth0`, as pasta configured it (kept in `gateways.json`:
/// the default route is gone once the kill switch is on).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Gateways {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub v4: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub v6: Option<String>,
}

/// The gateway of the default route in `ip -j route show default`.
pub(super) fn default_gateway(json: &str) -> Option<String> {
    let routes: Vec<serde_json::Value> = serde_json::from_str(json).ok()?;
    routes.iter().find_map(|route| route.get("gateway")?.as_str().map(String::from))
}

/// The commands, run in the namespace before `openconnect`, that keep the tailnet and the VPN
/// gateway reachable through `eth0` and then remove `eth0`'s default route: until the tunnel is
/// up nothing else leaves (the kill switch); a split tunnel then puts it back (`script.rs`).
pub(super) fn routing_commands(gateways: &Gateways, servers: &[IpAddr]) -> Vec<Vec<String>> {
    let mut commands: Vec<Vec<String>> = Vec::new();
    let mut route = |family: &str, destination: String, gateway: &str| {
        commands.push(["ip", family, "route", "replace", &destination, "via", gateway, "dev", "eth0"].map(String::from).to_vec());
    };
    if let Some(gateway) = &gateways.v4 {
        route("-4", "100.64.0.0/10".into(), gateway);
    }
    if let Some(gateway) = &gateways.v6 {
        route("-6", "fd7a:115c:a1e0::/48".into(), gateway);
    }
    for server in servers {
        match (server, &gateways.v4, &gateways.v6) {
            (IpAddr::V4(address), Some(gateway), _) => route("-4", format!("{address}/32"), gateway),
            (IpAddr::V6(address), _, Some(gateway)) => route("-6", format!("{address}/128"), gateway),
            _ => {}
        }
    }
    for family in ["-4", "-6"] {
        commands.push(["ip", family, "route", "del", "default", "dev", "eth0"].map(String::from).to_vec());
    }
    commands
}

/// The host (and port) in a server as `openconnect` takes it: `vpn.example.com`,
/// `https://user@vpn.example.com:8443/group`, `[2001:db8::1]`.
pub(super) fn server_host(server: &str) -> (String, u16) {
    let rest = server.trim().split_once("://").map_or(server.trim(), |(_, rest)| rest);
    let authority = rest.split(['/', '?', '#']).next().unwrap_or(rest);
    let authority = authority.rsplit('@').next().unwrap_or(authority);
    if let Some(inner) = authority.strip_prefix('[') {
        let (host, after) = inner.split_once(']').unwrap_or((inner, ""));
        return (host.to_string(), after.strip_prefix(':').and_then(|port| port.parse().ok()).unwrap_or(443));
    }
    match authority.rsplit_once(':') {
        Some((host, port)) if !host.contains(':') => (host.to_string(), port.parse().unwrap_or(443)),
        _ => (authority.to_string(), 443),
    }
}

/// The addresses of the VPN server, looked up on the host's side (the namespace has no DNS yet).
fn resolve_server(profile: &VpnProfile) -> Result<Vec<IpAddr>, String> {
    let (host, port) = server_host(&profile.server);
    if let Ok(address) = host.parse::<IpAddr>() {
        return Ok(vec![address]);
    }
    let mut addresses: Vec<IpAddr> = (host.as_str(), port).to_socket_addrs().map_err(|error| format!("Couldn't find the VPN server {host}: {error}"))?.map(|address| address.ip()).collect();
    addresses.dedup();
    if addresses.is_empty() {
        return Err(format!("Couldn't find the VPN server {host}."));
    }
    Ok(addresses)
}

/// What is missing for this profile to sign in, as the user should read it.
pub(super) fn missing_secret(profile: &VpnProfile, secret: Option<&VpnSecret>) -> Option<String> {
    let text = secret.and_then(|secret| secret.secret.as_deref()).filter(|text| !text.is_empty());
    match profile.auth {
        VpnAuth::Password if text.is_none() => Some(format!("The VPN profile {} has no password.", profile.name)),
        VpnAuth::Cookie if text.is_none() => Some(format!("The VPN profile {} has no session cookie.", profile.name)),
        VpnAuth::Totp if text.is_none() => Some(format!("The VPN profile {} has no password.", profile.name)),
        VpnAuth::Totp if secret.and_then(|secret| secret.totp.as_deref()).is_none_or(|seed| seed.trim().is_empty()) => Some(format!("The VPN profile {} has no one-time-code seed.", profile.name)),
        _ => None,
    }
}

fn shell_quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\\''"))
}

/// The base32 seed as `openconnect` wants it, or why it can't be one.
fn clean_seed(seed: &str) -> Result<String, String> {
    let seed: String = seed.chars().filter(|c| !c.is_whitespace() && *c != '-').collect::<String>().to_ascii_uppercase();
    if seed.is_empty() || !seed.chars().all(|c| matches!(c, 'A'..='Z' | '2'..='7' | '=')) {
        return Err("The one-time-code seed isn't valid base32.".to_string());
    }
    Ok(seed)
}

/// What goes into the 0600 file `--token-secret=@<file>` reads: the seed, so it never shows in
/// a command line (`/proc/<pid>/cmdline` is readable by the user's other processes).
pub(super) fn token_file_text(secret: &VpnSecret) -> Result<String, String> {
    Ok(format!("base32:{}", clean_seed(secret.totp.as_deref().unwrap_or_default())?))
}

/// `openconnect`'s arguments and what goes to its stdin (a line: the password or the cookie).
/// `resolved` is the server's address looked up on the host, given with `--resolve`. For `totp`,
/// the seed is in `token_file` (see `token_file_text`), which the caller writes first.
pub(super) fn openconnect_arguments(profile: &VpnProfile, secret: &VpnSecret, resolved: &[IpAddr], executable: &str, token_file: &Path) -> Result<(Vec<String>, String), String> {
    if let Some(missing) = missing_secret(profile, Some(secret)) {
        return Err(missing);
    }
    let mut arguments: Vec<String> = ["--non-inter", "--protocol", &profile.protocol].map(String::from).to_vec();
    if let Some(user) = profile.username.as_deref().filter(|user| !user.is_empty()) {
        arguments.extend(["--user".to_string(), user.to_string()]);
    }
    let (host, _) = server_host(&profile.server);
    let preferred = resolved.iter().find(|address| address.is_ipv4()).or(resolved.first());
    if let (Some(address), false) = (preferred, host.parse::<IpAddr>().is_ok()) {
        arguments.push(format!("--resolve={host}:{address}"));
    }
    arguments.extend(["--script".to_string(), format!("{} network-script", shell_quote(executable))]);
    match profile.auth {
        VpnAuth::Password => arguments.push("--passwd-on-stdin".into()),
        VpnAuth::Totp => {
            arguments.push("--passwd-on-stdin".into());
            arguments.push("--token-mode=totp".into());
            token_file_text(secret)?;
            arguments.push(format!("--token-secret=@{}", token_file.display()));
        }
        VpnAuth::Cookie => arguments.push("--cookie-on-stdin".into()),
    }
    arguments.push(profile.server.trim().to_string());
    Ok((arguments, format!("{}\n", secret.secret.as_deref().unwrap_or_default())))
}

/// Whether what the VPN program wrote says the sign-in was refused (as opposed to a network
/// trouble, which is worth retrying). The programs run with `LC_ALL=C`; the Portuguese and
/// Spanish words are for a message that came in anyway.
pub(super) fn looks_like_auth_failure(stderr: &str) -> bool {
    let text = stderr.to_lowercase();
    // openconnect ends every failure of its first request with "Failed to complete
    // authentication", also when the server was never reached: that is network trouble.
    if never_reached_the_server(&text) {
        return false;
    }
    ["auth", "login", "password", "cookie", "credential", "autenticação", "autenticacao", "autenticación", "autenticacion", "senha", "contraseña", "contrasena"].iter().any(|word| text.contains(word))
}

/// Whether (lowercased) `openconnect` output says it couldn't talk to the server at all: not
/// found, refused, unreachable, or a TLS handshake that failed.
fn never_reached_the_server(text: &str) -> bool {
    ["failed to open https connection", "failed to connect to", "getaddrinfo failed", "ssl connection failure", "connection refused", "connection timed out", "network is unreachable", "no route to host"].iter().any(|word| text.contains(word))
}

/// `openvpn`'s way of saying the server refused the username or password (its output also
/// mentions "auth" in lines that are fine, such as the TLS authentication it sets up).
pub(super) fn openvpn_auth_failure(output: &str) -> bool {
    let text = output.to_lowercase();
    ["auth_failed", "auth-failure", "auth failed", "private key password"].iter().any(|word| text.contains(word))
}

const PROTOCOL_HINT: &str = "Check the profile's protocol; for an OpenVPN server, import its .ovpn.";

/// `reason` with a hint about the profile's protocol when `output` is how `openconnect` fails
/// against a server that doesn't speak the protocol asked for (an OpenVPN server answered as
/// AnyConnect: "Failed to complete authentication", a page that isn't XML, a 404).
pub(super) fn with_protocol_hint(reason: &str, output: &str) -> String {
    let text = output.to_lowercase();
    // A server that doesn't speak TLS on that port (an OpenVPN server on TCP answers a TLS
    // hello with nothing it understands) is the wrong protocol; one that isn't there is not.
    if text.contains("ssl connection failure") && !reason.contains(PROTOCOL_HINT) {
        return format!("{}. {PROTOCOL_HINT}", reason.trim_end_matches(['.', ' ']));
    }
    if never_reached_the_server(&text) {
        return reason.to_string();
    }
    let wrong = ["failed to complete authentication", "unexpected 404", "unexpected http", "unexpected result", "404 not found", "xml", "unknown protocol", "unexpected"].iter().any(|word| text.contains(word));
    if wrong && !reason.contains(PROTOCOL_HINT) {
        return format!("{}. {PROTOCOL_HINT}", reason.trim_end_matches(['.', ' ']));
    }
    reason.to_string()
}

/// The line of `lines` that says why it ended: the last one that names a failure, else the last.
/// openconnect's closing lines are generic ("Failed to open HTTPS connection to x", "Failed to
/// complete authentication"): a specific line before them ("Failed to connect to x: Connection
/// refused", "getaddrinfo failed ...") is the better answer when there is one.
pub(super) fn failure_reason(lines: &[String], program: &str) -> String {
    let names_failure = |line: &&String| {
        let lower = line.to_lowercase();
        ["fail", "error", "denied", "refused", "invalid", "unauthorized", "unable", "cannot", "timed out"].iter().any(|word| lower.contains(word))
    };
    let generic = |line: &&String| {
        let lower = line.to_lowercase();
        lower.starts_with("failed to open https connection") || lower.starts_with("failed to complete authentication") || lower.starts_with("failed to connect to host")
    };
    let named = lines.iter().rev().filter(names_failure).find(|line| !generic(line)).or_else(|| lines.iter().rev().find(names_failure));
    let line = named.or_else(|| lines.iter().rev().find(|line| !line.trim().is_empty())).map(|line| line.trim().to_string()).unwrap_or_else(|| format!("{program} ended without saying why"));
    line.chars().take(300).collect()
}

// ---- OpenVPN ----

/// A `remote` of an OpenVPN file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Remote {
    pub host: String,
    pub port: u16,
}

/// The words of a config line, without its comment; quotes group words. Empty for blank lines
/// and comments (`#` and `;` start one).
fn config_words(line: &str) -> Vec<String> {
    let line = line.trim();
    if line.is_empty() || line.starts_with('#') || line.starts_with(';') {
        return Vec::new();
    }
    let mut words = Vec::new();
    let mut current = String::new();
    let mut quote: Option<char> = None;
    for character in line.chars() {
        match (quote, character) {
            (Some(open), c) if c == open => quote = None,
            (Some(_), c) => current.push(c),
            (None, '"' | '\'') => quote = Some(character),
            (None, c) if c.is_whitespace() => {
                if !current.is_empty() {
                    words.push(std::mem::take(&mut current));
                }
            }
            (None, '#' | ';') if current.is_empty() => break,
            (None, c) => current.push(c),
        }
    }
    if !current.is_empty() {
        words.push(current);
    }
    words
}

/// The config's lines outside its inline blocks (`<ca>...</ca>`); `<connection>` blocks, which
/// hold `remote` lines of their own, count as outside.
fn outside_blocks(config: &str) -> impl Iterator<Item = (usize, &str)> {
    let mut inside: Option<String> = None;
    config.lines().enumerate().filter(move |item| {
        let trimmed = item.1.trim();
        if let Some(name) = &inside {
            if trimmed.strip_prefix("</").and_then(|rest| rest.strip_suffix('>')) == Some(name.as_str()) {
                inside = None;
            }
            return false;
        }
        if let Some(name) = trimmed.strip_prefix('<').and_then(|rest| rest.strip_suffix('>')).filter(|name| !name.starts_with('/')) {
            if name != "connection" {
                inside = Some(name.to_string());
            }
            return false;
        }
        !trimmed.starts_with("</")
    })
}

/// The servers an OpenVPN file connects to: `remote <host> [port] [proto]`, also in `<connection>` blocks.
/// The port defaults to the file's `port` line, else 1194.
pub(super) fn openvpn_remotes(config: &str) -> Vec<Remote> {
    let default_port = outside_blocks(config).find_map(|(_, line)| match config_words(line).as_slice() {
        [word, port, ..] if word == "port" => port.parse::<u16>().ok(),
        _ => None,
    });
    let mut remotes: Vec<Remote> = Vec::new();
    for (_, line) in outside_blocks(config) {
        if let [word, host, rest @ ..] = config_words(line).as_slice() {
            if word == "remote" && !host.starts_with('-') {
                let port = rest.first().and_then(|port| port.parse::<u16>().ok()).or(default_port).unwrap_or(1194);
                let remote = Remote { host: host.clone(), port };
                if !remotes.contains(&remote) {
                    remotes.push(remote);
                }
            }
        }
    }
    remotes
}

/// The addresses of every remote's host, looked up on the host's side: `host -> addresses`.
fn resolve_remotes(remotes: &[Remote]) -> Result<BTreeMap<String, Vec<IpAddr>>, String> {
    let mut resolved: BTreeMap<String, Vec<IpAddr>> = BTreeMap::new();
    let mut last_error = None;
    for remote in remotes {
        if resolved.contains_key(&remote.host) {
            continue;
        }
        if let Ok(address) = remote.host.parse::<IpAddr>() {
            resolved.insert(remote.host.clone(), vec![address]);
            continue;
        }
        match (remote.host.as_str(), remote.port).to_socket_addrs() {
            Ok(addresses) => {
                let mut addresses: Vec<IpAddr> = addresses.map(|address| address.ip()).collect();
                addresses.dedup();
                if !addresses.is_empty() {
                    resolved.insert(remote.host.clone(), addresses);
                }
            }
            Err(error) => last_error = Some(format!("Couldn't find the VPN server {}: {error}", remote.host)),
        }
    }
    if resolved.is_empty() {
        return Err(last_error.unwrap_or_else(|| "Couldn't find the VPN server.".to_string()));
    }
    Ok(resolved)
}

/// What the profile still lacks for `openvpn`: its imported file, and a password when it has a
/// username.
pub(super) fn openvpn_missing(profile: &VpnProfile, secret: &VpnSecret) -> Option<String> {
    if secret.config.as_deref().is_none_or(|config| config.trim().is_empty()) {
        return Some(format!("The VPN profile {} has no OpenVPN file. Import its .ovpn.", profile.name));
    }
    if profile.username.as_deref().is_some_and(|user| !user.is_empty()) && secret.secret.as_deref().is_none_or(str::is_empty) {
        return Some(format!("The VPN profile {} has no password.", profile.name));
    }
    None
}

/// The `auth` file's text (username, password), when the profile signs in with them.
pub(super) fn openvpn_credentials(profile: &VpnProfile, secret: &VpnSecret) -> Option<String> {
    let user = profile.username.as_deref().filter(|user| !user.is_empty())?;
    let password = secret.secret.as_deref().filter(|password| !password.is_empty())?;
    Some(format!("{user}\n{password}\n"))
}

/// Directives of an imported file that the engine owns or that would run programs or leave the
/// namespace's way of working: they are dropped.
const DROPPED_DIRECTIVES: [&str; 26] = [
    "daemon",
    "log",
    "log-append",
    "syslog",
    "writepid",
    "user",
    "group",
    "chroot",
    "up",
    "down",
    "up-restart",
    "route-up",
    "route-pre-down",
    "ipchange",
    "learn-address",
    "client-connect",
    "client-disconnect",
    "tls-verify",
    "auth-user-pass-verify",
    "plugin",
    "script-security",
    "management",
    "route-noexec",
    "ifconfig-noexec",
    "down-pre",
    "dev-node",
];

/// The file as it is run: `remote` hosts replaced by the address looked up on the host (the
/// namespace has no DNS yet), and the directives in `DROPPED_DIRECTIVES` left out.
pub(super) fn openvpn_config(config: &str, resolved: &BTreeMap<String, Vec<IpAddr>>) -> String {
    let outside: std::collections::HashSet<usize> = outside_blocks(config).map(|(index, _)| index).collect();
    let mut text = String::new();
    for (index, line) in config.lines().enumerate() {
        if outside.contains(&index) {
            let words = config_words(line);
            if let Some(first) = words.first() {
                if DROPPED_DIRECTIVES.contains(&first.as_str()) {
                    continue;
                }
                if first == "remote" && words.len() >= 2 {
                    if let Some(address) = resolved.get(&words[1]).and_then(|addresses| addresses.iter().find(|a| a.is_ipv4()).or(addresses.first())) {
                        let mut line = vec!["remote".to_string(), address.to_string()];
                        line.extend(words[2..].iter().cloned());
                        text.push_str(&line.join(" "));
                        text.push('\n');
                        continue;
                    }
                }
            }
        }
        text.push_str(line);
        text.push('\n');
    }
    text.push_str(&legacy_cipher_lines(config));
    text
}

/// openvpn 2.6 negotiates only `data-ciphers` (GCM and ChaCha20 by default): a file of an older
/// server that names a `cipher` (often AES-256-CBC) and no `data-ciphers` connects, gets its
/// routes, then fails with "negotiated cipher not allowed". Its cipher is allowed too.
pub(super) fn legacy_cipher_lines(config: &str) -> String {
    let mut cipher = None;
    for (_, line) in outside_blocks(config) {
        match config_words(line).as_slice() {
            [word, ..] if word == "data-ciphers" || word == "ncp-ciphers" => return String::new(),
            [word, value, ..] if word == "cipher" => cipher = Some(value.clone()),
            _ => {}
        }
    }
    let Some(cipher) = cipher else { return String::new() };
    let mut allowed = vec!["AES-256-GCM", "AES-128-GCM", "CHACHA20-POLY1305"];
    if !allowed.iter().any(|known| known.eq_ignore_ascii_case(&cipher)) {
        allowed.push(&cipher);
    }
    format!("data-ciphers {}\ndata-ciphers-fallback {cipher}\n", allowed.join(":"))
}

/// A line of openvpn's output that says the session can't work as configured: it would retry it
/// forever (signing in each time), so the network stops and shows it instead.
pub(super) fn openvpn_configuration_error(line: &str) -> bool {
    let lower = line.to_lowercase();
    // An option the server pushed that this openvpn doesn't know (`register-dns`, Windows only)
    // is ignored with that warning, and the connection goes on.
    if lower.contains("[push-options]") {
        return false;
    }
    ["options error", "process-push-msg-failed", "negotiated cipher not allowed", "failed to import crypto options", "cannot load certificate", "cannot load ca certificate"].iter().any(|marker| lower.contains(marker))
}

/// The last line of openvpn's output that says what went wrong, for the board.
pub(super) fn openvpn_last_error(lines: &[String]) -> Option<String> {
    lines.iter().rev().find(|line| {
        let lower = line.to_lowercase();
        lower.contains("error") || lower.contains("auth_failed") || lower.contains("negotiated cipher") || lower.contains("failed")
    }).map(|line| line.trim().chars().take(300).collect())
}

/// The tunnel device the file asks for: `tap` when it says so, else `tun`.
fn openvpn_device(config: &str) -> (&'static str, &'static str) {
    let tap = outside_blocks(config).any(|(_, line)| match config_words(line).as_slice() {
        [word, value, ..] => (word == "dev" && value.starts_with("tap")) || (word == "dev-type" && value == "tap"),
        _ => false,
    });
    if tap { ("tap0", "tap") } else { ("tun0", "tun") }
}

/// `openvpn`'s arguments, run in the namespace. The imported file is read first, and what is
/// after it wins: the engine sets the device, the credentials file, and has the script (`up`
/// and `down`) do the address and DNS from openvpn's environment (`--ifconfig-noexec`) and mark the tunnel up
/// once its routes are in (`route-up`); openvpn adds the pushed routes itself, `redirect-gateway` included
/// (`--route-noexec` would hide them from everybody: it gives the script no route at all). `--up-restart` runs
/// the scripts again when openvpn restarts itself.
pub(super) fn openvpn_arguments(folder: &Path, executable: &str, config: &str, with_credentials: bool) -> Vec<String> {
    let (device, kind) = openvpn_device(config);
    let script = format!("{} network-script", shell_quote(executable));
    let mut arguments: Vec<String> = vec!["--config".into(), folder.join("openvpn.conf").display().to_string(), "--dev".into(), device.into(), "--dev-type".into(), kind.into()];
    if with_credentials {
        arguments.extend(["--auth-user-pass".to_string(), folder.join("auth").display().to_string()]);
    }
    arguments.extend(["--auth-nocache", "--auth-retry", "none", "--script-security", "2", "--ifconfig-noexec", "--up-restart"].map(String::from));
    arguments.extend(["--up".to_string(), script.clone(), "--route-up".to_string(), script.clone(), "--down".to_string(), script]);
    arguments.extend(["--setenv".to_string(), super::FOLDER_VARIABLE.to_string(), folder.display().to_string()]);
    arguments.extend(["--writepid".to_string(), folder.join("openvpn.pid").display().to_string(), "--verb".to_string(), "3".to_string()]);
    arguments
}

/// How many attempts in a row may end without the tunnel ever being up before the network goes
/// `failed` (and stops trying until the profile changes or a user action asks again).
const MAX_FAILURES: u32 = 5;

/// What to do after an attempt that didn't end well.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Next {
    /// Try again, but not before this long.
    Wait(Duration),
    /// Stop: `failed`.
    GiveUp,
}

/// The retry policy of one project's tunnel. It lives in the entry (not in the supervisor's
/// thread), so a supervisor started again continues it instead of starting from 1 s.
///
/// - Every attempt that ends without having been up is a failure; `MAX_FAILURES` in a row end
///   in `Next::GiveUp` (`failed`, with the last error).
/// - A tunnel that was up resets the failures, and the backoff too when it stayed up `STABLE`.
/// - The wait doubles from `FIRST_BACKOFF` to `LAST_BACKOFF`.
/// - A sign-in refused is not a failure of this kind: it is `needs_auth`, with no retry.
/// - What resets it all: a changed profile or secret (`Networks::set_profile`, or a
///   fingerprint that differs when a user action starts the network), and a stopped network.
/// - A `failed` network tries once more when a user action starts it (`ensure`, `start`) and
///   `LAST_BACKOFF` has passed since it gave up (`one_more_attempt`): that one attempt either
///   brings it up or ends in `failed` again, with the quiet minute starting over.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Schedule {
    pub failures: u32,
    pub backoff: Duration,
}

impl Default for Schedule {
    fn default() -> Self {
        Schedule { failures: 0, backoff: FIRST_BACKOFF }
    }
}

impl Schedule {
    /// An attempt ended without the sign-in being refused: `was_up` if the tunnel came up in it.
    pub fn after_drop(&mut self, was_up: bool, uptime: Duration) -> Next {
        if was_up {
            self.failures = 0;
            if uptime >= STABLE {
                self.backoff = FIRST_BACKOFF;
            }
        } else {
            self.failures += 1;
            if self.failures >= MAX_FAILURES {
                return Next::GiveUp;
            }
        }
        let wait = self.backoff;
        self.backoff = (self.backoff * 2).min(LAST_BACKOFF);
        Next::Wait(wait)
    }

    /// A user action asked a `failed` network to try again: one attempt.
    pub fn one_more_attempt(&mut self) {
        self.failures = MAX_FAILURES - 1;
        self.backoff = FIRST_BACKOFF;
    }
}

enum Outcome {
    NeedsAuth(String),
    /// Can't work as configured: no retry until the profile changes.
    Failed(String),
    Dropped { was_up: bool, uptime: Duration, reason: String },
    Cancelled,
}

/// Runs and re-runs the VPN program for project `key` until its entry changes (stopped,
/// replaced), the sign-in is refused or the schedule gives up. Reports through `shared`, whose
/// entry `epoch` it belongs to.
///
/// The hard rule: an attempt starts only when the entry's `next_attempt_at` has passed, which
/// no thread but the entry's owner moves, so no number of supervisors can sign in more often
/// than the schedule says.
pub(super) fn supervise(shared: Arc<Shared>, key: String, epoch: u64) {
    loop {
        let kick = loop {
            let Some((kick, next)) = shared.turn(&key, epoch) else { return };
            if next.is_none_or(|at| at <= Instant::now()) {
                break kick;
            }
            std::thread::sleep(Duration::from_millis(100));
        };
        shared.begin_attempt(&key, epoch);
        let outcome = match prepare(&shared, &key) {
            Ok(ready) => attempt(&shared, &key, epoch, kick, ready),
            Err(Preparation::NeedsAuth(reason)) => Outcome::NeedsAuth(reason),
            Err(Preparation::Retry(reason)) => Outcome::Dropped { was_up: false, uptime: Duration::ZERO, reason },
            Err(Preparation::Failed(reason)) => {
                eprintln!("agentboard core: project network {key}: {reason}");
                shared.give_up(&key, epoch, reason);
                return;
            }
        };
        match outcome {
            Outcome::Cancelled => {
                shared.ended_attempt(&key, epoch);
                if shared.current(&key, epoch).is_none() {
                    return;
                }
                // Kicked (the profile changed): `restart` already reset the schedule.
            }
            Outcome::Failed(reason) => {
                eprintln!("agentboard core: project network {key}: {reason}");
                shared.ended_attempt(&key, epoch);
                shared.give_up(&key, epoch, reason);
                return;
            }
            Outcome::NeedsAuth(reason) => {
                eprintln!("agentboard core: project network {key}: sign-in refused: {reason}");
                shared.ended_attempt(&key, epoch);
                shared.report(&key, epoch, NetworkState::NeedsAuth, Some(reason));
                shared.finished(&key, epoch);
                return;
            }
            Outcome::Dropped { was_up, uptime, reason } => match shared.failed_attempt(&key, epoch, was_up, uptime, reason.clone()) {
                None => return,
                Some(Next::GiveUp) => {
                    eprintln!("agentboard core: project network {key}: giving up after {MAX_FAILURES} attempts that didn't connect ({reason})");
                    return;
                }
                Some(Next::Wait(wait)) => eprintln!("agentboard core: project network {key}: the VPN {} ({reason}); next attempt in {}s", if was_up { "dropped" } else { "didn't connect" }, wait.as_secs()),
            },
        }
    }
}

enum Preparation {
    /// The profile or its secret is lacking something only the user can give.
    NeedsAuth(String),
    /// Nothing a retry fixes (no profile, no program): `failed`.
    Failed(String),
    /// Trouble that may pass (the server's name didn't resolve, the namespace didn't come up): counts as an attempt that failed.
    Retry(String),
}

/// Which program runs the profile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Program {
    Openconnect,
    Openvpn,
}

impl Program {
    fn name(self) -> &'static str {
        match self {
            Program::Openconnect => "openconnect",
            Program::Openvpn => "openvpn",
        }
    }
}

struct Ready {
    namespace: Namespace,
    program: Program,
    arguments: Vec<String>,
    stdin: String,
    /// Files with secrets this attempt wrote in the namespace's folder; removed when it ends.
    files: Vec<std::path::PathBuf>,
}

/// Everything an attempt needs, read afresh (the profile may have changed): the namespace, the
/// routes of the kill switch and the command line.
fn prepare(shared: &Shared, key: &str) -> Result<Ready, Preparation> {
    let row = shared.store.row(key).map_err(Preparation::Failed)?;
    let id = row.and_then(|row| row.network.profile).ok_or_else(|| Preparation::Failed("This project's network is a VPN, but no VPN profile is chosen.".to_string()))?;
    let profile = shared.store.profile(&id).map_err(Preparation::Failed)?.ok_or_else(|| Preparation::Failed(format!("The VPN profile {id} isn't known on this host.")))?;
    let secret = shared.store.secret(&id).map_err(Preparation::Failed)?;
    super::tunnel_available(&profile.protocol).map_err(Preparation::Failed)?;
    let executable = system::helper_executable().map_err(Preparation::Failed)?;
    let secret = secret.unwrap_or_default();
    if profile.protocol == "openvpn" {
        return prepare_openvpn(shared, key, &profile, &secret, &executable.to_string_lossy());
    }
    if let Some(missing) = missing_secret(&profile, Some(&secret)) {
        return Err(Preparation::NeedsAuth(missing));
    }
    let servers = resolve_server(&profile).map_err(Preparation::Retry)?;
    let namespace = shared.start_holder(key).map_err(Preparation::Retry)?;
    let token_file = namespace.folder.join("token");
    let (arguments, stdin) = openconnect_arguments(&profile, &secret, &servers, &executable.to_string_lossy(), &token_file).map_err(Preparation::NeedsAuth)?;
    let mut files = Vec::new();
    if profile.auth == VpnAuth::Totp {
        write_private(&token_file, &token_file_text(&secret).map_err(Preparation::NeedsAuth)?).map_err(|error| Preparation::Failed(format!("Couldn't write the one-time-code seed: {error}")))?;
        files.push(token_file);
    }
    block_the_way_out(&namespace, &servers);
    Ok(Ready { namespace, program: Program::Openconnect, arguments, stdin, files })
}

fn prepare_openvpn(shared: &Shared, key: &str, profile: &VpnProfile, secret: &VpnSecret, executable: &str) -> Result<Ready, Preparation> {
    if let Some(missing) = openvpn_missing(profile, secret) {
        return Err(Preparation::NeedsAuth(missing));
    }
    let config = secret.config.as_deref().unwrap_or_default();
    let remotes = openvpn_remotes(config);
    if remotes.is_empty() {
        return Err(Preparation::Failed(format!("The OpenVPN file of the VPN profile {} has no remote server.", profile.name)));
    }
    let resolved = resolve_remotes(&remotes).map_err(Preparation::Retry)?;
    let namespace = shared.start_holder(key).map_err(Preparation::Retry)?;
    let conf_file = namespace.folder.join("openvpn.conf");
    let auth_file = namespace.folder.join("auth");
    let mut files = vec![conf_file.clone(), auth_file.clone()];
    let credentials = openvpn_credentials(profile, secret);
    let clean_up = |files: &[std::path::PathBuf]| files.iter().for_each(|file| drop(std::fs::remove_file(file)));
    if let Err(error) = write_private(&conf_file, &openvpn_config(config, &resolved)) {
        clean_up(&files);
        return Err(Preparation::Failed(format!("Couldn't write the OpenVPN file: {error}")));
    }
    if let Some(text) = &credentials {
        if let Err(error) = write_private(&auth_file, text) {
            clean_up(&files);
            return Err(Preparation::Failed(format!("Couldn't write the OpenVPN credentials: {error}")));
        }
    } else {
        files.pop();
    }
    let arguments = openvpn_arguments(&namespace.folder, executable, config, credentials.is_some());
    let servers: Vec<IpAddr> = resolved.values().flatten().copied().collect();
    block_the_way_out(&namespace, &servers);
    Ok(Ready { namespace, program: Program::Openvpn, arguments, stdin: String::new(), files })
}

/// Routes the servers and the tailnet through `eth0` and takes `eth0`'s default route away.
fn block_the_way_out(namespace: &Namespace, servers: &[IpAddr]) {
    let gateways: Gateways = std::fs::read(namespace.folder.join("gateways.json")).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
    for command in routing_commands(&gateways, servers) {
        // Adding a route can fail for a family the host doesn't have; deleting a default that is
        // already gone fails too. The VPN program says what matters.
        let _ = namespace.run(&command);
    }
}

/// Writes `text` to `file`, readable by this user only from the first byte.
fn write_private(file: &Path, text: &str) -> std::io::Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    let _ = std::fs::remove_file(file);
    let mut handle = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(file)?;
    handle.write_all(text.as_bytes())
}

/// What the VPN program printed last, to say why it ended.
#[derive(Default)]
struct Output {
    stdout: VecDeque<String>,
    stderr: VecDeque<String>,
}

fn collect(stream: impl std::io::Read + Send + 'static, output: Arc<Mutex<Output>>, errors: bool, log: Option<PathBuf>) {
    std::thread::spawn(move || {
        let mut log = log.and_then(|path| std::fs::OpenOptions::new().create(true).append(true).mode(0o600).open(path).ok());
        for line in BufReader::new(stream).lines().map_while(Result::ok) {
            if let Some(file) = log.as_mut() {
                let _ = writeln!(file, "{line}");
            }
            let mut output = output.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            let lines = if errors { &mut output.stderr } else { &mut output.stdout };
            if lines.len() == 60 {
                lines.pop_front();
            }
            lines.push_back(line);
        }
    });
}

/// The environment the VPN programs run with: English messages, so that what they print can be
/// told apart (`looks_like_auth_failure`) whatever the host's language.
pub(super) fn english(command: &mut Command) {
    command.env("LC_ALL", "C").env("LANG", "C").env("LANGUAGE", "");
    // A proxy of the host (often on its loopback) is out of reach inside the namespace.
    for name in ["http_proxy", "https_proxy", "all_proxy", "no_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"] {
        command.env_remove(name);
    }
}

fn attempt(shared: &Shared, key: &str, epoch: u64, kick: u64, ready: Ready) -> Outcome {
    let folder = &ready.namespace.folder;
    let state_file = folder.join("state.json");
    let started = system::now();
    shared.write_state(folder, NetworkState::Connecting, None);
    let program = ready.program;

    let mut command = Command::new(&ready.namespace.enter()[0]);
    command.args(&ready.namespace.enter()[1..]).arg(tool_or_name(program.name())).args(&ready.arguments);
    english(&mut command);
    command.env(super::FOLDER_VARIABLE, folder).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
    let pid_file = folder.join(format!("{}.pid", program.name()));
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(error) => {
            remove_files(&ready.files);
            return Outcome::Dropped { was_up: false, uptime: Duration::ZERO, reason: format!("Couldn't start {}: {error}", program.name()) };
        }
    };
    // nsenter execs the program, so this is its pid.
    let pid = child.id();
    let _ = std::fs::write(&pid_file, pid.to_string());
    shared.set_openconnect(key, epoch, Some(pid));
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(ready.stdin.as_bytes());
    }
    let output = Arc::new(Mutex::new(Output::default()));
    // What the program says, for the user to read when it fails (`<folder>/<program>.log`, the
    // last run's; credentials go on stdin or in a file, never in its output).
    let log = folder.join(format!("{}.log", program.name()));
    let _ = std::fs::remove_file(&log);
    if let Some(stdout) = child.stdout.take() {
        collect(stdout, output.clone(), false, Some(log.clone()));
    }
    if let Some(stderr) = child.stderr.take() {
        collect(stderr, output.clone(), true, Some(log));
    }
    let mut shown_error: Option<String> = None;

    let mut up_since: Option<Instant> = None;
    let mut currently_up = false;
    let outcome = loop {
        if shared.current(key, epoch) != Some(kick) {
            system::terminate(pid);
            let _ = child.wait();
            break Outcome::Cancelled;
        }
        // The scripts of the VPN program keep `state.json`: `up` when the tunnel has its routes, `down`
        // when it lets them go (openvpn restarts itself in place when the server goes away, with its
        // process still running). The network follows it both ways.
        if let Some(state) = std::fs::read(&state_file).ok().and_then(|bytes| serde_json::from_slice::<ScriptState>(&bytes).ok()).filter(|state| state.since >= started) {
            if state.state == "up" && !currently_up {
                currently_up = true;
                up_since.get_or_insert_with(Instant::now);
                shared.report(key, epoch, NetworkState::Up, None);
            } else if state.state != "up" && currently_up {
                currently_up = false;
                shared.report(key, epoch, NetworkState::Connecting, None);
            }
        }
        match child.try_wait() {
            Ok(Some(status)) => {
                std::thread::sleep(Duration::from_millis(50));
                let output = output.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
                // openvpn logs to stdout; openconnect's own errors are on stderr (its stdout is chatter).
                let stderr: Vec<String> = if program == Program::Openvpn { output.stdout.iter().chain(output.stderr.iter()).cloned().collect() } else { output.stderr.iter().cloned().collect() };
                let all: Vec<String> = output.stdout.iter().chain(output.stderr.iter()).cloned().collect();
                let reason = if program == Program::Openconnect || stderr.is_empty() { failure_reason(&all, program.name()) } else { failure_reason(&stderr, program.name()) };
                let reason = if status.success() && up_since.is_some() { "the connection ended".to_string() } else { reason };
                let text = stderr.join("\n");
                // openconnect says "Failed to connect to ..." on its stdout (progress), so what it printed in all tells whether the server was reached.
                let everything = all.join("\n");
                // openvpn ends with status 0 when it stops itself on AUTH_FAILED ("SIGTERM[soft,auth-failure]"),
                // so its sign-in refusal is read from what it printed, not from its status.
                if program == Program::Openvpn && openvpn_auth_failure(&text) {
                    break Outcome::NeedsAuth("The OpenVPN server refused the username or password (AUTH_FAILED).".to_string());
                }
                if up_since.is_none() && !status.success() && program == Program::Openconnect && !never_reached_the_server(&everything.to_lowercase()) && looks_like_auth_failure(&text) {
                    break Outcome::NeedsAuth(with_protocol_hint(&reason, &everything));
                }
                let reason = if up_since.is_none() && program == Program::Openconnect { with_protocol_hint(&reason, &everything) } else { reason };
                break Outcome::Dropped { was_up: up_since.is_some(), uptime: up_since.map(|since| since.elapsed()).unwrap_or_default(), reason };
            }
            Ok(None) => {
                if program == Program::Openvpn && !currently_up {
                    let lines: Vec<String> = output.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).stdout.iter().cloned().collect();
                    if let Some(line) = lines.iter().find(|line| openvpn_configuration_error(line)) {
                        let reason = format!("The VPN can't connect as configured: {}", line.trim().chars().take(300).collect::<String>());
                        system::terminate(pid);
                        let _ = child.wait();
                        break Outcome::Failed(reason);
                    }
                    // While it keeps trying, the board sees why.
                    let last = openvpn_last_error(&lines);
                    if last.is_some() && last != shown_error {
                        shown_error = last.clone();
                        shared.report(key, epoch, NetworkState::Connecting, last);
                    }
                }
                std::thread::sleep(Duration::from_millis(150))
            }
            Err(error) => break Outcome::Dropped { was_up: up_since.is_some(), uptime: Duration::ZERO, reason: error.to_string() },
        }
    };
    shared.set_openconnect(key, epoch, None);
    let _ = std::fs::remove_file(&pid_file);
    remove_files(&ready.files);
    shared.write_state(folder, NetworkState::Down, None);
    let _ = write_atomically(&folder.join("resolv.conf"), super::files::WAITING_RESOLV);
    outcome
}

fn remove_files(files: &[std::path::PathBuf]) {
    for file in files {
        let _ = std::fs::remove_file(file);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn profile(auth: VpnAuth) -> VpnProfile {
        VpnProfile { id: "office".into(), name: "Office".into(), server: "https://vpn.example.com/group".into(), protocol: "anyconnect".into(), username: Some("me".into()), auth }
    }

    #[test]
    fn password_profiles_read_the_password_from_stdin() {
        let secret = VpnSecret { secret: Some("hunter2".into()), totp: None, config: None };
        let (arguments, stdin) = openconnect_arguments(&profile(VpnAuth::Password), &secret, &["203.0.113.9".parse().unwrap()], "/opt/agent board/agentboard", Path::new("/data/token")).unwrap();
        assert_eq!(
            arguments,
            [
                "--non-inter",
                "--protocol",
                "anyconnect",
                "--user",
                "me",
                "--resolve=vpn.example.com:203.0.113.9",
                "--script",
                "'/opt/agent board/agentboard' network-script",
                "--passwd-on-stdin",
                "https://vpn.example.com/group"
            ]
        );
        assert_eq!(stdin, "hunter2\n");
    }

    #[test]
    fn totp_profiles_give_openconnect_the_seed() {
        let secret = VpnSecret { secret: Some("pw".into()), totp: Some("jbsw y3dp-ehpk 3pxp".into()), config: None };
        let (arguments, stdin) = openconnect_arguments(&profile(VpnAuth::Totp), &secret, &[], "/bin/agentboard", Path::new("/data/token")).unwrap();
        assert!(arguments.contains(&"--passwd-on-stdin".to_string()));
        assert!(arguments.contains(&"--token-mode=totp".to_string()));
        assert!(arguments.contains(&"--token-secret=@/data/token".to_string()));
        assert!(!arguments.iter().any(|argument| argument.contains("JBSWY3DPEHPK3PXP")), "the seed stays out of the command line");
        assert_eq!(token_file_text(&secret).unwrap(), "base32:JBSWY3DPEHPK3PXP");
        assert!(!arguments.iter().any(|argument| argument.starts_with("--resolve")), "nothing resolved, nothing pinned");
        assert_eq!(stdin, "pw\n");
        let bad = VpnSecret { secret: Some("pw".into()), totp: Some("not base32!".into()), config: None };
        assert!(openconnect_arguments(&profile(VpnAuth::Totp), &bad, &[], "/bin/agentboard", Path::new("/data/token")).is_err());
    }

    #[test]
    fn cookie_profiles_send_the_cookie_and_an_ip_server_is_not_pinned() {
        let mut cookie = profile(VpnAuth::Cookie);
        cookie.server = "198.51.100.4".into();
        cookie.username = None;
        let (arguments, stdin) = openconnect_arguments(&cookie, &VpnSecret { secret: Some("COOKIE=1".into()), totp: None, config: None }, &["198.51.100.4".parse().unwrap()], "/bin/agentboard", Path::new("/t")).unwrap();
        assert!(arguments.contains(&"--cookie-on-stdin".to_string()));
        assert!(!arguments.contains(&"--user".to_string()) && !arguments.iter().any(|argument| argument.starts_with("--resolve")));
        assert_eq!(arguments.last().unwrap(), "198.51.100.4");
        assert_eq!(stdin, "COOKIE=1\n");
    }

    #[test]
    fn a_missing_secret_says_what_is_missing() {
        assert!(openconnect_arguments(&profile(VpnAuth::Password), &VpnSecret::default(), &[], "/bin/a", Path::new("/t")).unwrap_err().contains("no password"));
        assert!(missing_secret(&profile(VpnAuth::Totp), Some(&VpnSecret { secret: Some("pw".into()), totp: None , config: None })).unwrap().contains("seed"));
        assert!(missing_secret(&profile(VpnAuth::Cookie), None).unwrap().contains("cookie"));
        assert_eq!(missing_secret(&profile(VpnAuth::Password), Some(&VpnSecret { secret: Some("x".into()), totp: None , config: None })), None);
    }

    #[test]
    fn servers_name_their_host_and_port() {
        assert_eq!(server_host("vpn.example.com"), ("vpn.example.com".into(), 443));
        assert_eq!(server_host("https://me@vpn.example.com:8443/group?x=1"), ("vpn.example.com".into(), 8443));
        assert_eq!(server_host("[2001:db8::1]:4443"), ("2001:db8::1".into(), 4443));
        assert_eq!(server_host("2001:db8::1"), ("2001:db8::1".into(), 443));
    }

    #[test]
    fn auth_failures_are_told_from_network_trouble() {
        assert!(looks_like_auth_failure("Failed to complete authentication"));
        assert!(looks_like_auth_failure("fgets (stdin): Inappropriate ioctl for device\nLogin failed."));
        assert!(looks_like_auth_failure("Invalid Cookie"));
        assert!(!looks_like_auth_failure("Failed to open HTTPS connection to vpn.example.com\nFailed to connect to host"));
        let lines = ["Connected to 1.2.3.4:443".to_string(), "Failed to open HTTPS connection to x".to_string(), "".to_string()];
        assert_eq!(failure_reason(&lines, "openconnect"), "Failed to open HTTPS connection to x");
        assert_eq!(failure_reason(&[], "openconnect"), "openconnect ended without saying why");
    }

    #[test]
    fn the_kill_switch_routes_the_way_out_then_drops_the_default() {
        let gateways = Gateways { v4: Some("192.0.2.1".into()), v6: None };
        let commands: Vec<String> = routing_commands(&gateways, &["203.0.113.9".parse().unwrap(), "2001:db8::9".parse().unwrap()]).iter().map(|command| command.join(" ")).collect();
        assert_eq!(
            commands,
            [
                "ip -4 route replace 100.64.0.0/10 via 192.0.2.1 dev eth0",
                "ip -4 route replace 203.0.113.9/32 via 192.0.2.1 dev eth0",
                "ip -4 route del default dev eth0",
                "ip -6 route del default dev eth0"
            ]
        );
        let both = Gateways { v4: Some("192.0.2.1".into()), v6: Some("fe80::1".into()) };
        let commands: Vec<String> = routing_commands(&both, &["2001:db8::9".parse().unwrap()]).iter().map(|command| command.join(" ")).collect();
        assert!(commands.contains(&"ip -6 route replace fd7a:115c:a1e0::/48 via fe80::1 dev eth0".to_string()));
        assert!(commands.contains(&"ip -6 route replace 2001:db8::9/128 via fe80::1 dev eth0".to_string()));
        let default_at = commands.iter().position(|command| command.contains("del default")).unwrap();
        assert!(commands[..default_at].iter().all(|command| command.contains("replace")), "routes first, then the default goes");
    }

    #[test]
    fn the_gateway_comes_from_the_default_route() {
        assert_eq!(default_gateway(r#"[{"dst":"default","gateway":"192.0.2.1","dev":"eth0"}]"#), Some("192.0.2.1".into()));
        assert_eq!(default_gateway("[]"), None);
        assert_eq!(default_gateway("nonsense"), None);
    }

    #[test]
    fn auth_failures_are_told_in_other_languages_too() {
        assert!(looks_like_auth_failure("Falha ao completar autentica\u{e7}\u{e3}o"));
        assert!(looks_like_auth_failure("Falha na autenticacao"));
        assert!(looks_like_auth_failure("Senha incorreta"));
        assert!(looks_like_auth_failure("Error de autenticaci\u{f3}n"));
        assert!(looks_like_auth_failure("Contrase\u{f1}a no v\u{e1}lida"));
        assert!(!looks_like_auth_failure("Falha ao abrir a conex\u{e3}o HTTPS com vpn.example.com"));
    }

    #[test]
    fn openvpn_auth_failures_are_told_from_its_chatter() {
        let chatter = "Control Channel Authentication: tls-auth using INLINE static key\nTLS Error: TLS key negotiation failed to occur within 60 seconds";
        assert!(!openvpn_auth_failure(chatter));
        assert!(openvpn_auth_failure("AUTH: Received control message: AUTH_FAILED\nSIGTERM[soft,auth-failure] received, process exiting"));
        assert!(openvpn_auth_failure("Enter Private Key Password:\nOptions error: private key password verification failed"));
    }

    #[test]
    fn a_wrong_protocol_gets_a_hint_and_a_wrong_password_does_not() {
        let hint = "Check the profile's protocol; for an OpenVPN server, import its .ovpn.";
        let wrong = with_protocol_hint("Failed to complete authentication", "Failed to complete authentication");
        assert_eq!(wrong, format!("Failed to complete authentication. {hint}"));
        assert!(with_protocol_hint("Unexpected 404 result from server", "Unexpected 404 result from server").ends_with(hint));
        assert!(with_protocol_hint("XML response has no auth node", "XML response has no auth node").ends_with(hint));
        assert_eq!(with_protocol_hint("Login failed.", "Login failed."), "Login failed.");
        assert_eq!(with_protocol_hint("Failed to connect to host", "Failed to connect to host"), "Failed to connect to host");
        assert_eq!(with_protocol_hint(&wrong, "Failed to complete authentication"), wrong, "never twice");
    }

    #[test]
    fn the_programs_run_in_english() {
        let mut command = Command::new("true");
        english(&mut command);
        let env: std::collections::HashMap<_, _> = command.get_envs().map(|(name, value)| (name.to_string_lossy().into_owned(), value.map(|value| value.to_string_lossy().into_owned()))).collect();
        assert_eq!(env["LC_ALL"].as_deref(), Some("C"));
        assert_eq!(env["LANG"].as_deref(), Some("C"));
        assert_eq!(env["LANGUAGE"].as_deref(), Some(""));
    }

    #[test]
    fn the_schedule_backs_off_and_gives_up_after_five_failures() {
        let mut schedule = Schedule::default();
        let waits: Vec<Next> = (0..5).map(|_| schedule.after_drop(false, Duration::ZERO)).collect();
        assert_eq!(waits, [Next::Wait(Duration::from_secs(1)), Next::Wait(Duration::from_secs(2)), Next::Wait(Duration::from_secs(4)), Next::Wait(Duration::from_secs(8)), Next::GiveUp]);
        // A user action asks once more: one attempt, then it gives up again.
        schedule.one_more_attempt();
        assert_eq!(schedule.after_drop(false, Duration::ZERO), Next::GiveUp);
    }

    #[test]
    fn a_tunnel_that_was_up_resets_the_failures_and_a_stable_one_the_backoff() {
        let mut schedule = Schedule::default();
        for _ in 0..4 {
            schedule.after_drop(false, Duration::ZERO);
        }
        assert_eq!(schedule.after_drop(true, Duration::from_secs(2)), Next::Wait(Duration::from_secs(16)), "up briefly: failures reset, backoff keeps growing");
        assert_eq!(schedule.failures, 0);
        assert_eq!(schedule.after_drop(true, Duration::from_secs(40)), Next::Wait(Duration::from_secs(1)), "up for long: starts over");
    }

    const OVPN: &str = "client\ndev tun\nproto udp\nport 1195\nremote vpn.example.com\nremote 203.0.113.7 443 tcp # backup\n;remote ignored.example.com\nverb 3\nauth-user-pass\ndaemon\nup /opt/evil\nscript-security 3\n<ca>\n-----BEGIN CERTIFICATE-----\nremote not-a-remote.example.com\n-----END CERTIFICATE-----\n</ca>\n<connection>\nremote second.example.com 1194 udp\n</connection>\n";

    #[test]
    fn remotes_come_from_the_file_and_its_connection_blocks_but_not_from_inline_keys() {
        assert_eq!(
            openvpn_remotes(OVPN),
            [
                Remote { host: "vpn.example.com".into(), port: 1195 },
                Remote { host: "203.0.113.7".into(), port: 443 },
                Remote { host: "second.example.com".into(), port: 1194 }
            ]
        );
        assert_eq!(openvpn_remotes("client\nremote vpn.example.com\n"), [Remote { host: "vpn.example.com".into(), port: 1194 }]);
        assert!(openvpn_remotes("client\n").is_empty());
    }

    #[test]
    fn the_file_is_run_with_addresses_for_names_and_without_what_the_engine_owns() {
        let mut resolved = BTreeMap::new();
        resolved.insert("vpn.example.com".to_string(), vec!["2001:db8::1".parse().unwrap(), "198.51.100.5".parse().unwrap()]);
        let text = openvpn_config(OVPN, &resolved);
        assert!(text.contains("remote 198.51.100.5\n"), "names become the host's lookup, IPv4 first: {text}");
        assert!(text.contains("remote 203.0.113.7 443 tcp"), "{text}");
        assert!(text.contains("remote second.example.com 1194 udp"), "unresolved names stay as they are");
        assert!(text.contains("remote not-a-remote.example.com"), "inline blocks are not touched");
        for dropped in ["daemon", "up /opt/evil", "script-security"] {
            assert!(!text.contains(dropped), "{dropped} stays out: {text}");
        }
        assert!(text.contains("auth-user-pass\n") && text.contains("client\n"));
    }

    #[test]
    fn openvpn_runs_with_the_script_the_device_and_the_credentials() {
        let arguments = openvpn_arguments(Path::new("/data/networks/ab"), "/opt/agent board/agentboard", "client\ndev tun\n", true);
        assert_eq!(
            arguments,
            [
                "--config",
                "/data/networks/ab/openvpn.conf",
                "--dev",
                "tun0",
                "--dev-type",
                "tun",
                "--auth-user-pass",
                "/data/networks/ab/auth",
                "--auth-nocache",
                "--auth-retry",
                "none",
                "--script-security",
                "2",
                "--ifconfig-noexec",
                "--up-restart",
                "--up",
                "'/opt/agent board/agentboard' network-script",
                "--route-up",
                "'/opt/agent board/agentboard' network-script",
                "--down",
                "'/opt/agent board/agentboard' network-script",
                "--setenv",
                "AGENTBOARD_NETWORK_FOLDER",
                "/data/networks/ab",
                "--writepid",
                "/data/networks/ab/openvpn.pid",
                "--verb",
                "3"
            ]
        );
        let without = openvpn_arguments(Path::new("/f"), "/bin/a", "dev tap\n", false);
        assert!(!without.contains(&"--auth-user-pass".to_string()));
        assert_eq!(&without[2..6], ["--dev", "tap0", "--dev-type", "tap"], "the file's tap is kept");
    }

    #[test]
    fn a_server_that_was_never_reached_is_network_trouble_not_a_refused_sign_in() {
        // What openconnect 9 prints (stderr), as seen against a closed port, an unknown name and an OpenVPN server on TCP.
        let refused = ["Failed to connect to 10.99.0.2:9999: Connection refused", "Failed to connect to host 10.99.0.2", "Failed to open HTTPS connection to 10.99.0.2", "Failed to complete authentication"].join("\n");
        let unknown = ["getaddrinfo failed for host 'vpn.invalid': Name or service not known", "Failed to open HTTPS connection to vpn.invalid", "Failed to complete authentication"].join("\n");
        let tls = ["SSL connection failure: Error in the pull function.", "Failed to open HTTPS connection to vpn.test", "Failed to complete authentication"].join("\n");
        for text in [&refused, &unknown, &tls] {
            assert!(!looks_like_auth_failure(text), "{text}");
        }
        let lines = |text: &str| text.lines().map(String::from).collect::<Vec<_>>();
        assert_eq!(failure_reason(&lines(&refused), "openconnect"), "Failed to connect to 10.99.0.2:9999: Connection refused");
        assert!(failure_reason(&lines(&unknown), "openconnect").starts_with("getaddrinfo failed"));
        // Only a TLS handshake that fails says the other end isn't speaking AnyConnect.
        assert_eq!(with_protocol_hint("Failed to connect to 10.99.0.2:9999: Connection refused", &refused), "Failed to connect to 10.99.0.2:9999: Connection refused");
        assert!(with_protocol_hint("SSL connection failure: Error in the pull function.", &tls).ends_with(PROTOCOL_HINT));
        // A wrong password still is one.
        assert!(looks_like_auth_failure("Login failed.\nFailed to complete authentication"));
    }

    #[test]
    fn openvpn_wants_its_file_and_a_password_for_a_username() {
        let with_file = VpnSecret { secret: Some("pw".into()), totp: None, config: Some("client\nremote a 1\n".into()) };
        let mut profile = profile(VpnAuth::Password);
        profile.protocol = "openvpn".into();
        assert_eq!(openvpn_missing(&profile, &with_file), None);
        assert_eq!(openvpn_credentials(&profile, &with_file).as_deref(), Some("me\npw\n"));
        assert!(openvpn_missing(&profile, &VpnSecret::default()).unwrap().contains("OpenVPN file"));
        assert!(openvpn_missing(&profile, &VpnSecret { secret: None, ..with_file.clone() }).unwrap().contains("no password"));
        profile.username = None;
        assert_eq!(openvpn_missing(&profile, &VpnSecret { secret: None, ..with_file.clone() }), None, "a certificate alone signs in");
        assert_eq!(openvpn_credentials(&profile, &with_file), None);
    }

    #[test]
    fn a_legacy_cipher_is_allowed_unless_the_file_says_which() {
        let config = "client\ncipher AES-256-CBC\nremote vpn.example.com 1194\n<ca>\ncipher NOT-THIS\n</ca>\n";
        assert_eq!(legacy_cipher_lines(config), "data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305:AES-256-CBC\ndata-ciphers-fallback AES-256-CBC\n");
        assert!(openvpn_config(config, &BTreeMap::new()).ends_with("data-ciphers-fallback AES-256-CBC\n"));
        assert_eq!(legacy_cipher_lines("cipher AES-256-CBC\ndata-ciphers AES-256-CBC\n"), "");
        assert_eq!(legacy_cipher_lines("client\n"), "");
        assert_eq!(legacy_cipher_lines("cipher AES-256-GCM\n"), "data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305\ndata-ciphers-fallback AES-256-GCM\n");
    }

    #[test]
    fn openvpn_configuration_errors_stop_and_say_why() {
        let lines: Vec<String> = [
            "PUSH: Received control message: 'PUSH_REPLY,route 10.0.0.0'",
            "Error: negotiated cipher not allowed - AES-256-CBC not in AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305",
            "OPTIONS ERROR: failed to import crypto options",
            "SIGUSR1[soft,process-push-msg-failed] received, process restarting",
            "Restart pause, 256 second(s)",
        ].map(String::from).to_vec();
        assert!(lines.iter().any(|line| openvpn_configuration_error(line)));
        assert!(!openvpn_configuration_error("TLS Error: TLS key negotiation failed to occur within 60 seconds"));
        assert!(!openvpn_configuration_error("Options error: Unrecognized option or missing or extra parameter(s) in [PUSH-OPTIONS]:5: register-dns (2.6.19)"), "a pushed option openvpn ignores");
        assert_eq!(openvpn_last_error(&lines).as_deref(), Some("SIGUSR1[soft,process-push-msg-failed] received, process restarting"));
    }
}
