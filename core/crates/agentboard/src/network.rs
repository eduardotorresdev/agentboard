//! `agentboard network ...`: a host's project networks without the app (docs/project-network.md,
//! "Command line"). The same rows the app's intents write, through the host's own `Networks`.
//! `network-script` and `network-connect <port>` are what the namespace runs inside itself.

use std::io::BufRead;
use std::path::PathBuf;

use orchestration::network_intents::{check_profile_id, key_for_target, CONFIG_LIMIT};
use orchestration::project_network::{self, NetworkMode, NetworkStatus, ProjectNetwork, VpnAuth, VpnProfile, VpnSecret};

pub const USAGE: &str = "usage: agentboard network <command>
  status       every project's network on this host, and where it is
  profile add <id> --name <name> --server <server> --protocol <protocol> [--user <user>] [--auth password|totp|cookie]
               save a VPN profile; the secret is read from stdin (totp: the password, then the base32 seed, one per line)
  profile add <id> --name <name> --protocol openvpn --config <file.ovpn> [--server <label>] [--user <user>]
               save an OpenVPN profile from the server's .ovpn file; with --user, the password is read from stdin
  profile remove <id>
               forget a profile and its secret; the projects on it go down
  project <origin or folder> host|isolated|vpn:<profile id>
               the network a project's git, agents and terminals run in";

/// What `openconnect --protocol` takes.
const PROTOCOLS: [&str; 8] = ["anyconnect", "gp", "pulse", "nc", "fortinet", "array", "f5", "openvpn"];

#[derive(Debug, PartialEq)]
pub enum Command {
    Status,
    /// `config`: the `.ovpn` file of an `openvpn` profile.
    ProfileAdd { profile: VpnProfile, config: Option<PathBuf> },
    ProfileRemove { id: String },
    Project { target: String, network: ProjectNetwork },
}

/// What follows `network` on the command line, or why it isn't one.
pub fn parse(arguments: &[String]) -> Result<Command, String> {
    let rest: Vec<&str> = arguments.iter().map(String::as_str).collect();
    match rest[..] {
        ["status"] => Ok(Command::Status),
        ["profile", "add", id, ref flags @ ..] => parse_profile(id, flags),
        ["profile", "remove", id] => {
            check_profile_id(id).map_err(|error| error.message)?;
            Ok(Command::ProfileRemove { id: id.to_string() })
        }
        ["project", target, mode] => Ok(Command::Project { target: target.to_string(), network: parse_mode(mode)? }),
        _ => Err(USAGE.to_string()),
    }
}

fn parse_mode(mode: &str) -> Result<ProjectNetwork, String> {
    match mode {
        "host" => Ok(ProjectNetwork { mode: NetworkMode::Host, profile: None }),
        "isolated" => Ok(ProjectNetwork { mode: NetworkMode::Isolated, profile: None }),
        _ => match mode.strip_prefix("vpn:") {
            Some(id) => {
                check_profile_id(id).map_err(|error| error.message)?;
                Ok(ProjectNetwork { mode: NetworkMode::Vpn, profile: Some(id.to_string()) })
            }
            None => Err(format!("“{mode}” isn't a network: use host, isolated or vpn:<profile id>.")),
        },
    }
}

fn parse_profile(id: &str, flags: &[&str]) -> Result<Command, String> {
    check_profile_id(id).map_err(|error| error.message)?;
    let (mut name, mut server, mut protocol, mut user, mut auth, mut config) = (None, None, None, None, None, None);
    let mut flags = flags.iter();
    while let Some(flag) = flags.next() {
        // `--flag value` and `--flag=value`.
        let (flag, inline) = match flag.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value)),
            _ => (*flag, None),
        };
        let slot = match flag {
            "--name" => &mut name,
            "--server" => &mut server,
            "--protocol" => &mut protocol,
            "--user" => &mut user,
            "--auth" => &mut auth,
            "--config" => &mut config,
            _ => return Err(format!("Unknown option “{flag}”.\n{USAGE}")),
        };
        let value = inline.or_else(|| flags.next().copied()).ok_or_else(|| format!("{flag} needs a value."))?;
        *slot = Some(value.to_string());
    }
    let protocol = protocol.ok_or("A profile needs --protocol.")?;
    if !PROTOCOLS.contains(&protocol.as_str()) {
        return Err(format!("“{protocol}” isn't a VPN protocol: use {}.", PROTOCOLS.join(", ")));
    }
    let openvpn = protocol == "openvpn";
    if openvpn && config.is_none() {
        return Err("An openvpn profile needs --config <file.ovpn>.".into());
    }
    if !openvpn && config.is_some() {
        return Err("--config is only for the openvpn protocol.".into());
    }
    // An OpenVPN server is only a label: the file says where to connect (`run` takes it from there).
    let server = match server {
        Some(server) if !server.trim().is_empty() && (openvpn || !server.starts_with('-')) => server,
        None if openvpn => "openvpn".to_string(),
        _ => return Err("A profile needs --server.".into()),
    };
    let auth = match auth.as_deref() {
        None | Some("password") => VpnAuth::Password,
        Some("totp") => VpnAuth::Totp,
        Some("cookie") => VpnAuth::Cookie,
        Some(other) => return Err(format!("“{other}” isn't an auth: use password, totp or cookie.")),
    };
    let profile = VpnProfile { id: id.to_string(), name: name.unwrap_or_else(|| id.to_string()), server, protocol, username: user.filter(|user| !user.is_empty()), auth };
    Ok(Command::ProfileAdd { profile, config: config.map(PathBuf::from) })
}

/// The `.ovpn` file's text, for the profile's secret.
pub fn read_config(file: &std::path::Path) -> Result<String, String> {
    let length = std::fs::metadata(file).map_err(|error| format!("Couldn't read {}: {error}", file.display()))?.len();
    if length > CONFIG_LIMIT as u64 {
        return Err(format!("{} is too large (1 MiB at most).", file.display()));
    }
    let text = std::fs::read_to_string(file).map_err(|error| format!("Couldn't read {}: {error}", file.display()))?;
    if text.trim().is_empty() {
        return Err(format!("{} is empty.", file.display()));
    }
    Ok(text)
}

/// The host a `.ovpn` file connects to (its first `remote` line), as the profile's label.
pub fn remote_host(config: &str) -> Option<String> {
    config.lines().filter_map(|line| line.trim().strip_prefix("remote ")).find_map(|rest| rest.split_whitespace().next()).filter(|host| !host.starts_with('-')).map(str::to_string)
}

/// The secret a profile's `auth` reads from stdin: one line (the password, or the cookie), and for
/// `totp` a second (the base32 seed).
pub fn read_secret(auth: VpnAuth, lines: &mut impl Iterator<Item = String>) -> Result<VpnSecret, String> {
    let mut next = |what: &str| lines.next().map(|line| line.trim_end_matches(['\r', '\n']).to_string()).filter(|line| !line.is_empty()).ok_or_else(|| format!("Expected the {what} on stdin."));
    match auth {
        VpnAuth::Password => Ok(VpnSecret { secret: Some(next("password")?), totp: None, config: None }),
        VpnAuth::Cookie => Ok(VpnSecret { secret: Some(next("cookie")?), totp: None, config: None }),
        VpnAuth::Totp => {
            let password = next("password")?;
            let seed: String = next("base32 seed")?.chars().filter(|c| !c.is_whitespace() && *c != '-').collect::<String>().to_uppercase();
            if !seed.chars().all(|c| matches!(c, 'A'..='Z' | '2'..='7' | '=')) {
                return Err("The TOTP seed is base32: letters A to Z and digits 2 to 7.".into());
            }
            Ok(VpnSecret { secret: Some(password), totp: Some(seed), config: None })
        }
    }
}

/// `status` as a table, ages measured from `now` (Unix seconds).
pub fn table(statuses: &[NetworkStatus], now: i64) -> String {
    if statuses.is_empty() {
        return "No project has a network of its own here.".into();
    }
    let mut rows = vec![["PROJECT", "MODE", "PROFILE", "STATE", "SINCE", "ERROR"].map(String::from)];
    for status in statuses {
        rows.push([
            status.project.clone(),
            mode_name(status.mode).into(),
            status.profile.clone().unwrap_or_else(|| "-".into()),
            state_name(status.state).into(),
            age(now - status.since),
            status.error.clone().unwrap_or_default().replace('\n', " "),
        ]);
    }
    let widths: Vec<usize> = (0..5).map(|column| rows.iter().map(|row| row[column].chars().count()).max().unwrap_or(0)).collect();
    rows.iter()
        .map(|row| {
            let cells: Vec<String> = (0..5).map(|column| format!("{:<width$}", row[column], width = widths[column])).collect();
            format!("{}  {}", cells.join("  "), row[5]).trim_end().to_string()
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn mode_name(mode: NetworkMode) -> &'static str {
    match mode {
        NetworkMode::Host => "host",
        NetworkMode::Isolated => "isolated",
        NetworkMode::Vpn => "vpn",
    }
}

fn state_name(state: project_network::NetworkState) -> &'static str {
    use project_network::NetworkState::*;
    match state {
        Down => "down",
        Connecting => "connecting",
        NeedsAuth => "needs_auth",
        Up => "up",
        Failed => "failed",
    }
}

fn age(seconds: i64) -> String {
    match seconds.max(0) {
        s if s < 60 => format!("{s}s"),
        s if s < 3600 => format!("{}m", s / 60),
        s if s < 86_400 => format!("{}h", s / 3600),
        s => format!("{}d", s / 86_400),
    }
}

/// `agentboard network ...`: a usage error exits 2, as the other commands do, any other failure 1.
pub fn main(arguments: &[String]) {
    match run(arguments) {
        Ok(()) => {}
        Err(message) => {
            eprintln!("{message}");
            std::process::exit(if message.starts_with("usage:") { 2 } else { 1 });
        }
    }
}

fn run(arguments: &[String]) -> Result<(), String> {
    match parse(arguments)? {
        Command::Status => {
            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|time| time.as_secs() as i64).unwrap_or(0);
            println!("{}", table(&engine::statuses(), now));
            Ok(())
        }
        Command::ProfileAdd { mut profile, config } => {
            let secret = match config {
                Some(file) => {
                    let config = read_config(&file)?;
                    if profile.server == "openvpn" {
                        profile.server = remote_host(&config).unwrap_or(profile.server);
                    }
                    // The password is asked for only when there is a user to give it to.
                    let password = if profile.username.is_some() { read_secret_from_stdin(profile.auth)? } else { VpnSecret::default() };
                    VpnSecret { config: Some(config), ..password }
                }
                None => read_secret_from_stdin(profile.auth)?,
            };
            let id = profile.id.clone();
            engine::set_profile(profile, secret)?;
            println!("profile {id} saved");
            Ok(())
        }
        Command::ProfileRemove { id } => {
            engine::remove_profile(&id)?;
            println!("profile {id} removed");
            Ok(())
        }
        Command::Project { target, network } => {
            let (key, repository) = key_for_target(&target);
            engine::set_project(&key, repository.as_deref(), network.clone())?;
            println!("{key}: {}", mode_name(network.mode));
            Ok(())
        }
    }
}

/// At a terminal the secret is asked for without echo; piped, it is read as it comes.
fn read_secret_from_stdin(auth: VpnAuth) -> Result<VpnSecret, String> {
    let terminal = unsafe { libc::isatty(0) } == 1;
    if terminal {
        eprintln!("{}", match auth {
            VpnAuth::Password => "Password:",
            VpnAuth::Cookie => "Session cookie:",
            VpnAuth::Totp => "Password, then the base32 seed, one per line:",
        });
    }
    let _quiet = terminal.then(NoEcho::new).flatten();
    read_secret(auth, &mut std::io::stdin().lock().lines().map_while(Result::ok))
}

/// Terminal echo off until dropped.
struct NoEcho(libc::termios);

impl NoEcho {
    fn new() -> Option<NoEcho> {
        // SAFETY: tcgetattr/tcsetattr only read and write the termios struct given, for stdin.
        unsafe {
            let mut settings: libc::termios = std::mem::zeroed();
            if libc::tcgetattr(0, &mut settings) != 0 {
                return None;
            }
            let before = settings;
            settings.c_lflag &= !libc::ECHO;
            (libc::tcsetattr(0, libc::TCSANOW, &settings) == 0).then_some(NoEcho(before))
        }
    }
}

impl Drop for NoEcho {
    fn drop(&mut self) {
        // SAFETY: restores the settings read in `new`.
        unsafe { libc::tcsetattr(0, libc::TCSANOW, &self.0) };
    }
}

/// The calls into the engine, apart so nothing else here reaches it.
mod engine {
    use super::*;

    pub fn statuses() -> Vec<NetworkStatus> {
        project_network::shared().statuses()
    }
    pub fn set_profile(profile: VpnProfile, secret: VpnSecret) -> Result<(), String> {
        project_network::shared().set_profile(profile, Some(secret))
    }
    pub fn remove_profile(id: &str) -> Result<(), String> {
        project_network::shared().remove_profile(id)
    }
    pub fn set_project(key: &str, repository: Option<&std::path::Path>, network: ProjectNetwork) -> Result<(), String> {
        project_network::shared().set_project(key, repository, network)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use project_network::NetworkState;

    fn words(line: &str) -> Vec<String> {
        line.split_whitespace().map(String::from).collect()
    }

    #[test]
    fn status_and_the_projects_modes_parse() {
        assert_eq!(parse(&words("status")), Ok(Command::Status));
        let project = |mode: &str| parse(&words(&format!("project git@github.com:me/shop.git {mode}")));
        assert_eq!(project("host"), Ok(Command::Project { target: "git@github.com:me/shop.git".into(), network: ProjectNetwork { mode: NetworkMode::Host, profile: None } }));
        assert_eq!(project("isolated").unwrap(), Command::Project { target: "git@github.com:me/shop.git".into(), network: ProjectNetwork { mode: NetworkMode::Isolated, profile: None } });
        assert_eq!(
            parse(&words("project /srv/shop vpn:work")),
            Ok(Command::Project { target: "/srv/shop".into(), network: ProjectNetwork { mode: NetworkMode::Vpn, profile: Some("work".into()) } })
        );
        assert!(project("vpn:").is_err());
        assert!(project("vpn:../x").is_err());
        assert!(project("vpn").unwrap_err().contains("isn't a network"));
        assert_eq!(parse(&words("project /srv/shop")), Err(USAGE.to_string()));
        assert_eq!(parse(&[]), Err(USAGE.to_string()));
        assert_eq!(parse(&words("status extra")), Err(USAGE.to_string()));
    }

    #[test]
    fn a_profile_takes_its_flags_either_way_and_defaults_the_name_and_auth() {
        let command = parse(&words("profile add work --server vpn.example.com --protocol=anyconnect --user me --auth totp --name=Work")).unwrap();
        assert_eq!(
            command,
            Command::ProfileAdd { profile: VpnProfile { id: "work".into(), name: "Work".into(), server: "vpn.example.com".into(), protocol: "anyconnect".into(), username: Some("me".into()), auth: VpnAuth::Totp }, config: None }
        );
        let Command::ProfileAdd { profile, .. } = parse(&words("profile add w --protocol gp --server https://vpn.example.com/group")).unwrap() else { panic!("not an add") };
        assert_eq!((profile.name.as_str(), profile.auth, profile.username, profile.server.as_str()), ("w", VpnAuth::Password, None, "https://vpn.example.com/group"));
    }

    #[test]
    fn an_openvpn_profile_takes_its_file_and_needs_no_server() {
        let Command::ProfileAdd { profile, config } = parse(&words("profile add office --protocol openvpn --config /tmp/office.ovpn --user me")).unwrap() else { panic!("not an add") };
        assert_eq!((profile.protocol.as_str(), profile.server.as_str(), profile.username.as_deref()), ("openvpn", "openvpn", Some("me")));
        assert_eq!(config, Some(PathBuf::from("/tmp/office.ovpn")));
        let Command::ProfileAdd { profile, .. } = parse(&words("profile add office --protocol=openvpn --config=a.ovpn --server=anything")).unwrap() else { panic!("not an add") };
        assert_eq!(profile.server, "anything");
        let error = |line: &str| parse(&words(line)).unwrap_err();
        assert!(error("profile add office --protocol openvpn").contains("--config"));
        assert!(error("profile add office --protocol gp --server s --config a.ovpn").contains("only for the openvpn"));
    }

    #[test]
    fn the_ovpn_file_is_read_whole_with_its_limits_and_names_its_server() {
        let folder = std::env::temp_dir().join(format!("ovpn-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let file = folder.join("office.ovpn");
        std::fs::write(&file, "client\ndev tun\n  remote vpn.example.com 1194 udp\n").unwrap();
        let text = read_config(&file).unwrap();
        assert!(text.starts_with("client") && text.contains("<") == false);
        assert_eq!(remote_host(&text).as_deref(), Some("vpn.example.com"));
        assert_eq!(remote_host("client\nremote-random\n"), None);
        std::fs::write(&file, "  \n").unwrap();
        assert!(read_config(&file).unwrap_err().contains("empty"));
        std::fs::write(&file, vec![b'x'; CONFIG_LIMIT + 1]).unwrap();
        assert!(read_config(&file).unwrap_err().contains("too large"));
        assert!(read_config(&folder.join("missing.ovpn")).unwrap_err().contains("Couldn't read"));
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_profile_that_is_not_one_says_why() {
        let error = |line: &str| parse(&words(line)).unwrap_err();
        assert!(error("profile add work --protocol gp").contains("--server"));
        assert!(error("profile add work --server s").contains("--protocol"));
        assert!(error("profile add work --server s --protocol ssh").contains("isn't a VPN protocol"));
        assert!(error("profile add work --server s --protocol gp --auth sso").contains("isn't an auth"));
        assert!(error("profile add work --server s --protocol gp --colour red").contains("Unknown option"));
        assert!(error("profile add work --server").contains("needs a value"));
        assert!(error("profile add ../x --server s --protocol gp").contains("profile id"));
        assert!(error("profile add work --server --evil --protocol gp").contains("--server"));
        assert_eq!(parse(&words("profile remove work")), Ok(Command::ProfileRemove { id: "work".into() }));
        assert!(parse(&words("profile remove a/b")).is_err());
    }

    #[test]
    fn the_secret_comes_from_stdin_by_the_profiles_auth() {
        let lines = |text: &str| text.lines().map(String::from).collect::<Vec<_>>().into_iter();
        assert_eq!(read_secret(VpnAuth::Password, &mut lines("hunter2\r")), Ok(VpnSecret { secret: Some("hunter2".into()), totp: None, config: None }));
        assert_eq!(read_secret(VpnAuth::Cookie, &mut lines("webvpn=abc\nignored")), Ok(VpnSecret { secret: Some("webvpn=abc".into()), totp: None, config: None }));
        assert_eq!(read_secret(VpnAuth::Totp, &mut lines("pw with spaces\njbsw y3dp-ehpk")), Ok(VpnSecret { secret: Some("pw with spaces".into()), totp: Some("JBSWY3DPEHPK".into()) , config: None }));
        assert!(read_secret(VpnAuth::Totp, &mut lines("pw")).unwrap_err().contains("seed"));
        assert!(read_secret(VpnAuth::Totp, &mut lines("pw\nnot base32!")).unwrap_err().contains("base32"));
        assert!(read_secret(VpnAuth::Password, &mut lines("")).is_err());
        assert!(read_secret(VpnAuth::Password, &mut lines("\n")).is_err());
    }

    #[test]
    fn the_status_table_aligns_columns_and_shows_the_error_last() {
        assert_eq!(table(&[], 0), "No project has a network of its own here.");
        let statuses = [
            NetworkStatus { project: "github.com/me/shop".into(), mode: NetworkMode::Vpn, profile: Some("work".into()), state: NetworkState::NeedsAuth, since: 1000, error: Some("Sign in.".into()) },
            NetworkStatus { project: "/srv/a".into(), mode: NetworkMode::Isolated, profile: None, state: NetworkState::Up, since: 1000 - 7200, error: None },
        ];
        let lines: Vec<String> = table(&statuses, 1090).lines().map(String::from).collect();
        assert_eq!(lines[0], "PROJECT             MODE      PROFILE  STATE       SINCE  ERROR");
        assert_eq!(lines[1], "github.com/me/shop  vpn       work     needs_auth  1m     Sign in.");
        assert_eq!(lines[2], "/srv/a              isolated  -        up          2h");
    }
}
