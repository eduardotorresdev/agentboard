//! The `vpn` mode's tunnel: the kill switch and routes set before `openconnect` starts, its
//! command line, and the thread that keeps it running (`supervise`).

use std::collections::VecDeque;
use std::io::{BufRead, BufReader, Write};
use std::net::{IpAddr, ToSocketAddrs};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use super::script::{write_atomically, ScriptState};
use super::system::{self, tool_or_name};
use super::{Namespace, NetworkState, Shared, VpnAuth, VpnProfile, VpnSecret};

const FIRST_BACKOFF: Duration = Duration::from_secs(1);
const LAST_BACKOFF: Duration = Duration::from_secs(60);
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
/// gateway reachable through `eth0` and then remove `eth0`'s default route: from then on the
/// only way to the rest of the world is the tunnel (the kill switch).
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

/// Whether what `openconnect` wrote to stderr says the sign-in was refused (as opposed to a
/// network trouble, which is worth retrying).
pub(super) fn looks_like_auth_failure(stderr: &str) -> bool {
    let text = stderr.to_lowercase();
    ["auth", "login", "password", "cookie", "credential"].iter().any(|word| text.contains(word))
}

/// The line of `lines` that says why it ended: the last one that names a failure, else the last.
pub(super) fn failure_reason(lines: &[String]) -> String {
    let named = lines.iter().rev().find(|line| {
        let lower = line.to_lowercase();
        ["fail", "error", "denied", "refused", "invalid", "unauthorized", "unable", "cannot", "timed out"].iter().any(|word| lower.contains(word))
    });
    let line = named.or_else(|| lines.iter().rev().find(|line| !line.trim().is_empty())).map(|line| line.trim().to_string()).unwrap_or_else(|| "openconnect ended without saying why".to_string());
    line.chars().take(300).collect()
}

enum Outcome {
    NeedsAuth(String),
    Dropped { was_up: bool, uptime: Duration, reason: String },
    Cancelled,
}

/// Runs and re-runs `openconnect` for project `key` until its entry changes (stopped, replaced)
/// or the sign-in is refused. Reports through `shared`, whose entry `epoch` it belongs to.
pub(super) fn supervise(shared: Arc<Shared>, key: String, epoch: u64) {
    let mut backoff = FIRST_BACKOFF;
    loop {
        let Some(kick) = shared.current(&key, epoch) else { return };
        shared.report(&key, epoch, NetworkState::Connecting, None);
        let outcome = match prepare(&shared, &key) {
            Ok(ready) => attempt(&shared, &key, epoch, kick, ready),
            Err(Preparation::NeedsAuth(reason)) => Outcome::NeedsAuth(reason),
            Err(Preparation::Failed(reason)) => {
                eprintln!("agentboard core: project network {key}: {reason}");
                shared.report(&key, epoch, NetworkState::Failed, Some(reason));
                shared.finished(&key, epoch);
                return;
            }
        };
        match outcome {
            Outcome::Cancelled => {
                if shared.current(&key, epoch).is_none() {
                    return;
                }
                // Kicked (the profile changed): start over at once.
                backoff = FIRST_BACKOFF;
            }
            Outcome::NeedsAuth(reason) => {
                eprintln!("agentboard core: project network {key}: sign-in refused: {reason}");
                shared.report(&key, epoch, NetworkState::NeedsAuth, Some(reason));
                shared.finished(&key, epoch);
                return;
            }
            Outcome::Dropped { was_up, uptime, reason } => {
                eprintln!("agentboard core: project network {key}: the VPN {} ({reason}); retrying in {}s", if was_up { "dropped" } else { "didn't connect" }, backoff.as_secs());
                shared.report(&key, epoch, NetworkState::Connecting, Some(reason));
                if was_up && uptime >= STABLE {
                    backoff = FIRST_BACKOFF;
                }
                let until = Instant::now() + backoff;
                while Instant::now() < until {
                    match shared.current(&key, epoch) {
                        None => return,
                        Some(now) if now != kick => break,
                        _ => std::thread::sleep(Duration::from_millis(100)),
                    }
                }
                backoff = (backoff * 2).min(LAST_BACKOFF);
            }
        }
    }
}

enum Preparation {
    NeedsAuth(String),
    Failed(String),
}

struct Ready {
    namespace: Namespace,
    arguments: Vec<String>,
    stdin: String,
}

/// Everything an attempt needs, read afresh (the profile may have changed): the namespace, the
/// routes of the kill switch and the command line.
fn prepare(shared: &Shared, key: &str) -> Result<Ready, Preparation> {
    let row = shared.store.row(key).map_err(Preparation::Failed)?;
    let id = row.and_then(|row| row.network.profile).ok_or_else(|| Preparation::Failed("This project's network is a VPN, but no VPN profile is chosen.".to_string()))?;
    let profile = shared.store.profile(&id).map_err(Preparation::Failed)?.ok_or_else(|| Preparation::Failed(format!("The VPN profile {id} isn't known on this host.")))?;
    let secret = shared.store.secret(&id).map_err(Preparation::Failed)?;
    if let Some(missing) = missing_secret(&profile, secret.as_ref()) {
        return Err(Preparation::NeedsAuth(missing));
    }
    let servers = resolve_server(&profile).map_err(Preparation::Failed)?;
    let executable = system::helper_executable().map_err(Preparation::Failed)?;
    let namespace = shared.start_holder(key).map_err(Preparation::Failed)?;
    let secret = secret.unwrap_or_default();
    let token_file = namespace.folder.join("token");
    let (arguments, stdin) = openconnect_arguments(&profile, &secret, &servers, &executable.to_string_lossy(), &token_file).map_err(Preparation::NeedsAuth)?;
    if profile.auth == VpnAuth::Totp {
        write_private(&token_file, &token_file_text(&secret).map_err(Preparation::NeedsAuth)?).map_err(|error| Preparation::Failed(format!("Couldn't write the one-time-code seed: {error}")))?;
    }
    let gateways: Gateways = std::fs::read(namespace.folder.join("gateways.json")).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
    for command in routing_commands(&gateways, &servers) {
        // Adding a route can fail for a family the host doesn't have; deleting a default that is
        // already gone fails too. `openconnect` says what matters.
        let _ = namespace.run(&command);
    }
    Ok(Ready { namespace, arguments, stdin })
}

/// Writes `text` to `file`, readable by this user only from the first byte.
fn write_private(file: &Path, text: &str) -> std::io::Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    let _ = std::fs::remove_file(file);
    let mut handle = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(file)?;
    handle.write_all(text.as_bytes())
}

/// What `openconnect` printed last, to say why it ended.
#[derive(Default)]
struct Output {
    stdout: VecDeque<String>,
    stderr: VecDeque<String>,
}

fn collect(stream: impl std::io::Read + Send + 'static, output: Arc<Mutex<Output>>, errors: bool) {
    std::thread::spawn(move || {
        for line in BufReader::new(stream).lines().map_while(Result::ok) {
            let mut output = output.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            let lines = if errors { &mut output.stderr } else { &mut output.stdout };
            if lines.len() == 60 {
                lines.pop_front();
            }
            lines.push_back(line);
        }
    });
}

fn attempt(shared: &Shared, key: &str, epoch: u64, kick: u64, ready: Ready) -> Outcome {
    let folder = &ready.namespace.folder;
    let state_file = folder.join("state.json");
    let started = system::now();
    shared.write_state(folder, NetworkState::Connecting, None);

    let mut command = Command::new(&ready.namespace.enter()[0]);
    command.args(&ready.namespace.enter()[1..]).arg(tool_or_name("openconnect")).args(&ready.arguments);
    command.env(super::FOLDER_VARIABLE, folder).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(error) => return Outcome::Dropped { was_up: false, uptime: Duration::ZERO, reason: format!("Couldn't start openconnect: {error}") },
    };
    // nsenter execs openconnect, so this is its pid.
    let pid = child.id();
    let _ = std::fs::write(folder.join("openconnect.pid"), pid.to_string());
    shared.set_openconnect(key, epoch, Some(pid));
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(ready.stdin.as_bytes());
    }
    let output = Arc::new(Mutex::new(Output::default()));
    if let Some(stdout) = child.stdout.take() {
        collect(stdout, output.clone(), false);
    }
    if let Some(stderr) = child.stderr.take() {
        collect(stderr, output.clone(), true);
    }

    let mut up_since: Option<Instant> = None;
    let outcome = loop {
        if shared.current(key, epoch) != Some(kick) {
            system::terminate(pid);
            let _ = child.wait();
            break Outcome::Cancelled;
        }
        if up_since.is_none() && std::fs::read(&state_file).ok().and_then(|bytes| serde_json::from_slice::<ScriptState>(&bytes).ok()).is_some_and(|state| state.state == "up" && state.since >= started) {
            up_since = Some(Instant::now());
            shared.report(key, epoch, NetworkState::Up, None);
        }
        match child.try_wait() {
            Ok(Some(status)) => {
                std::thread::sleep(Duration::from_millis(50));
                let output = output.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
                let stderr: Vec<String> = output.stderr.iter().cloned().collect();
                let all: Vec<String> = output.stdout.iter().chain(output.stderr.iter()).cloned().collect();
                let reason = if stderr.is_empty() { failure_reason(&all) } else { failure_reason(&stderr) };
                let reason = if status.success() && up_since.is_some() { "the connection ended".to_string() } else { reason };
                if up_since.is_none() && !status.success() && looks_like_auth_failure(&stderr.join("\n")) {
                    break Outcome::NeedsAuth(reason);
                }
                break Outcome::Dropped { was_up: up_since.is_some(), uptime: up_since.map(|since| since.elapsed()).unwrap_or_default(), reason };
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(150)),
            Err(error) => break Outcome::Dropped { was_up: up_since.is_some(), uptime: Duration::ZERO, reason: error.to_string() },
        }
    };
    shared.set_openconnect(key, epoch, None);
    let _ = std::fs::remove_file(folder.join("openconnect.pid"));
    let _ = std::fs::remove_file(folder.join("token"));
    shared.write_state(folder, NetworkState::Down, None);
    let _ = write_atomically(&folder.join("resolv.conf"), super::files::WAITING_RESOLV);
    outcome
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
        assert_eq!(failure_reason(&lines), "Failed to open HTTPS connection to x");
        assert_eq!(failure_reason(&[]), "openconnect ended without saying why");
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
}
