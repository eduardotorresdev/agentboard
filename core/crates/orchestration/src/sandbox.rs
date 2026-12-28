//! On a host, each worktree's programs run in a sandbox of their own (bubblewrap): the system
//! is read-only, and of the other worktrees and of the core's own data (the account token, the
//! tools key) they see nothing. Home stays writable, as agents keep their settings, caches and
//! logins there, and so does `/tmp`, where they leave files for the core to pick up.
//!
//! It keeps worktrees out of each other's way and the host's own program, service and logins
//! out of their reach. It is not a wall against a program that means harm: the network is
//! shared, whoever can reach Docker can leave (see `AGENTBOARD_SANDBOX_DOCKER`), and home is
//! shared. What a board runs about a project (git) runs in such a sandbox too (`wrap_command`).

use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use runtime::LaunchSpec;

use crate::project_network::{self, Namespace, NetworkMode};

/// How long a command a board runs (git, from its own thread) waits for its project's network
/// (a VPN signing in) before it is told why not.
const NETWORK_PATIENCE: std::time::Duration = std::time::Duration::from_secs(60);

/// The namespace of the network `folder`'s project asked for; `Ok(None)` for the host's own.
/// An error says why the network isn't there: the program must then not run at all, not on the
/// host's network instead. With `block`, waits for a VPN to be up (only from a thread of its
/// own); without, only starts it, and the `bool` says the program must wait for it itself
/// (`agentboard network-wait`) before it runs.
fn project_namespace(folder: &Path, block: bool) -> Result<Option<(Namespace, bool)>, String> {
    if !cfg!(target_os = "linux") {
        return Ok(None);
    }
    let networks = project_network::shared();
    match networks.for_folder(folder) {
        Some((key, network)) if network.mode != NetworkMode::Host => {
            if block {
                Ok(networks.ensure(&key, NETWORK_PATIENCE)?.map(|namespace| (namespace, false)))
            } else {
                Ok(networks.start(&key)?.map(|namespace| (namespace, network.mode == NetworkMode::Vpn)))
            }
        }
        _ => Ok(None),
    }
}

/// A program that says `reason` and fails, in place of one that can't run safely.
fn refusal(reason: &str) -> (String, Vec<String>) {
    ("/bin/sh".to_string(), ["-c", "printf '%s\n' \"$1\"; exit 1", "sh", reason].map(String::from).to_vec())
}

const NEEDS_SANDBOX: &str = "This project has a network of its own, which needs the sandbox (bubblewrap), and the sandbox isn't available.";

/// `bwrap`'s own arguments run in `namespace` as the user: one bwrap, the nested one inside the
/// namespace's user, is the sandbox. With `wait`, `agentboard network-wait` sits between the
/// `nsenter` and the `bwrap`: the program starts only once the project's VPN is up.
fn in_namespace(namespace: &Namespace, bwrap: &str, arguments: Vec<String>, wait: Option<&Path>) -> (String, Vec<String>) {
    let mut list = match wait {
        Some(executable) => namespace.enter_when_up(executable),
        None => namespace.enter(),
    };
    list.extend(namespace.user_arguments(bwrap));
    list.extend(arguments);
    (list.remove(0), list)
}

/// `spec` as it runs for `worktree`: inside a sandbox where one can be made, as it is otherwise
/// (not Linux, no working `bwrap`, or `AGENTBOARD_SANDBOX=0`). In the project's network when it
/// has one of its own.
/// Never waits for a VPN here (this runs when a card's program starts, on the core's service
/// thread): the network is started, and the program's own launch waits for it.
pub fn wrap(spec: LaunchSpec, worktree: &str, data_folder: &Path) -> LaunchSpec {
    let (namespace, wait) = match project_namespace(Path::new(worktree), false) {
        Ok(Some((namespace, wait))) => (Some(namespace), wait),
        Ok(None) => (None, false),
        Err(reason) => {
            let (executable, arguments) = refusal(&reason);
            return LaunchSpec { executable, arguments, ..spec };
        }
    };
    // The board's tools listen on the host's loopback, which the namespace's own hides.
    let spec = match namespace.as_ref().and_then(Namespace::host_address) {
        Some(host) => to_host(spec, &host),
        None => spec,
    };
    let (Some(bwrap), Some(home)) = (bwrap(), std::env::var_os("HOME").map(PathBuf::from)) else {
        if namespace.is_some() {
            let (executable, arguments) = refusal(NEEDS_SANDBOX);
            return LaunchSpec { executable, arguments, ..spec };
        }
        return spec;
    };
    let worktree = Path::new(worktree);
    let visible: Vec<PathBuf> = repository(worktree, &home, data_folder).into_iter().chain([worktree.to_path_buf()]).collect();
    let etc = namespace.as_ref().map(Namespace::etc_binds).unwrap_or_default();
    let mut environment = spec.environment;
    if let Some(cache) = package_cache(worktree) {
        // The user's own choice stays.
        environment.entry("BUN_INSTALL_CACHE_DIR".into()).or_insert_with(|| cache.join("bun").to_string_lossy().into_owned());
    }
    let mut arguments = arguments(&home, &visible, data_folder, Some(&spec.directory), &etc);
    arguments.push(spec.executable);
    arguments.extend(spec.arguments);
    let waiter = if wait { project_network::helper_executable().ok() } else { None };
    let (executable, arguments) = match &namespace {
        Some(namespace) => in_namespace(namespace, bwrap, arguments, waiter.as_deref()),
        None => (bwrap.to_string(), arguments),
    };
    LaunchSpec { executable, arguments, environment, directory: spec.directory }
}

/// The folder in a git worktree where its programs keep what installs link from. Linux refuses
/// a hard link between two mounts, even of one disk, and a worktree is a mount of its own in the
/// sandbox: from the cache in home, bun copies every package into each `node_modules`; from here
/// it links, in this worktree and in those agents make inside it. pnpm already does this by
/// itself (a store in the worktree), and npm always copies.
/// Only in a git worktree, whose git never sees it: a loose workspace is moved whole to another
/// host, and would take the cache along. `None` when the folder can't be had.
fn package_cache(worktree: &Path) -> Option<PathBuf> {
    if !worktree.join(".git").exists() {
        return None;
    }
    let cache = worktree.join(".agentboard-cache");
    let _ = std::fs::create_dir(&cache);
    // Programs inside write here, and this runs outside: a link they left is never followed, and
    // only a file that isn't there yet is written.
    if !std::fs::symlink_metadata(&cache).is_ok_and(|found| found.is_dir()) {
        return None;
    }
    let ignore = cache.join(".gitignore");
    if let Ok(mut file) = std::fs::OpenOptions::new().write(true).create_new(true).open(&ignore) {
        let _ = std::io::Write::write_all(&mut file, b"*\n");
    }
    ignore.exists().then_some(cache)
}

/// `spec` with its links to the host's loopback (the board's tools, in arguments and environment)
/// pointed at `host`, the address that reaches it from a project's namespace.
/// shortcut: rewrites any `http://127.0.0.1:` the launch names, not only the tools'; fine while
/// agents are launched with no other loopback link.
fn to_host(spec: LaunchSpec, host: &str) -> LaunchSpec {
    let point = |text: String| text.replace("http://127.0.0.1:", &format!("http://{host}:"));
    LaunchSpec {
        arguments: spec.arguments.into_iter().map(point).collect(),
        environment: spec.environment.into_iter().map(|(key, value)| (key, point(value))).collect(),
        ..spec
    }
}

/// Where `bwrap` is, if it can make a sandbox here: Ubuntu forbids it until `agentboard setup`
/// allowed it (AppArmor).
fn probe() -> Option<String> {
    if !cfg!(target_os = "linux") || std::env::var("AGENTBOARD_SANDBOX").is_ok_and(|value| value == "0") {
        return None;
    }
    ["/usr/bin/bwrap", "/usr/local/bin/bwrap"].into_iter().find(|path| {
        std::process::Command::new(path)
            .args(["--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "/bin/true"])
            .stdin(std::process::Stdio::null())
            .output()
            .is_ok_and(|output| output.status.success())
    }).map(String::from)
}

/// A command a board runs about `folder` (git in a clone or a worktree, a file read), inside a
/// sandbox that sees the project `folder` belongs to, its clone and its worktrees, and no other:
/// what the worktrees' programs left there (git hooks, settings) then runs with no more reach
/// than they had. As it is when `folder` is no project's, or no sandbox can be made.
pub fn wrap_command(folder: &str, executable: String, arguments: Vec<String>, directory: Option<&str>, data_folder: &Path) -> (String, Vec<String>) {
    let namespace = match project_namespace(Path::new(folder), true) {
        Ok(namespace) => namespace.map(|(namespace, _)| namespace),
        Err(reason) => return refusal(&reason),
    };
    let (Some(bwrap), Some(home)) = (bwrap(), std::env::var_os("HOME").map(PathBuf::from)) else {
        return if namespace.is_some() { refusal(NEEDS_SANDBOX) } else { (executable, arguments) };
    };
    let projects = home.join("agentboard/projects");
    let visible = match Path::new(folder).strip_prefix(&projects).ok().and_then(|inside| inside.components().next()) {
        Some(entry) => {
            let name = entry.as_os_str().to_string_lossy();
            let name = name.strip_suffix("-worktrees").unwrap_or(&name);
            let visible = [projects.join(name), projects.join(format!("{name}-worktrees"))];
            // Made here: one made inside, under the hidden `~/agentboard`, would vanish with the sandbox.
            let _ = std::fs::create_dir_all(&visible[1]);
            visible.to_vec()
        }
        // A project elsewhere on a network of its own: its folder alone.
        None if namespace.is_some() => vec![PathBuf::from(folder)],
        None => return (executable, arguments),
    };
    let etc = namespace.as_ref().map(Namespace::etc_binds).unwrap_or_default();
    let mut list = self::arguments(&home, &visible, data_folder, directory, &etc);
    list.push(executable);
    list.extend(arguments);
    match &namespace {
        Some(namespace) => in_namespace(namespace, bwrap, list, None),
        None => (bwrap.to_string(), list),
    }
}

fn bwrap() -> Option<&'static str> {
    static BWRAP: OnceLock<Option<String>> = OnceLock::new();
    BWRAP.get_or_init(probe).as_deref()
}

/// The git folder a linked worktree's commits go to (its repository's). Never taken on the
/// word of the worktree's `.git` file alone: programs inside write that file, and what it named
/// would be theirs to write at the next launch.
fn repository(worktree: &Path, home: &Path, data_folder: &Path) -> Option<PathBuf> {
    let boards = home.join("agentboard");
    // A board's worktree: `projects/<name>-worktrees/<x>`, its repository `projects/<name>/.git`.
    if let Ok(inside) = worktree.strip_prefix(boards.join("projects")) {
        let name = inside.components().next()?.as_os_str().to_str()?.strip_suffix("-worktrees")?;
        return Some(boards.join("projects").join(name).join(".git"));
    }
    // Elsewhere, what the file says, if it is a repository's folder and nothing kept from them.
    // shortcut: checked here, bound later by path: a program still inside could swap the folder for a link in between; refuse or bind by descriptor when a Mac becomes a host.
    let text = std::fs::read_to_string(worktree.join(".git")).ok()?;
    let folder = std::fs::canonicalize(text.strip_prefix("gitdir:")?.trim()).ok()?;
    let repository = folder.parent().filter(|parent| parent.ends_with(".git/worktrees"))?.parent()?;
    let kept = KEPT_FOLDERS.iter().map(|name| home.join(name)).chain([data_folder.to_path_buf(), boards, home.join(".local/bin")]);
    let safe = !kept.into_iter().any(|kept| repository.starts_with(std::fs::canonicalize(&kept).unwrap_or(kept)));
    safe.then(|| repository.to_path_buf())
}

/// What would run outside the sandbox later, were it written from inside: the host's own
/// service, who may log in, git's own settings, the shell's start files. Read-only inside;
/// the folders and git's settings are made when absent (or a program inside would make them),
/// the shell's files are not: an empty one would change how the user's own shell starts.
const KEPT_FOLDERS: [&str; 5] = [".config/systemd", ".local/share/systemd", ".config/autostart", ".ssh", ".config/git"];
const KEPT_FILES: [&str; 10] = [".local/bin/agentboard", ".gitconfig", ".profile", ".bashrc", ".bash_profile", ".bash_login", ".bash_logout", ".zshrc", ".zprofile", ".zshenv"];

/// The graphics cards' device files in `dev`, which the sandbox's own `/dev` lacks: without them
/// programs inside (Blender, CUDA) only have the processor. The system's permissions still apply.
fn graphics_devices(dev: &Path) -> Vec<PathBuf> {
    let mut found: Vec<PathBuf> = std::fs::read_dir(dev).into_iter().flatten().flatten()
        .filter(|entry| entry.file_name().to_str().is_some_and(|name| name == "dri" || name.starts_with("nvidia")))
        .map(|entry| entry.path())
        .collect();
    found.sort();
    found
}

/// `visible`: what of `~/agentboard` the programs see and write, the rest of it hidden.
/// `extra`: arguments that must come right after the system's own bind (a project network's
/// `/etc` files, read from the data folder that a later `--tmpfs` hides).
fn arguments(home: &Path, visible: &[PathBuf], data_folder: &Path, directory: Option<&str>, extra: &[String]) -> Vec<String> {
    let text = |path: &Path| path.to_string_lossy().into_owned();
    let mut list: Vec<String> = ["--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc"].map(String::from).to_vec();
    list.extend(extra.iter().cloned());
    let bind = |list: &mut Vec<String>, flag: &str, from: &Path, to: &Path| list.extend([flag.to_string(), text(from), text(to)]);
    for device in graphics_devices(Path::new("/dev")) {
        bind(&mut list, "--dev-bind-try", &device, &device);
    }
    bind(&mut list, "--bind", home, home);
    bind(&mut list, "--bind", Path::new("/tmp"), Path::new("/tmp"));
    for folder in KEPT_FOLDERS.map(|name| home.join(name)) {
        let _ = std::fs::create_dir_all(&folder);
        bind(&mut list, "--ro-bind", &folder, &folder);
    }
    let settings = home.join(".gitconfig");
    if !settings.exists() {
        let _ = std::fs::write(&settings, "");
    }
    let own = std::env::current_exe().ok().filter(|path| path.starts_with(home));
    for file in KEPT_FILES.iter().map(|name| home.join(name)).chain(own).filter(|file| file.exists()) {
        bind(&mut list, "--ro-bind", &file, &file);
    }
    // The user's service manager answers on a socket here: asking it to run something is a way out.
    // SAFETY: getuid only reads.
    let session = PathBuf::from(format!("/run/user/{}", unsafe { libc::getuid() }));
    if session.is_dir() {
        list.extend(["--tmpfs".to_string(), text(&session)]);
    }
    // Docker is a way out too (a container can mount anything): `AGENTBOARD_SANDBOX_DOCKER=0`
    // takes it away from the worktrees' programs.
    if std::env::var("AGENTBOARD_SANDBOX_DOCKER").is_ok_and(|value| value == "0") && Path::new("/run/docker.sock").exists() {
        list.extend(["--ro-bind", "/dev/null", "/run/docker.sock"].map(String::from));
    }
    // Where a board puts a host's projects and their worktrees (docs/hosts.md).
    let projects = home.join("agentboard");
    let hides_projects = visible.iter().any(|path| path.starts_with(&projects));
    if hides_projects {
        list.extend(["--tmpfs".to_string(), text(&projects)]);
    }
    list.extend(["--tmpfs".to_string(), text(data_folder)]);
    // Back in from the data folder: the organizations' agent settings, which agents write, and
    // the private toolchain `agentboard setup` made (git, Node) and the agents' board skill
    // (`agent-plugin`), and the files the user pastes into a terminal (`attachments`), which
    // nothing inside may change.
    let organizations = data_folder.join("organizations");
    if organizations.is_dir() {
        bind(&mut list, "--bind", &organizations, &organizations);
    }
    // Made now: a folder that appears after the sandbox starts never shows inside it.
    let _ = std::fs::create_dir_all(data_folder.join("attachments"));
    for kept in ["tools", "agent-plugin", "attachments"].map(|name| data_folder.join(name)).iter().filter(|path| path.is_dir()) {
        bind(&mut list, "--ro-bind", kept, kept);
    }
    for path in visible.iter().filter(|path| path.exists()) {
        bind(&mut list, "--bind", path, path);
    }
    // Read-only once what is let back in has its place: a folder made there (`git worktree add
    // ../other`) would live in memory and vanish with the sandbox, while git kept its record.
    // Only this mount: the worktree and its repository, mounted over it, stay writable.
    if hides_projects {
        list.extend(["--remount-ro".to_string(), text(&projects)]);
    }
    // Processes of their own: the core and the other worktrees' programs can't be signalled or
    // read. Not a session of their own, though: the program would lose its terminal (no Ctrl+C,
    // no job control), and what it could type into that terminal only reaches itself.
    // No `--die-with-parent`: its PDEATHSIG fires when the core's thread that forked the program
    // ends, as every thread does when the core execs a newer binary in place, killing them all.
    // The program still ends with the core: its terminal hangs up.
    list.push("--unshare-pid".to_string());
    if let Some(directory) = directory {
        list.extend(["--chdir".to_string(), directory.to_string()]);
    }
    list.push("--".to_string());
    list
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_namespaced_agent_reaches_the_board_tools_through_the_gateway() {
        let spec = LaunchSpec {
            executable: "claude".into(),
            arguments: vec!["--mcp-config".into(), r#"{"url":"http://127.0.0.1:40605/mcp"}"#.into(), "--other".into()],
            environment: [("BOARD_TOOLS_URL".to_string(), "http://127.0.0.1:40605/mcp".to_string()), ("HOME".to_string(), "/home/me".to_string())].into(),
            directory: "/w".into(),
        };
        let moved = to_host(spec, "192.168.100.1");
        assert_eq!(moved.arguments[1], r#"{"url":"http://192.168.100.1:40605/mcp"}"#);
        assert_eq!(moved.environment["BOARD_TOOLS_URL"], "http://192.168.100.1:40605/mcp");
        assert_eq!(moved.environment["HOME"], "/home/me");
        assert_eq!((moved.executable.as_str(), moved.directory.as_str()), ("claude", "/w"));
    }

    #[test]
    fn a_worktree_sees_itself_and_its_repository_only() {
        let root = std::env::temp_dir().join(format!("sandbox-{}", std::process::id()));
        let home = root.join("home");
        let worktree = home.join("agentboard/projects/app-worktrees/fix");
        let data = home.join(".local/share/agentboard");
        std::fs::create_dir_all(&worktree).unwrap();
        std::fs::create_dir_all(data.join("organizations")).unwrap();
        std::fs::create_dir_all(data.join("agent-plugin")).unwrap();
        let repository = home.join("agentboard/projects/app/.git");
        std::fs::write(worktree.join(".git"), format!("gitdir: {}/worktrees/fix\n", repository.display())).unwrap();

        let visible = [repository.clone(), worktree.clone()];
        std::fs::create_dir_all(&repository).unwrap();
        let list = arguments(&home, &visible, &data, Some(&worktree.to_string_lossy()), &[]);
        let at = |flag: &str, path: &Path| list.windows(2).position(|pair| pair[0] == flag && pair[1] == path.to_string_lossy()).unwrap_or_else(|| panic!("{flag} {path:?} in {list:?}"));
        // Hidden first, then what is let back in over it.
        assert!(at("--bind", &home) < at("--tmpfs", &home.join("agentboard")));
        assert!(at("--tmpfs", &home.join("agentboard")) < at("--bind", &repository));
        assert!(at("--tmpfs", &home.join("agentboard")) < at("--bind", &worktree));
        // Read-only only after bwrap made the places of what is let back in.
        assert!(at("--bind", &worktree) < at("--remount-ro", &home.join("agentboard")));
        assert!(at("--tmpfs", &data) < at("--bind", &data.join("organizations")));
        assert!(at("--tmpfs", &data) < at("--ro-bind", &data.join("agent-plugin")));
        assert!(at("--tmpfs", &data) < at("--ro-bind", &data.join("attachments")));
        assert_eq!(&list[..3], ["--ro-bind", "/", "/"]);
        assert_eq!(list.last().unwrap(), "--");
        // A program must outlive the core's threads: an exec in place ends them all.
        assert!(list.contains(&"--unshare-pid".to_string()) && !list.contains(&"--die-with-parent".to_string()));
        // Git's settings and the kept folders are there, read-only; no shell file is made up.
        assert!(at("--ro-bind", &home.join(".gitconfig")) > 0 && at("--ro-bind", &home.join(".ssh")) > 0);
        assert!(!home.join(".bash_profile").exists() && !list.contains(&home.join(".bash_profile").to_string_lossy().into_owned()));

        // A project network's `/etc` files go in right after the root bind, before the data folder is hidden.
        let namespace = Namespace { holder: 7, folder: data.join("networks/abc") };
        let etc = namespace.etc_binds();
        let with = arguments(&home, &visible, &data, None, &etc);
        let (executable, merged) = in_namespace(&namespace, "/usr/bin/bwrap", with.clone(), None);
        assert!(executable.ends_with("nsenter"));
        let word = |text: &str| merged.iter().position(|word| word == text).unwrap();
        assert!(word("--unshare-user") < word("--ro-bind") && word("/etc/resolv.conf") < word("--tmpfs"));
        assert_eq!(merged.iter().filter(|word| word.ends_with("bwrap")).count(), 1, "one bwrap, not two");
        assert_eq!(&merged[merged.len() - with.len()..], &with[..]);
        // A VPN project's program waits for the tunnel between the nsenter and the bwrap.
        let (_, waiting) = in_namespace(&namespace, "/usr/bin/bwrap", with.clone(), Some(Path::new("/opt/agentboard")));
        let at = |text: &str| waiting.iter().position(|word| word == text).unwrap();
        assert!(at("network-wait") < at("--unshare-user") && waiting[at("network-wait") + 1].ends_with("networks/abc") && waiting[at("network-wait") + 2] == "--");
        assert_eq!(refusal("no VPN").1.last().unwrap(), "no VPN");

        // The worktree's own `.git` file doesn't choose what is bound.
        assert_eq!(super::repository(&worktree, &home, &data), Some(repository.clone()));
        std::fs::write(worktree.join(".git"), format!("gitdir: {}/x/y\n", data.display())).unwrap();
        assert_eq!(super::repository(&worktree, &home, &data), Some(repository.clone()));
        let outside = root.join("elsewhere");
        for hostile in [data.join(".git/worktrees/x"), home.join(".ssh/.git/worktrees/x"), home.join("agentboard/projects/other/.git/worktrees/x"), root.join("plain/a/b")] {
            std::fs::create_dir_all(&hostile).unwrap();
            std::fs::create_dir_all(&outside).unwrap();
            std::fs::write(outside.join(".git"), format!("gitdir: {}\n", hostile.display())).unwrap();
            assert_eq!(super::repository(&outside, &home, &data), None, "{hostile:?}");
        }
        let real = root.join("repo/.git/worktrees/x");
        std::fs::create_dir_all(&real).unwrap();
        std::fs::write(outside.join(".git"), format!("gitdir: {}\n", real.display())).unwrap();
        assert_eq!(super::repository(&outside, &home, &data), Some(std::fs::canonicalize(root.join("repo/.git")).unwrap()));
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn only_graphics_devices_are_let_in() {
        let dev = std::env::temp_dir().join(format!("sandbox-dev-{}", std::process::id()));
        std::fs::create_dir_all(dev.join("dri")).unwrap();
        for name in ["nvidia0", "nvidiactl", "nvidia-uvm", "sda", "mem", "kvm"] {
            std::fs::write(dev.join(name), "").unwrap();
        }
        assert_eq!(graphics_devices(&dev), ["dri", "nvidia-uvm", "nvidia0", "nvidiactl"].map(|name| dev.join(name)));
        assert!(graphics_devices(&dev.join("absent")).is_empty());
        let _ = std::fs::remove_dir_all(dev);
    }

    #[test]
    fn a_git_worktree_gets_a_package_cache_git_never_sees() {
        let root = std::env::temp_dir().join(format!("sandbox-cache-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let worktree = root.join("work");
        std::fs::create_dir_all(&worktree).unwrap();
        // A loose workspace has none.
        assert_eq!(package_cache(&worktree), None);
        assert!(!worktree.join(".agentboard-cache").exists());

        let git = |arguments: &[&str]| std::process::Command::new("git").arg("-C").arg(&worktree).args(arguments).output().unwrap();
        assert!(git(&["init", "-q"]).status.success());
        let cache = package_cache(&worktree).unwrap();
        std::fs::create_dir(cache.join("bun")).unwrap();
        std::fs::write(cache.join("bun/package"), "x").unwrap();
        assert_eq!(package_cache(&worktree), Some(cache.clone()), "the same one at the next launch");
        let status = git(&["status", "--porcelain", "--untracked-files=all"]);
        assert!(status.status.success() && status.stdout.is_empty(), "{}", String::from_utf8_lossy(&status.stdout));

        // Links a program left there lead the core nowhere.
        std::fs::remove_dir_all(&cache).unwrap();
        let outside = root.join("outside");
        std::fs::create_dir(&outside).unwrap();
        std::os::unix::fs::symlink(&outside, &cache).unwrap();
        assert_eq!(package_cache(&worktree), None);
        assert!(!outside.join(".gitignore").exists());
        std::fs::remove_file(&cache).unwrap();
        std::fs::create_dir(&cache).unwrap();
        std::fs::write(outside.join("kept"), "mine").unwrap();
        std::os::unix::fs::symlink(outside.join("kept"), cache.join(".gitignore")).unwrap();
        package_cache(&worktree);
        assert_eq!(std::fs::read_to_string(outside.join("kept")).unwrap(), "mine");
        let _ = std::fs::remove_dir_all(root);
    }

    /// In a real sandbox: a sibling worktree is refused instead of made in memory, and a file of
    /// the package cache links into a worktree made inside. Nothing to check without `bwrap`.
    #[test]
    fn a_sandboxed_worktree_links_its_packages_and_refuses_siblings() {
        let Some(bwrap) = bwrap() else { return };
        let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("sandbox-run-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let home = root.join("home");
        let worktree = home.join("agentboard/projects/app-worktrees/fix");
        let repository = home.join("agentboard/projects/app/.git");
        let data = home.join(".local/share/agentboard");
        for folder in [&worktree.join(".git"), &worktree.join("inner"), &repository, &data] {
            std::fs::create_dir_all(folder).unwrap();
        }
        let cache = package_cache(&worktree).unwrap();
        std::fs::write(cache.join("package"), "x").unwrap();
        std::fs::write(home.join("package"), "x").unwrap();

        let mut list = arguments(&home, &[repository, worktree.clone()], &data, Some(&worktree.to_string_lossy()), &[]);
        let script = "ln .agentboard-cache/package inner/linked && echo LINKED; ln ~/package inner/home 2>/dev/null || echo HOME_REFUSED; \
            mkdir ../sibling 2>/dev/null || echo SIBLING_REFUSED; touch here ../../app/.git/there ~/anywhere && echo WRITABLE";
        list.extend(["/bin/sh", "-c", script].map(String::from));
        let output = std::process::Command::new(bwrap).args(&list).env("HOME", &home).stdin(std::process::Stdio::null()).output().unwrap();
        let text = String::from_utf8_lossy(&output.stdout).into_owned();
        assert_eq!(text, "LINKED\nHOME_REFUSED\nSIBLING_REFUSED\nWRITABLE\n", "{}", String::from_utf8_lossy(&output.stderr));
        let _ = std::fs::remove_dir_all(root);
    }

    /// A launched program of a project on an `isolated` network, as `wrap` makes it. Run by hand
    /// as a regular user on a Linux host with the network tools (`/dev/net/tun` usable):
    /// `cargo test -p orchestration --lib smoke_wrap -- --ignored`.
    #[test]
    #[ignore]
    fn smoke_wrap_runs_a_program_in_its_projects_isolated_network() {
        let root = std::env::temp_dir().join(format!("sandbox-smoke-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let data = root.join("data");
        let worktree = root.join("work");
        std::fs::create_dir_all(&data).unwrap();
        std::fs::create_dir_all(&worktree).unwrap();
        // The core's shared networks live in the data folder of this environment.
        std::env::set_var("AGENTBOARD_HOME", &data);
        let key = worktree.to_string_lossy().into_owned();
        let networks = project_network::shared();
        networks.set_project(&key, None, project_network::ProjectNetwork { mode: NetworkMode::Isolated, profile: None }).unwrap();

        let script = format!("id -u; cat /etc/resolv.conf; ip -o link show | cut -d: -f2; echo LISTING $(ls -A {data}); test -e {data}/networks && echo SEES_DATA || echo NO_DATA; touch /usr/x 2>/dev/null && echo WRITES_SYSTEM || echo READONLY_SYSTEM; pwd", data = data.display());
        let spec = LaunchSpec { executable: "/bin/sh".into(), arguments: vec!["-c".into(), script], environment: Default::default(), directory: key.clone() };
        let started = std::time::Instant::now();
        let wrapped = wrap(spec, &key, &data);
        assert!(started.elapsed() < std::time::Duration::from_secs(20));
        assert!(wrapped.executable.ends_with("nsenter"), "{wrapped:?}");
        assert!(!wrapped.arguments.iter().any(|word| word == "network-wait"), "isolated has nothing to wait for");
        let output = std::process::Command::new(&wrapped.executable).args(&wrapped.arguments).current_dir(&wrapped.directory).stdin(std::process::Stdio::null()).output().unwrap();
        let text = String::from_utf8_lossy(&output.stdout).into_owned();
        networks.shutdown();
        assert!(output.status.success(), "{text}\n{}", String::from_utf8_lossy(&output.stderr));
        // SAFETY: getuid only reads.
        assert!(text.starts_with(&format!("{}\n", unsafe { libc::getuid() })), "runs as the user, not as the namespace's root: {text}");
        assert!(text.contains("nameserver 169.254.0.53"), "{text}");
        assert!(text.lines().any(|line| line.trim() == "eth0"), "{text}");
        assert!(text.contains("NO_DATA") && text.contains("LISTING attachments\n"), "the data folder is hidden (only what is let back in): {text}");
        assert!(text.contains("READONLY_SYSTEM"), "the sandbox's own restrictions still apply: {text}");
        assert!(text.trim_end().ends_with(&key), "{text}");
        let _ = std::fs::remove_dir_all(root);
    }
}
