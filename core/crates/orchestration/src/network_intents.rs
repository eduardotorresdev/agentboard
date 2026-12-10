//! The project network side of intents (docs/project-network.md, "Implementation (v1)"): the
//! `network.*` intents, the network every intent about a project carries, and running a
//! project's git inside its namespace. The engine is `project_network`; it is reached through
//! `Engine`, so what is decided here (keys, which intents need the namespace, which errors
//! come back) is tested without one.

use std::path::{Path, PathBuf};
use std::time::Duration;

use crate::board_protocol::{IntentArgs, IntentError, IntentProgress, IntentResult};
use crate::project_network::{self, NetworkMode, NetworkStatus, ProjectNetwork, VpnProfile, VpnSecret};
use crate::projects::{in_namespace, NamespaceScope};

/// How long an intent waits for a project's network to come up before it says why it isn't.
pub(crate) const PATIENCE: Duration = Duration::from_secs(60);

/// The largest `.ovpn` file a profile keeps.
pub const CONFIG_LIMIT: usize = 1024 * 1024;

/// The intents whose git reaches a remote, and so run in the project's namespace (clone and
/// fetch of `worktree.create`, `git.pull`, `git.commitAndPush`). The others (`worktree.list`,
/// `.check`, `.remove`, `.pendingWork`, `git.status`, `fs.*`) read refs and files on the host's
/// disk: they must keep answering while a tunnel is down or waiting for a sign-in, so they never
/// start a namespace.
pub(crate) fn reaches_remote(intent: &str) -> bool {
    matches!(intent, "worktree.create" | "git.pull" | "git.commitAndPush")
}

/// What the network intents need from the engine.
pub(crate) trait Engine {
    fn available(&self, mode: NetworkMode) -> Result<(), String>;
    fn set_profile(&self, profile: VpnProfile, secret: Option<VpnSecret>) -> Result<(), String>;
    fn remove_profile(&self, id: &str) -> Result<(), String>;
    fn set_project(&self, key: &str, repository: Option<&Path>, network: ProjectNetwork) -> Result<(), String>;
    fn for_folder(&self, folder: &Path) -> Option<(String, ProjectNetwork)>;
    fn statuses(&self) -> Vec<NetworkStatus>;
    /// `Namespace::prefix()` of the project's running namespace, started if needed; `None` for `host`.
    fn prefix(&self, key: &str, patience: Duration) -> Result<Option<Vec<String>>, String>;
    /// Whether the profile already has a secret saved (a 0600 file in the data folder).
    fn has_secret(&self, data_folder: &Path, id: &str) -> bool {
        data_folder.join("networks/secrets").join(format!("{id}.json")).is_file()
    }
}

/// The core's own: `project_network::shared()`.
pub(crate) struct Live;

impl Engine for Live {
    fn available(&self, mode: NetworkMode) -> Result<(), String> {
        project_network::available(mode)
    }
    fn set_profile(&self, profile: VpnProfile, secret: Option<VpnSecret>) -> Result<(), String> {
        project_network::shared().set_profile(profile, secret)
    }
    fn remove_profile(&self, id: &str) -> Result<(), String> {
        project_network::shared().remove_profile(id)
    }
    fn set_project(&self, key: &str, repository: Option<&Path>, network: ProjectNetwork) -> Result<(), String> {
        project_network::shared().set_project(key, repository, network)
    }
    fn for_folder(&self, folder: &Path) -> Option<(String, ProjectNetwork)> {
        project_network::shared().for_folder(folder)
    }
    fn statuses(&self) -> Vec<NetworkStatus> {
        project_network::shared().statuses()
    }
    fn prefix(&self, key: &str, patience: Duration) -> Result<Option<Vec<String>>, String> {
        Ok(project_network::shared().ensure(key, patience)?.map(|namespace| namespace.prefix()))
    }
}

/// `network.profile.set`, `.remove`, `network.set` and `network.status`.
pub(crate) fn perform(engine: &dyn Engine, intent: &str, args: &IntentArgs, home: &Path, data_folder: &Path) -> Result<IntentResult, IntentError> {
    match intent {
        "network.profile.set" => {
            let profile = args.vpn_profile.clone().ok_or_else(|| invalid("Missing “vpn_profile”."))?;
            check_profile(&profile, args.vpn_secret.as_ref(), engine.has_secret(data_folder, &profile.id))?;
            engine.set_profile(profile, args.vpn_secret.clone()).map_err(failed)?;
            Ok(IntentResult::default())
        }
        "network.profile.remove" => {
            let id = args.profile_id.as_deref().ok_or_else(|| invalid("Missing “profile_id”."))?;
            check_profile_id(id)?;
            engine.remove_profile(id).map_err(failed)?;
            Ok(IntentResult::default())
        }
        "network.set" => {
            let network = args.network.clone().ok_or_else(|| invalid("Missing “network”."))?;
            let key = project_key(engine, args).ok_or_else(|| invalid("Missing “project”."))?;
            record(engine, &key, args, home, network)?;
            // This project's status now, so a board shows the state it asked for without another round trip.
            Ok(IntentResult { networks: Some(engine.statuses().into_iter().filter(|status| status.project == key).collect()), ..Default::default() })
        }
        "network.status" => Ok(IntentResult { networks: Some(engine.statuses()), ..Default::default() }),
        _ => Err(IntentError { code: "unknown".into(), message: format!("This core can't do “{intent}”.") }),
    }
}

/// Before any other intent about a project: records the network it carries, and for one whose git
/// reaches a remote puts this thread's git inside the project's namespace until the scope drops.
/// `Ok(None)`: the host's network. A project that needs a namespace this core can't give
/// (a Mac, a host without the tools) or whose network isn't up is `invalid`, with the reason.
///
/// A core where no project ever had a network (no `networks.db`) and an intent that carries none
/// never reaches the engine.
pub(crate) fn prepare(engine: &dyn Engine, intent: &str, args: &IntentArgs, home: &Path, data_folder: &Path, progress: &dyn Fn(IntentProgress)) -> Result<Option<NamespaceScope>, IntentError> {
    if !args.network.is_some() && !data_folder.join("networks.db").exists() {
        return Ok(None);
    }
    let key = project_key(engine, args);
    if let (Some(network), Some(key)) = (&args.network, &key) {
        record(engine, key, args, home, network.clone())?;
    }
    if !reaches_remote(intent) {
        return Ok(None);
    }
    let Some(key) = key else { return Ok(None) };
    let mode = match &args.network {
        Some(network) => Some(network.mode),
        None => recorded_mode(engine, &key, args),
    };
    // Whatever goes wrong while the network comes up ends the intent with its message: never a wait with no end.
    enter(engine, &key, mode, &|line| progress(IntentProgress { step: "network".into(), share: None, line: Some(line.into()) })).map_err(invalid)
}

/// `worktree.create` made or found the project's clone: remembers it as the project's folder.
pub(crate) fn note_clone(engine: &dyn Engine, args: &IntentArgs, clone: &Path) {
    if let (Some(network), Some(key)) = (&args.network, project_key(engine, args)) {
        let _ = engine.set_project(&key, Some(clone), network.clone());
    }
}

/// The scope for cloning `url` (a project made from the phone: `BoardRequest::CreateProject`
/// carries no network), when a board already told this host that project's network.
pub(crate) fn scope_for_clone(engine: &dyn Engine, url: &str, data_folder: &Path, say: &dyn Fn(&str)) -> Result<Option<NamespaceScope>, String> {
    if !data_folder.join("networks.db").exists() {
        return Ok(None);
    }
    let key = crate::intents::normalized(url);
    let mode = engine.statuses().into_iter().find(|status| status.project == key).map(|status| status.mode);
    enter(engine, &key, mode, say)
}

/// `say` is told what is being waited for, once the network is known to be possible.
fn enter(engine: &dyn Engine, key: &str, mode: Option<NetworkMode>, say: &dyn Fn(&str)) -> Result<Option<NamespaceScope>, String> {
    let Some(mode) = mode.filter(|mode| *mode != NetworkMode::Host) else { return Ok(None) };
    engine.available(mode)?;
    say(if mode == NetworkMode::Vpn { "Connecting the project's VPN…" } else { "Starting the project's network…" });
    Ok(engine.prefix(key, PATIENCE)?.map(in_namespace))
}

/// The key a project's network is recorded under: its origin, normalized, when the intent names
/// one; else the project's folder; else (an intent about a worktree alone) the project that
/// worktree belongs to.
pub(crate) fn project_key(engine: &dyn Engine, args: &IntentArgs) -> Option<String> {
    if let Some(origin) = args.origin.as_deref().filter(|origin| !origin.is_empty()) {
        return Some(crate::intents::normalized(origin));
    }
    if let Some(project) = args.project.as_deref().filter(|project| !project.is_empty()) {
        return Some(project.to_string());
    }
    let worktree = args.worktree.as_deref()?;
    engine.for_folder(Path::new(worktree)).map(|(key, _)| key)
}

fn recorded_mode(engine: &dyn Engine, key: &str, args: &IntentArgs) -> Option<NetworkMode> {
    if let Some(status) = engine.statuses().into_iter().find(|status| status.project == key) {
        return Some(status.mode);
    }
    let folder = args.worktree.as_deref().or(args.project.as_deref())?;
    engine.for_folder(Path::new(folder)).map(|(_, network)| network.mode)
}

fn record(engine: &dyn Engine, key: &str, args: &IntentArgs, home: &Path, network: ProjectNetwork) -> Result<(), IntentError> {
    if network.mode == NetworkMode::Vpn && network.profile.as_deref().is_none_or(str::is_empty) {
        return Err(invalid("A VPN network needs a profile."));
    }
    // The clone, when there is one yet; a clone to come is noted once it is made.
    let repository: Option<PathBuf> = args.project.as_ref().and_then(|_| crate::intents::repository(args, home, false).ok().flatten());
    engine.set_project(key, repository.as_deref(), network).map_err(failed)
}

/// The key and clone for what the command line names: a repository URL (its normalized form), or a
/// folder (its clone's normalized origin when it is a git clone with one, else the folder itself).
pub fn key_for_target(target: &str) -> (String, Option<PathBuf>) {
    let folder = Path::new(target);
    if !folder.is_dir() {
        return (crate::intents::normalized(target), None);
    }
    let folder = folder.canonicalize().unwrap_or_else(|_| folder.to_path_buf());
    let origin = crate::projects::git(Some(&folder), &["remote", "get-url", "origin"]).ok().filter(|url| !url.is_empty());
    match origin {
        Some(origin) => (crate::intents::normalized(&origin), Some(folder)),
        None => (folder.to_string_lossy().into_owned(), Some(folder)),
    }
}

/// A profile id becomes a file name in the secret store: plain characters only.
pub fn check_profile_id(id: &str) -> Result<(), IntentError> {
    let plain = !id.is_empty() && id.len() <= 128 && !id.starts_with('.') && id.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'));
    if plain { Ok(()) } else { Err(invalid("A profile id is letters, digits, “-”, “_” and “.”, not starting with “.”.")) }
}

fn check_profile(profile: &VpnProfile, secret: Option<&VpnSecret>, stored: bool) -> Result<(), IntentError> {
    check_profile_id(&profile.id)?;
    let openvpn = profile.protocol == "openvpn";
    // An OpenVPN server is only informational: the imported file says where to connect.
    if profile.server.trim().is_empty() || (!openvpn && profile.server.starts_with('-')) {
        return Err(invalid("The VPN needs a server."));
    }
    if profile.protocol.trim().is_empty() || profile.protocol.starts_with('-') || profile.protocol.chars().any(|c| !(c.is_ascii_alphanumeric() || c == '-')) {
        return Err(invalid("The VPN needs a protocol (anyconnect, gp, pulse, nc, fortinet, array, f5, openvpn)."));
    }
    let config = secret.and_then(|secret| secret.config.as_deref());
    if config.is_some_and(|config| config.len() > CONFIG_LIMIT) {
        return Err(invalid("The .ovpn file is too large (1 MiB at most)."));
    }
    if openvpn && config.is_none_or(|config| config.trim().is_empty()) && !stored {
        return Err(invalid("Import the server's .ovpn file."));
    }
    Ok(())
}

fn invalid(message: impl Into<String>) -> IntentError {
    IntentError { code: "invalid".into(), message: message.into() }
}

fn failed(message: impl Into<String>) -> IntentError {
    IntentError { code: "failed".into(), message: message.into() }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::project_network::{NetworkState, VpnAuth};
    use std::sync::Mutex;

    #[derive(Default)]
    struct Fake {
        available: Option<String>,
        ensure_error: Option<String>,
        statuses: Vec<NetworkStatus>,
        folders: Vec<(PathBuf, String, ProjectNetwork)>,
        calls: Mutex<Vec<String>>,
    }

    impl Fake {
        fn calls(&self) -> Vec<String> {
            self.calls.lock().unwrap().clone()
        }
    }

    impl Engine for Fake {
        fn available(&self, mode: NetworkMode) -> Result<(), String> {
            self.calls.lock().unwrap().push(format!("available {mode:?}"));
            self.available.clone().map_or(Ok(()), Err)
        }
        fn set_profile(&self, profile: VpnProfile, secret: Option<VpnSecret>) -> Result<(), String> {
            self.calls.lock().unwrap().push(format!("set_profile {} {}", profile.id, secret.is_some()));
            Ok(())
        }
        fn remove_profile(&self, id: &str) -> Result<(), String> {
            self.calls.lock().unwrap().push(format!("remove_profile {id}"));
            Ok(())
        }
        fn set_project(&self, key: &str, repository: Option<&Path>, network: ProjectNetwork) -> Result<(), String> {
            self.calls.lock().unwrap().push(format!("set_project {key} {:?} {:?}", repository.map(|path| path.to_path_buf()), network.mode));
            Ok(())
        }
        fn for_folder(&self, folder: &Path) -> Option<(String, ProjectNetwork)> {
            self.folders.iter().find(|(known, _, _)| folder.starts_with(known)).map(|(_, key, network)| (key.clone(), network.clone()))
        }
        fn statuses(&self) -> Vec<NetworkStatus> {
            self.statuses.clone()
        }
        fn prefix(&self, key: &str, patience: Duration) -> Result<Option<Vec<String>>, String> {
            self.calls.lock().unwrap().push(format!("ensure {key} {}s", patience.as_secs()));
            match &self.ensure_error {
                Some(error) => Err(error.clone()),
                None => Ok(Some(vec!["env".into()])),
            }
        }
    }

    fn vpn() -> ProjectNetwork {
        ProjectNetwork { mode: NetworkMode::Vpn, profile: Some("work".into()) }
    }

    fn status(project: &str, mode: NetworkMode) -> NetworkStatus {
        NetworkStatus { project: project.into(), mode, profile: None, state: NetworkState::Up, since: 1, error: None }
    }

    fn data_folder(with_database: bool) -> PathBuf {
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
        let folder = std::env::temp_dir().join(format!("network-intents-{}-{nanos}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        if with_database {
            std::fs::write(folder.join("networks.db"), b"").unwrap();
        }
        folder
    }

    fn args() -> IntentArgs {
        IntentArgs { project: Some("/Users/me/shop".into()), origin: Some("git@GitHub.com:me/shop.git".into()), ..Default::default() }
    }

    #[test]
    fn the_key_is_the_normalized_origin_else_the_folder_else_the_worktrees_project() {
        let fake = Fake { folders: vec![("/srv/shop".into(), "github.com/me/shop".into(), vpn())], ..Default::default() };
        assert_eq!(project_key(&fake, &args()).as_deref(), Some("github.com/me/shop"));
        assert_eq!(project_key(&fake, &IntentArgs { origin: None, ..args() }).as_deref(), Some("/Users/me/shop"));
        let worktree = IntentArgs { worktree: Some("/srv/shop/sub".into()), ..Default::default() };
        assert_eq!(project_key(&fake, &worktree).as_deref(), Some("github.com/me/shop"));
        assert_eq!(project_key(&fake, &IntentArgs::default()), None);
        assert_eq!(project_key(&fake, &IntentArgs { origin: Some("".into()), project: Some("/p".into()), ..Default::default() }).as_deref(), Some("/p"));
    }

    #[test]
    fn a_core_that_never_had_a_network_does_not_reach_the_engine() {
        let fake = Fake::default();
        let none = data_folder(false);
        assert!(prepare(&fake, "worktree.create", &args(), &none, &none, &|_| {}).unwrap().is_none());
        assert!(fake.calls().is_empty());
        let _ = std::fs::remove_dir_all(none);
    }

    #[test]
    fn an_intent_with_a_network_records_it_first_and_check_never_starts_a_namespace() {
        let fake = Fake::default();
        let folder = data_folder(false);
        let with = IntentArgs { network: Some(vpn()), ..args() };
        assert!(prepare(&fake, "worktree.check", &with, &folder, &folder, &|_| {}).unwrap().is_none());
        assert_eq!(fake.calls(), ["set_project github.com/me/shop None Vpn"]);
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn git_that_reaches_a_remote_runs_in_the_namespace_after_the_record() {
        let fake = Fake::default();
        let folder = data_folder(false);
        for intent in ["worktree.create", "git.pull", "git.commitAndPush"] {
            let with = IntentArgs { network: Some(vpn()), ..args() };
            let scope = prepare(&fake, intent, &with, &folder, &folder, &|_| {}).unwrap();
            assert!(scope.is_some(), "{intent}");
        }
        assert_eq!(&fake.calls()[..4], ["set_project github.com/me/shop None Vpn", "available Vpn", "ensure github.com/me/shop 60s", "set_project github.com/me/shop None Vpn"]);
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn local_intents_never_wait_for_the_tunnel() {
        let fake = Fake { ensure_error: Some("down".into()), ..Default::default() };
        let folder = data_folder(false);
        let with = IntentArgs { network: Some(vpn()), ..args() };
        for intent in ["worktree.list", "worktree.remove", "worktree.pendingWork", "git.status", "fs.index"] {
            assert!(prepare(&fake, intent, &with, &folder, &folder, &|_| {}).unwrap().is_none(), "{intent}");
        }
        assert!(fake.calls().iter().all(|call| call.starts_with("set_project")));
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn the_host_mode_and_unknown_projects_stay_on_the_hosts_network() {
        let fake = Fake::default();
        let folder = data_folder(true);
        let host = IntentArgs { network: Some(ProjectNetwork { mode: NetworkMode::Host, profile: None }), ..args() };
        assert!(prepare(&fake, "git.pull", &host, &folder, &folder, &|_| {}).unwrap().is_none());
        // No network on the intent and none recorded.
        assert!(prepare(&fake, "git.pull", &args(), &folder, &folder, &|_| {}).unwrap().is_none());
        assert!(!fake.calls().iter().any(|call| call.starts_with("ensure") || call.starts_with("available")));
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_recorded_network_applies_to_an_intent_that_carries_none() {
        let fake = Fake { statuses: vec![status("github.com/me/shop", NetworkMode::Isolated)], ..Default::default() };
        let folder = data_folder(true);
        assert!(prepare(&fake, "git.pull", &args(), &folder, &folder, &|_| {}).unwrap().is_some());
        assert_eq!(fake.calls(), ["available Isolated", "ensure github.com/me/shop 60s"]);
        // A git intent about a worktree alone finds its project through its folder.
        let fake = Fake { folders: vec![("/srv/shop".into(), "github.com/me/shop".into(), vpn())], ..Default::default() };
        let worktree = IntentArgs { worktree: Some("/srv/shop-worktrees/fix".into()), ..Default::default() };
        assert!(prepare(&fake, "git.pull", &worktree, &folder, &folder, &|_| {}).unwrap().is_none(), "outside the clone's folder");
        let inside = IntentArgs { worktree: Some("/srv/shop/sub".into()), ..Default::default() };
        assert!(prepare(&fake, "git.pull", &inside, &folder, &folder, &|_| {}).unwrap().is_some());
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn what_cannot_be_given_is_invalid_with_the_reason() {
        let folder = data_folder(false);
        let with = IntentArgs { network: Some(vpn()), ..args() };
        let mac = Fake { available: Some("Needs a Linux host.".into()), ..Default::default() };
        let error = prepare(&mac, "worktree.create", &with, &folder, &folder, &|_| {}).err().unwrap();
        assert_eq!((error.code.as_str(), error.message.as_str()), ("invalid", "Needs a Linux host."));
        let waiting = Fake { ensure_error: Some("Sign in to the VPN “work”.".into()), ..Default::default() };
        let error = prepare(&waiting, "git.pull", &with, &folder, &folder, &|_| {}).err().unwrap();
        assert_eq!((error.code.as_str(), error.message.as_str()), ("invalid", "Sign in to the VPN “work”."));
        // A VPN with no profile is refused before anything is recorded.
        let bare = IntentArgs { network: Some(ProjectNetwork { mode: NetworkMode::Vpn, profile: None }), ..args() };
        assert_eq!(prepare(&Fake::default(), "git.pull", &bare, &folder, &folder, &|_| {}).err().unwrap().code, "invalid");
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_clone_from_the_phone_uses_the_network_a_board_recorded() {
        let folder = data_folder(true);
        let fake = Fake { statuses: vec![status("github.com/me/shop", NetworkMode::Vpn)], ..Default::default() };
        assert!(scope_for_clone(&fake, "https://github.com/me/shop.git", &folder, &|_| {}).unwrap().is_some());
        assert!(scope_for_clone(&fake, "https://github.com/me/other.git", &folder, &|_| {}).unwrap().is_none());
        let refused = Fake { available: Some("no pasta".into()), statuses: fake.statuses.clone(), ..Default::default() };
        assert_eq!(scope_for_clone(&refused, "https://github.com/me/shop.git", &folder, &|_| {}).err().as_deref(), Some("no pasta"));
        let none = data_folder(false);
        assert!(scope_for_clone(&fake, "https://github.com/me/shop.git", &none, &|_| {}).unwrap().is_none());
        let _ = std::fs::remove_dir_all(folder);
        let _ = std::fs::remove_dir_all(none);
    }

    #[test]
    fn the_command_line_keys_a_url_by_its_origin_and_a_folder_by_its_clone() {
        assert_eq!(key_for_target("git@GitHub.com:me/shop.git"), ("github.com/me/shop".to_string(), None));
        let folder = data_folder(false);
        // A folder with no origin is its own key.
        let bare = folder.canonicalize().unwrap();
        assert_eq!(key_for_target(&folder.to_string_lossy()), (bare.to_string_lossy().into_owned(), Some(bare.clone())));
        let git = |arguments: &[&str]| assert!(std::process::Command::new("git").arg("-C").arg(&folder).args(arguments).output().unwrap().status.success());
        git(&["init", "-q"]);
        git(&["remote", "add", "origin", "https://github.com/me/shop.git"]);
        assert_eq!(key_for_target(&folder.to_string_lossy()), ("github.com/me/shop".to_string(), Some(bare)));
        let _ = std::fs::remove_dir_all(folder);
    }

    fn profile(id: &str) -> VpnProfile {
        VpnProfile { id: id.into(), name: "Work".into(), server: "vpn.example.com".into(), protocol: "anyconnect".into(), username: Some("me".into()), auth: VpnAuth::Password }
    }

    #[test]
    fn profile_intents_check_what_becomes_a_file_name() {
        let fake = Fake::default();
        let home = Path::new("/");
        let set = |id: &str| perform(&fake, "network.profile.set", &IntentArgs { vpn_profile: Some(profile(id)), vpn_secret: Some(VpnSecret { secret: Some("pw".into()), totp: None , config: None }), ..Default::default() }, home, home);
        assert!(set("work-1").is_ok());
        for bad in ["", "../x", "a/b", ".hidden", "sp ace"] {
            assert_eq!(set(bad).err().unwrap().code, "invalid", "{bad:?}");
        }
        assert_eq!(fake.calls(), ["set_profile work-1 true"]);
        let remove = |id: Option<&str>| perform(&fake, "network.profile.remove", &IntentArgs { profile_id: id.map(String::from), ..Default::default() }, home, home);
        assert!(remove(Some("work-1")).is_ok());
        assert_eq!(remove(Some("../x")).err().unwrap().code, "invalid");
        assert_eq!(remove(None).err().unwrap().code, "invalid");
        let odd = IntentArgs { vpn_profile: Some(VpnProfile { server: "--script=x".into(), ..profile("p") }), ..Default::default() };
        assert_eq!(perform(&fake, "network.profile.set", &odd, home, home).err().unwrap().code, "invalid");
        let odd = IntentArgs { vpn_profile: Some(VpnProfile { protocol: "gp --x".into(), ..profile("p") }), ..Default::default() };
        assert_eq!(perform(&fake, "network.profile.set", &odd, home, home).err().unwrap().code, "invalid");
    }

    #[test]
    fn an_openvpn_profile_needs_its_file_once_and_any_server_text() {
        let home = Path::new("/nonexistent-home");
        let fake = Fake::default();
        let openvpn = |server: &str| VpnProfile { protocol: "openvpn".into(), server: server.into(), ..profile("ovpn") };
        let set = |profile: VpnProfile, config: Option<&str>| {
            let secret = config.map(|config| VpnSecret { config: Some(config.into()), ..Default::default() });
            perform(&fake, "network.profile.set", &IntentArgs { vpn_profile: Some(profile), vpn_secret: secret, ..Default::default() }, home, home)
        };
        assert!(set(openvpn("From the .ovpn file"), Some("client\nremote vpn.example.com 1194\n")).is_ok());
        let missing = set(openvpn("vpn"), None).err().unwrap();
        assert_eq!((missing.code.as_str(), missing.message.as_str()), ("invalid", "Import the server's .ovpn file."));
        assert_eq!(set(openvpn("vpn"), Some("  \n")).err().unwrap().message, "Import the server's .ovpn file.");
        assert_eq!(set(openvpn(" "), Some("client")).err().unwrap().code, "invalid");
        let huge = "x".repeat(CONFIG_LIMIT + 1);
        assert!(set(openvpn("vpn"), Some(&huge)).err().unwrap().message.contains("too large"));
        assert!(set(openvpn("vpn"), Some(&"x".repeat(CONFIG_LIMIT))).is_ok());
        // Other protocols need no file.
        assert!(set(profile("plain"), None).is_ok());

        // A secret already saved keeps the file: the profile can change without importing it again.
        let data = data_folder(false);
        std::fs::create_dir_all(data.join("networks/secrets")).unwrap();
        std::fs::write(data.join("networks/secrets/ovpn.json"), "{}").unwrap();
        let args = IntentArgs { vpn_profile: Some(openvpn("vpn")), ..Default::default() };
        assert!(perform(&fake, "network.profile.set", &args, home, &data).is_ok());
        let _ = std::fs::remove_dir_all(data);
    }

    #[test]
    fn the_board_hears_the_network_is_connecting_before_the_wait_and_an_error_ends_the_intent() {
        let folder = data_folder(false);
        let with = IntentArgs { network: Some(vpn()), ..args() };
        let heard = Mutex::new(Vec::new());
        let say = |progress: IntentProgress| heard.lock().unwrap().push((progress.step, progress.line.unwrap_or_default()));
        let fake = Fake::default();
        assert!(prepare(&fake, "worktree.create", &with, &folder, &folder, &say).unwrap().is_some());
        assert_eq!(*heard.lock().unwrap(), [("network".to_string(), "Connecting the project's VPN…".to_string())]);
        // Said after the checks and before the wait.
        assert_eq!(fake.calls(), ["set_project github.com/me/shop None Vpn", "available Vpn", "ensure github.com/me/shop 60s", "set_project github.com/me/shop None Vpn"][..3]);
        // The wait's error is the intent's: `invalid`, with the message.
        heard.lock().unwrap().clear();
        let failing = Fake { ensure_error: Some("The VPN refused the sign-in.".into()), ..Default::default() };
        let error = prepare(&failing, "worktree.create", &with, &folder, &folder, &say).err().unwrap();
        assert_eq!((error.code.as_str(), error.message.as_str()), ("invalid", "The VPN refused the sign-in."));
        assert_eq!(heard.lock().unwrap().len(), 1);
        // The host's own network says nothing.
        heard.lock().unwrap().clear();
        let host = IntentArgs { network: Some(ProjectNetwork { mode: NetworkMode::Host, profile: None }), ..args() };
        assert!(prepare(&fake, "worktree.create", &host, &folder, &folder, &say).unwrap().is_none());
        assert!(heard.lock().unwrap().is_empty());
        assert_eq!(PATIENCE, Duration::from_secs(60));
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn network_set_records_and_answers_with_that_projects_status_and_status_lists_all() {
        let fake = Fake { statuses: vec![status("github.com/me/shop", NetworkMode::Vpn), status("/other", NetworkMode::Isolated)], ..Default::default() };
        let home = Path::new("/nonexistent-home");
        let set = IntentArgs { network: Some(vpn()), ..args() };
        let answer = perform(&fake, "network.set", &set, home, home).unwrap();
        assert_eq!(answer.networks.unwrap().len(), 1);
        assert!(fake.calls()[0].starts_with("set_project github.com/me/shop"));
        assert_eq!(perform(&fake, "network.set", &IntentArgs { network: None, ..args() }, home, home).err().unwrap().code, "invalid");
        assert_eq!(perform(&fake, "network.set", &IntentArgs { project: None, origin: None, network: Some(vpn()), ..Default::default() }, home, home).err().unwrap().code, "invalid");
        assert_eq!(perform(&fake, "network.status", &IntentArgs::default(), home, home).unwrap().networks.unwrap().len(), 2);
    }
}
