//! `build.run` and `build.cancel` on the Mac (docs/mac-build.md): a mirror slot synced to the
//! caller's base and patch, one fixed `xcodebuild` command built from fields only, its lines as
//! progress, and what the result bundle says as the answer.

use std::cell::RefCell;
use std::collections::{HashMap, HashSet, VecDeque};
use std::io::{BufRead, BufReader};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Mutex;

use serde_json::Value;
use sha2::{Digest, Sha256};

use runtime::LaunchSpec;

use crate::board_protocol::{BuildArtifact, BuildDiagnostic, BuildTest, IntentArgs, IntentError, IntentProgress, IntentResult};
use crate::projects::git;

/// Running builds by id, for the whole run: the process group `build.cancel` kills, none between
/// two processes.
static RUNNING: Mutex<Option<HashMap<String, Option<i32>>>> = Mutex::new(None);
static CANCELLED: Mutex<Option<HashSet<String>>> = Mutex::new(None);

pub fn cancel(args: &IntentArgs) -> Result<IntentResult, IntentError> {
    let id = args.id.as_deref().ok_or_else(|| invalid("Missing “id”."))?;
    // RUNNING stays locked while the mark is set, so `execute` either sees the mark after it
    // records its group or its group is seen here.
    let running = RUNNING.lock().unwrap();
    let Some(group) = running.as_ref().and_then(|running| running.get(id).copied()) else {
        return Err(invalid("No such build is running."));
    };
    CANCELLED.lock().unwrap().get_or_insert_with(HashSet::new).insert(id.to_string());
    // No group yet: a kill of 0 would signal the core's own group.
    if let Some(group) = group.filter(|group| *group > 0) {
        // SAFETY: signals a process group this core started.
        unsafe { libc::kill(-group, libc::SIGKILL) };
    }
    Ok(IntentResult::default())
}

/// Registers `id` for the whole run; dropping it forgets the id in both maps, however the run ends.
struct Registered<'a>(&'a str);

fn register(id: &str) -> Registered<'_> {
    RUNNING.lock().unwrap().get_or_insert_with(HashMap::new).insert(id.into(), None);
    Registered(id)
}

impl Drop for Registered<'_> {
    fn drop(&mut self) {
        RUNNING.lock().unwrap().as_mut().map(|running| running.remove(self.0));
        CANCELLED.lock().unwrap().as_mut().map(|cancelled| cancelled.remove(self.0));
    }
}

fn cancelled(id: &str) -> bool {
    CANCELLED.lock().unwrap().as_ref().is_some_and(|cancelled| cancelled.contains(id))
}

fn stopped() -> IntentError {
    IntentError { code: "cancelled".into(), message: "The build was cancelled.".into() }
}

pub fn run(args: &IntentArgs, data: &Path, progress: &dyn Fn(IntentProgress)) -> Result<IntentResult, IntentError> {
    validate(args)?;
    let id = args.id.as_deref().unwrap_or_default();
    let remote = args.remote.as_deref().ok_or_else(|| invalid("Missing “remote”."))?;
    let base = args.base.as_deref().ok_or_else(|| invalid("Missing “base”."))?;
    let owner = owner(args)?;
    let slot_number = args.slot.unwrap_or(0);
    let mirror = mirror_folder(data, remote, owner);
    let slot = mirror.join("slots").join(slot_number.to_string());
    let outputs = data.join("build-outputs");
    prune(&outputs, std::time::SystemTime::now());
    let out = outputs.join(id);
    std::fs::create_dir_all(&outputs).map_err(|error| failed(error.to_string()))?;
    // A reused id would hand this build another one's folder, and so its archive to sign.
    std::fs::create_dir(&out).map_err(|error| if error.kind() == std::io::ErrorKind::AlreadyExists { invalid("This build id was already used.") } else { failed(error.to_string()) })?;
    std::fs::write(out.join("owner"), owner).map_err(|error| failed(error.to_string()))?;
    // After the id proved unused, so no other run's entry is dropped with this one.
    let _registered = register(id);

    let say = |step: &str, line: String| progress(IntentProgress { step: step.into(), share: None, line: Some(line) });
    say("sync", format!("Syncing {base}"));
    own_folders(&mirror, slot_number)?;
    let patch = args.patch.as_ref().map(|patch| patch.0.as_slice()).unwrap_or_default();
    // Changes too large for a message are a pack the app left on this Mac, `state` its commit.
    let pack = args.path.as_deref().map(|path| args.state.as_deref().filter(|state| is_commit(state)).map(|state| (Path::new(path), state)).ok_or_else(|| invalid("Invalid “state”."))).transpose()?;
    let ios_tracked = sync(remote, base, if pack.is_some() { &[] } else { patch }, pack, &mirror, &slot, &out, args.directory.as_deref()).inspect_err(|error| {
        // The relay sends everything under the same id: its folder must be free again.
        if error.code == "stale" {
            let _ = std::fs::remove_dir_all(&out);
        }
    })?;

    let folder = app_folder(&slot, args.directory.as_deref())?;
    let device = target(args, || simulator(&mirror, slot_number))?;
    let derived = mirror.join("DerivedData").join(slot_number.to_string());
    let package = own_file(&folder.join("package.json")).and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok()).filter(|package| listed(package, "react-native") || listed(package, "expo"));
    let caches = mirror.join("caches");
    let profile = if cfg!(target_os = "macos") {
        let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
        // Made here, outside the sandbox, which lets a build write in them but not make their parents.
        let _ = std::fs::create_dir_all(&derived);
        let _ = std::fs::create_dir_all(&caches);
        Some(profile(&home, data, &mirror, slot_number, &out, device.as_deref())?)
    } else {
        None
    };
    let real_slot = slot.canonicalize().map_err(|error| failed(error.to_string()))?;
    let prepared = preparation(package.as_ref(), &folder);
    let pnpm = package.is_some() && dependencies(&folder, &real_slot).1[0] == "pnpm";
    let caches = caches.canonicalize().unwrap_or(caches);
    let environment = if prepared.is_some() { environment(&user_path(), std::env::var("LANG").ok().as_deref(), &caches, pnpm) } else { HashMap::new() };
    let launch = |command: &[String], directory: &Path| launch(command, directory, &environment, &slot, data, profile.as_deref());
    if let Some(prepared) = prepared {
        let path = environment.get("PATH").cloned().unwrap_or_default();
        let step = |name: &str, command: &[String], directory: &Path| -> Result<(i64, VecDeque<String>), IntentError> {
            installed(&command[0], &path)?;
            say(name, command.join(" "));
            let tail = RefCell::new(VecDeque::new());
            let exit = execute(id, &launch(command, directory), &|line| {
                keep(&mut tail.borrow_mut(), &line);
                say(name, line)
            })?;
            Ok((exit, tail.into_inner()))
        };
        let stamps = mirror.join("stamps").join(slot_number.to_string());
        if let Some((exit, command, log)) = prepare(&folder, &real_slot, prepared, ios_tracked, &stamps, &step)? {
            return Ok(IntentResult { id: Some(id.into()), exit: Some(exit), diagnostics: Some(Vec::new()), tests: Some(Vec::new()), artifacts: Some(Vec::new()), command: Some(command), state: args.state.clone(), log: Some(log.into()), ..Default::default() });
        }
    }
    let container = container(args, &folder, package.is_some())?;
    let destination = destination(args.destination.as_deref(), device.as_deref());
    let command = command(args, container.as_ref().map(|(flag, path)| (*flag, path.as_str())), &destination, &derived, &out);
    let _ = std::fs::remove_dir_all(out.join("result.xcresult"));

    let step = if args.action.as_deref() == Some("test") { "test" } else { "build" };
    let spec = launch(&command, &folder);
    let tail = RefCell::new(VecDeque::new());
    let exit = execute(id, &spec, &|line| {
        keep(&mut tail.borrow_mut(), &line);
        say(step, line)
    })?;

    say("collect", "Reading the result bundle".into());
    let bundle = out.join("result.xcresult");
    let files = slot_git(&mirror, &slot, &["ls-files"]).unwrap_or_default();
    let diagnostics = xcresult(&["get", "build-results"], &bundle).map(|json| diagnostics(&json, &slot)).unwrap_or_default();
    let mut artifacts = Vec::new();
    let mut tests = Vec::new();
    let mut warning = None;
    if args.destination.as_deref() == Some("simulator") && exit == 0 {
        match product(&derived, args.configuration.as_deref().unwrap_or("Debug"), args.app.as_deref()) {
            Ok(chosen) => match copy_app(&chosen, &out, id) {
                Ok(app) => artifacts.push(app),
                Err(message) => warning = Some(message),
            },
            Err(message) => warning = Some(message),
        }
    }
    if step == "test" {
        let shots = screenshots(&bundle, &out);
        tests = xcresult(&["get", "test-results", "tests"], &bundle).map(|json| failing_tests(&json, &slot, &files)).unwrap_or_default();
        for test in &mut tests {
            if let Some(artifact) = test.screenshot.take().and_then(|identifier| shots.get(&identifier).and_then(|file| artifact(id, "screenshot", &out, file))) {
                test.screenshot = Some(artifact.id.clone());
                artifacts.push(artifact);
            }
        }
    }
    artifacts.extend(artifact(id, "xcresult", &out, &bundle));
    artifacts.extend(artifact(id, "archive", &out, &out.join("App.xcarchive")));
    let xcode = Command::new("xcodebuild").arg("-version").output().ok().map(|output| String::from_utf8_lossy(&output.stdout).lines().next().unwrap_or_default().to_string());
    Ok(IntentResult {
        id: Some(id.into()),
        exit: Some(exit),
        diagnostics: Some(diagnostics),
        tests: Some(tests),
        artifacts: Some(artifacts),
        command: Some(command),
        state: args.state.clone(),
        xcode,
        warning,
        log: log(exit, tail.into_inner()),
        ..Default::default()
    })
}

/// Deletes build outputs older than a day, or a week when they hold an archive (mac_sign may
/// still want it).
fn prune(outputs: &Path, now: std::time::SystemTime) {
    const DAY: u64 = 24 * 60 * 60;
    for entry in std::fs::read_dir(outputs).into_iter().flatten().flatten() {
        let path = entry.path();
        let age = entry.metadata().and_then(|meta| meta.modified()).ok().and_then(|modified| now.duration_since(modified).ok());
        let keep = if path.join("App.xcarchive").exists() { 7 * DAY } else { DAY };
        if age.is_some_and(|age| age.as_secs() > keep) {
            let _ = if path.is_dir() { std::fs::remove_dir_all(&path) } else { std::fs::remove_file(&path) };
        }
    }
}

/// Who asked for a build or a signature: a host's id or `local`. It names a mirror folder.
pub(crate) fn owner(args: &IntentArgs) -> Result<&str, IntentError> {
    let owner = args.owner.as_deref().ok_or_else(|| invalid("Missing “owner”."))?;
    let fine = (1..=64).contains(&owner.len()) && owner.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-');
    fine.then_some(owner).ok_or_else(|| invalid("Invalid “owner”."))
}

/// The owner's clone of `remote`, so two owners share no clone, slot or DerivedData; `local`
/// keeps the folder it had before owners.
fn mirror_folder(data: &Path, remote: &str, owner: &str) -> PathBuf {
    let key = hex(&Sha256::digest(remote.as_bytes()));
    data.join("build-mirrors").join(if owner == "local" { key } else { format!("{key}-{owner}") })
}

/// The fields that become paths or arguments, checked before anything runs.
fn validate(args: &IntentArgs) -> Result<(), IntentError> {
    let id = args.id.as_deref().ok_or_else(|| invalid("Missing “id”."))?;
    if id.is_empty() || id.starts_with('.') || !id.chars().all(|c| c.is_ascii_alphanumeric() || "._-".contains(c)) {
        return Err(invalid("Invalid “id”."));
    }
    owner(args)?;
    let scheme = args.scheme.as_deref().ok_or_else(|| invalid("Missing “scheme”."))?;
    for (name, value) in [("scheme", Some(scheme)), ("configuration", args.configuration.as_deref()), ("project", args.project.as_deref()), ("workspace", args.workspace.as_deref()), ("directory", args.directory.as_deref())] {
        if value.is_some_and(|value| !plain(value)) {
            return Err(invalid(format!("Invalid “{name}”.")));
        }
    }
    for (name, value) in [("project", args.project.as_deref()), ("workspace", args.workspace.as_deref()), ("directory", args.directory.as_deref())] {
        if value.is_some_and(|value| value.starts_with('/') || value.split('/').any(|part| part == "..")) {
            return Err(invalid(format!("“{name}” must be a path inside the repository.")));
        }
    }
    if !matches!(args.action.as_deref(), Some("build" | "test" | "archive")) {
        return Err(invalid("“action” must be build, test or archive."));
    }
    if !matches!(args.destination.as_deref(), None | Some("device" | "macos" | "simulator")) {
        return Err(invalid("“destination” must be device, macos or simulator."));
    }
    if args.destination.as_deref() == Some("simulator") {
        if args.action.as_deref() != Some("build") {
            return Err(invalid("“simulator” only builds; use test or archive without it."));
        }
        if args.device.is_none() {
            return Err(invalid("Missing “device”."));
        }
    }
    if args.device.as_deref().is_some_and(|device| !udid(device)) {
        return Err(invalid("Invalid “device”."));
    }
    if args.app.as_deref().is_some_and(|app| !plain(app) || app.contains('/') || !app.ends_with(".app") || app == ".app") {
        return Err(invalid("Invalid “app”."));
    }
    // `ext::` and `fd::` run commands; a leading dash would be an option.
    if args.remote.as_deref().is_some_and(|remote| remote.starts_with('-') || remote.contains("::")) {
        return Err(invalid("Invalid “remote”."));
    }
    // Another machine's remote as a path would clone one of this Mac's repositories (another
    // owner's mirror, a private checkout) into its mirror; `local`'s agent is on this Mac already.
    if owner(args)? != "local" && !args.remote.as_deref().is_some_and(network) {
        return Err(invalid("“remote” must be a network address."));
    }
    Ok(())
}

/// A URL git fetches over the network, or the scp form `[user@]host:path`, which git reads as
/// ssh only while no `/` comes before the first `:` and no `://` makes it a URL (`file://`).
fn network(remote: &str) -> bool {
    if ["https://", "http://", "ssh://", "git://"].iter().any(|scheme| remote.starts_with(scheme)) {
        return true;
    }
    let Some((login, path)) = remote.split_once(':') else { return false };
    let host = login.rsplit_once('@').map_or(login, |(_, host)| host);
    !remote.starts_with(['-', '/', '.', '~']) && !remote.contains("://") && !login.contains('/') && !path.is_empty() && !host.is_empty() && host.chars().all(|c| c.is_ascii_alphanumeric() || ".-".contains(c))
}

/// A simulator's UDID: hex digits grouped 8-4-4-4-12, in either case.
fn udid(value: &str) -> bool {
    value.split('-').map(str::len).eq([8, 4, 4, 4, 12]) && value.chars().all(|c| c.is_ascii_hexdigit() || c == '-')
}

fn plain(value: &str) -> bool {
    !value.is_empty() && !value.starts_with('-') && value.chars().all(|c| c.is_ascii_alphanumeric() || " ._/-".contains(c))
}

/// The `-destination` for `destination` and the simulator the run builds for, if any.
fn destination(destination: Option<&str>, device: Option<&str>) -> String {
    match (destination, device) {
        (Some("macos"), _) => "platform=macOS".into(),
        (_, Some(udid)) => format!("id={udid}"),
        _ => "generic/platform=iOS".into(),
    }
}

/// `xcodebuild <action> …` as an argument array; `destination` is the resolved `-destination`.
fn command(args: &IntentArgs, container: Option<(&str, &str)>, destination: &str, derived: &Path, out: &Path) -> Vec<String> {
    let action = args.action.as_deref().unwrap_or("build");
    let configuration = args.configuration.clone().unwrap_or_else(|| if action == "archive" { "Release" } else { "Debug" }.into());
    let mut list: Vec<String> = vec!["xcodebuild".into(), action.into(), "-scheme".into(), args.scheme.clone().unwrap_or_default()];
    if let Some((flag, path)) = container {
        list.extend([flag.to_string(), path.to_string()]);
    }
    list.extend(["-configuration".into(), configuration, "-destination".into(), destination.into()]);
    list.extend(["-derivedDataPath".into(), text(derived), "-resultBundlePath".into(), text(&out.join("result.xcresult"))]);
    if action == "archive" {
        list.extend(["-archivePath".into(), text(&out.join("App.xcarchive"))]);
    }
    // SwiftPM sandboxes manifest evaluation, and swiftc the macro plugins it runs; macOS refuses a
    // sandbox inside ours (`seatbelt`), so both are off for this run, the user's Xcode untouched.
    list.push("-IDEPackageSupportDisableManifestSandbox=YES".into());
    list.push("OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox".into());
    list.push(if destination.starts_with("id=") { "CODE_SIGN_IDENTITY=-" } else { "CODE_SIGNING_ALLOWED=NO" }.into());
    list
}

/// The app's folder, `<slot>/<directory>` by its real path: a folder inside the slot's real path,
/// which a link the repository holds could otherwise take anywhere on this Mac.
fn app_folder(slot: &Path, directory: Option<&str>) -> Result<PathBuf, IntentError> {
    let real = slot.canonicalize().map_err(|error| failed(error.to_string()))?;
    let folder = real.join(directory.unwrap_or_default()).canonicalize().ok().filter(|folder| folder.is_dir() && folder.starts_with(&real));
    folder.ok_or_else(|| invalid("“directory” isn't a folder in the repository."))
}

/// The workspace or project to build, relative to the app's folder: the one given, else for a
/// JavaScript app the only workspace in its `ios` folder, else the only one in that folder.
fn container(args: &IntentArgs, folder: &Path, javascript: bool) -> Result<Option<(&'static str, String)>, IntentError> {
    if let Some(workspace) = &args.workspace {
        return Ok(Some(("-workspace", workspace.clone())));
    }
    if let Some(project) = &args.project {
        return Ok(Some(("-project", project.clone())));
    }
    let ios = folder.join("ios");
    if javascript && std::fs::symlink_metadata(&ios).is_ok_and(|meta| meta.is_dir()) {
        let found: Vec<String> = std::fs::read_dir(&ios).into_iter().flatten().flatten().map(|entry| entry.file_name().to_string_lossy().into_owned()).filter(|name| name.ends_with(".xcworkspace")).collect();
        if let [only] = found.as_slice() {
            return Ok(Some(("-workspace", format!("ios/{only}"))));
        }
    }
    let names: Vec<String> = std::fs::read_dir(folder).map(|read| read.filter_map(|entry| entry.ok()).map(|entry| entry.file_name().to_string_lossy().into_owned()).collect()).unwrap_or_default();
    for (flag, suffix) in [("-workspace", ".xcworkspace"), ("-project", ".xcodeproj")] {
        let found: Vec<&String> = names.iter().filter(|name| name.ends_with(suffix)).collect();
        match found.len() {
            0 => continue,
            1 => return Ok(Some((flag, found[0].clone()))),
            _ => return Err(invalid(match &args.directory {
                Some(directory) => format!("More than one {suffix} in {directory}; name one."),
                None => format!("More than one {suffix} at the repository root; name one."),
            })),
        }
    }
    // None at the root: xcodebuild finds a Swift package itself.
    Ok(None)
}

/// A command of the run as the launcher starts it, under the build's profile when there is one:
/// every command, the preparation's included, since install scripts are the repository's code.
fn launch(command: &[String], directory: &Path, environment: &HashMap<String, String>, slot: &Path, data: &Path, profile: Option<&str>) -> LaunchSpec {
    let mut spec = crate::sandbox::wrap(LaunchSpec { executable: command[0].clone(), arguments: command[1..].to_vec(), environment: environment.clone(), directory: text(directory) }, &text(slot), data);
    if let Some(profile) = profile {
        spec.arguments = ["-p".to_string(), profile.to_string(), spec.executable].into_iter().chain(spec.arguments).collect();
        spec.executable = "/usr/bin/sandbox-exec".into();
    }
    spec
}

/// Code `tools` when a preparation's program is not on `path`.
fn installed(program: &str, path: &str) -> Result<(), IntentError> {
    if found(program, path) { Ok(()) } else { Err(IntentError { code: "tools".into(), message: missing(program) }) }
}

/// The failed step of a preparation: its exit code, argument array and last lines.
type Failure = (i64, Vec<String>, VecDeque<String>);

/// What a prepared run readies: a React Native or Expo app, or a native app's pods (a
/// `<directory>/Podfile` with no JavaScript trigger).
#[derive(Clone, Copy, PartialEq, Debug)]
enum Prepared {
    JavaScript { expo: bool },
    Pods,
}

/// What `folder` needs before xcodebuild: a JavaScript app (`package` lists React Native or Expo),
/// else the pods of its own `Podfile`, else nothing.
fn preparation(package: Option<&Value>, folder: &Path) -> Option<Prepared> {
    match package {
        Some(package) => Some(Prepared::JavaScript { expo: listed(package, "expo") }),
        None if regular(&folder.join("Podfile")) => Some(Prepared::Pods),
        None => None,
    }
}

/// Readies an app in `folder` for xcodebuild: for a JavaScript app its packages, for Expo its
/// `ios` folder when the repository holds none, and its pods; for `Prepared::Pods`, only the pods
/// of `folder`. `step` runs one command (its progress name, argument array, folder). A step whose
/// inputs, stamped in `stamps`, did not change and whose output is there is skipped; a stamp is
/// removed before its step and written, hashed anew, only after it succeeded. The failed step, if
/// one fails.
fn prepare(folder: &Path, slot: &Path, prepared: Prepared, ios_tracked: bool, stamps: &Path, step: &dyn Fn(&str, &[String], &Path) -> Result<(i64, VecDeque<String>), IntentError>) -> Result<Option<Failure>, IntentError> {
    let _ = std::fs::create_dir_all(stamps);
    let run = |name: &str, command: &[String], directory: &Path| -> Result<Option<Failure>, IntentError> {
        let (exit, log) = step(name, command, directory)?;
        Ok((exit != 0).then(|| (exit, command.to_vec(), log)))
    };
    // The stamp the pods follow; `None` when unreadable, so neither pods nor prebuild is fresh.
    let mut deps = Some(String::new());
    let pods_folder = match prepared {
        Prepared::Pods => folder.to_path_buf(),
        Prepared::JavaScript { expo } => {
            let (lock_folder, install, mut files) = dependencies(folder, slot);
            files.extend([folder.join("package.json"), lock_folder.join("package.json")]);
            files.dedup();
            let hash = || patches(&lock_folder).and_then(|patches| stamp(&install, &[files.clone(), patches].concat(), ""));
            let file = stamps.join("deps");
            let mut now = hash();
            if !fresh(&file, now.as_deref(), &lock_folder.join("node_modules")) {
                let _ = std::fs::remove_file(&file);
                if let Some(failure) = run("deps", &install, &lock_folder)? {
                    return Ok(Some(failure));
                }
                now = hash();
                write_stamp(&file, now.as_deref());
            }
            deps = now;
            if expo && !ios_tracked {
                if let Some(failure) = prebuild(folder, deps.as_deref(), stamps, &run)? {
                    return Ok(Some(failure));
                }
            }
            folder.join("ios")
        }
    };
    if std::fs::symlink_metadata(&pods_folder).is_ok_and(|meta| meta.is_dir()) && regular(&pods_folder.join("Podfile")) {
        let install = words(&["pod", "install"]);
        let hash = || deps.as_deref().and_then(|deps| stamp(&install, &[pods_folder.join("Podfile"), pods_folder.join("Podfile.lock")], deps));
        let file = stamps.join("pods");
        if !(fresh(&file, hash().as_deref(), &pods_folder.join("Pods")) && holds(&pods_folder, ".xcworkspace")) {
            let _ = std::fs::remove_file(&file);
            if let Some(failure) = run("pods", &install, &pods_folder)? {
                return Ok(Some(failure));
            }
            // After the step: the Podfile.lock pod install left is the one the next run finds.
            write_stamp(&file, hash().as_deref());
        }
    }
    Ok(None)
}

/// Expo's prebuild, run on every build. Its stamp only chooses what comes first: when it differs
/// from the last successful prebuild's, or `ios` holds no project, the folder is removed by a step
/// of its own, in the sandbox like the others, before prebuild writes it again.
fn prebuild(folder: &Path, deps: Option<&str>, stamps: &Path, run: &dyn Fn(&str, &[String], &Path) -> Result<Option<Failure>, IntentError>) -> Result<Option<Failure>, IntentError> {
    let command = words(&["npx", "expo", "prebuild", "--platform", "ios", "--no-install"]);
    let inputs: Vec<PathBuf> = ["app.json", "app.config.js", "app.config.ts", "app.config.mjs", "app.config.cjs", "package.json"].iter().map(|name| folder.join(name)).collect();
    let hash = || deps.and_then(|deps| stamp(&command, &inputs, deps));
    let file = stamps.join("prebuild");
    let ios = folder.join("ios");
    let built = std::fs::symlink_metadata(&ios).is_ok_and(|meta| meta.is_dir()) && holds(&ios, ".xcodeproj");
    let same = hash().is_some_and(|now| std::fs::read_to_string(&file).is_ok_and(|last| last == now));
    let _ = std::fs::remove_file(&file);
    if !(same && built) {
        if let Some(failure) = run("prebuild", &words(&["/bin/rm", "-rf", "ios"]), folder)? {
            return Ok(Some(failure));
        }
    }
    if let Some(failure) = run("prebuild", &command, folder)? {
        return Ok(Some(failure));
    }
    write_stamp(&file, hash().as_deref());
    Ok(None)
}

/// Whether `folder` holds an entry named `*<suffix>`.
fn holds(folder: &Path, suffix: &str) -> bool {
    std::fs::read_dir(folder).into_iter().flatten().flatten().any(|entry| entry.file_name().to_string_lossy().ends_with(suffix))
}

/// The regular files directly under `<lock folder>/patches` (patch-package's), by name; none when
/// it is no real folder, `None` past 200, which makes the step not fresh.
fn patches(lock_folder: &Path) -> Option<Vec<PathBuf>> {
    let folder = lock_folder.join("patches");
    if !std::fs::symlink_metadata(&folder).is_ok_and(|meta| meta.is_dir()) {
        return Some(Vec::new());
    }
    let mut found: Vec<PathBuf> = std::fs::read_dir(&folder).ok()?.flatten().filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_file())).map(|entry| entry.path()).collect();
    found.sort();
    (found.len() <= 200).then_some(found)
}

/// Where the packages install and with what: the folder of the nearest lockfile from `folder` up
/// to the slot, the command it gives, and what the step's stamp reads (`package.json` with none).
fn dependencies(folder: &Path, slot: &Path) -> (PathBuf, Vec<String>, Vec<PathBuf>) {
    let locks: [(&str, &[&str]); 5] = [
        ("bun.lock", &["bun", "install", "--frozen-lockfile"]),
        ("bun.lockb", &["bun", "install", "--frozen-lockfile"]),
        ("pnpm-lock.yaml", &["pnpm", "install", "--frozen-lockfile"]),
        ("yarn.lock", &["yarn", "install", "--frozen-lockfile"]),
        ("package-lock.json", &["npm", "ci"]),
    ];
    for dir in folder.ancestors().take_while(|dir| dir.starts_with(slot)) {
        for (name, command) in locks {
            if regular(&dir.join(name)) {
                // Yarn 2 and later read .yarnrc.yml and replaced --frozen-lockfile with --immutable.
                let command = if name == "yarn.lock" && dir.join(".yarnrc.yml").exists() { &["yarn", "install", "--immutable"][..] } else { command };
                return (dir.to_path_buf(), words(command), vec![dir.join(name)]);
            }
        }
    }
    (folder.to_path_buf(), words(&["npm", "install"]), vec![folder.join("package.json")])
}

/// Whether `package.json` lists `name` among its dependencies or dev dependencies.
fn listed(package: &Value, name: &str) -> bool {
    ["dependencies", "devDependencies"].iter().any(|key| package[key].get(name).is_some())
}

/// A step's inputs as one hash: its command, each file's path and content (or that it is absent),
/// and `before` (the stamp of a step it follows). `None` when a file can't be read as its own: the
/// step is then not fresh.
fn stamp(command: &[String], files: &[PathBuf], before: &str) -> Option<String> {
    let mut hash = Sha256::new();
    hash.update(command.join("\0").as_bytes());
    for file in files {
        hash.update(format!("\0{}\0", text(file)).as_bytes());
        match open_own(file).ok()? {
            Some(handle) => {
                let length = std::io::copy(&mut std::io::Read::take(handle, CAP + 1), &mut hash).ok()?;
                if length > CAP {
                    return None;
                }
                hash.update(length.to_le_bytes());
            }
            None => hash.update(b"-"),
        }
    }
    hash.update(before.as_bytes());
    Some(hex(&hash.finalize()))
}

/// Whether a step can be skipped: its output folder is there and its stamp is the last one written.
fn fresh(file: &Path, stamp: Option<&str>, output: &Path) -> bool {
    output.is_dir() && stamp.is_some_and(|stamp| std::fs::read_to_string(file).is_ok_and(|last| last == stamp))
}

fn write_stamp(file: &Path, stamp: Option<&str>) {
    if let Some(stamp) = stamp {
        let _ = std::fs::write(file, stamp);
    }
}

/// A file itself, not a link: the core reads it outside the sandbox, and a link could lead anywhere.
fn regular(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok_and(|meta| meta.is_file())
}

/// The most the core reads of one of the repository's files.
const CAP: u64 = 64 << 20;

/// `path` opened as its own regular file under `CAP`, never through a link (checked on the handle,
/// so no swap between a check and the open); `None` when absent, an error for anything else.
fn open_own(path: &Path) -> std::io::Result<Option<std::fs::File>> {
    use std::os::unix::fs::OpenOptionsExt;
    // O_NONBLOCK: a FIFO the build left would block the open forever.
    let file = match std::fs::OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        other => other?,
    };
    let meta = file.metadata()?;
    if !meta.is_file() || meta.len() > CAP {
        return Err(std::io::Error::other("not a regular file under the cap"));
    }
    Ok(Some(file))
}

fn own_file(path: &Path) -> Option<Vec<u8>> {
    let mut bytes = Vec::new();
    std::io::Read::read_to_end(&mut std::io::Read::take(open_own(path).ok()??, CAP + 1), &mut bytes).ok()?;
    (bytes.len() as u64 <= CAP).then_some(bytes)
}

/// Whether `ios` counts as tracked: the base tracks a file under it (`base`, `git ls-files`), or
/// the patch names a path under it (`patch`, `git apply --numstat -z`, whose paths are exact).
fn ios_tracked(ios: &str, base: &str, patch: &str) -> bool {
    let under = |path: &str| path == ios || path.strip_prefix(ios).is_some_and(|rest| rest.starts_with('/'));
    // A record is `added\tdeleted\tpath`; a rename leaves the path empty and gives both after it.
    let patched = patch.split('\0').map(|record| record.splitn(3, '\t').nth(2).unwrap_or(record));
    base.lines().any(under) || patched.filter(|path| !path.is_empty()).any(under)
}

/// `ios` under a folder given relative to the repository root ("" for the root).
fn ios_in(inside: &str) -> String {
    if inside.is_empty() { "ios".into() } else { format!("{inside}/ios") }
}

fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|word| word.to_string()).collect()
}

/// Whether `program` is an executable file in one of `path`'s folders.
fn found(program: &str, path: &str) -> bool {
    use std::os::unix::fs::PermissionsExt;
    path.split(':').filter(|folder| !folder.is_empty()).any(|folder| std::fs::metadata(Path::new(folder).join(program)).is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0))
}

/// What a run says when a preparation's program is not on this Mac.
fn missing(program: &str) -> String {
    let name = match program {
        "npm" | "npx" => "Node",
        "pod" => "CocoaPods",
        "bun" => "Bun",
        "yarn" => "Yarn",
        other => other,
    };
    format!("{name} isn't installed on this Mac.")
}

/// The user's shell `PATH`, read once per process, where Node and CocoaPods are usually installed.
fn user_path() -> String {
    static PATH: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    PATH.get_or_init(|| path_or_fallback(shell_path(), std::env::var("PATH").ok().as_deref())).clone()
}

/// The shell's `PATH`, else the core's own with Homebrew's folders.
fn path_or_fallback(shell: Option<String>, own: Option<&str>) -> String {
    shell.unwrap_or_else(|| crate::projects::search_path(own))
}

/// The environment of a prepared run's commands: CI mode, no Metro started by the Xcode build, no
/// telemetry, `path`, a UTF-8 `LANG` when the core has none (`lang`; CocoaPods needs one), and the
/// package managers' caches under `caches`, pnpm's store only when the lockfile chose pnpm.
fn environment(path: &str, lang: Option<&str>, caches: &Path, pnpm: bool) -> HashMap<String, String> {
    let mut all: HashMap<String, String> = [("CI", "1"), ("RCT_NO_LAUNCH_PACKAGER", "1"), ("EXPO_NO_TELEMETRY", "1"), ("PATH", path)].into_iter().map(|(key, value)| (key.to_string(), value.to_string())).collect();
    if lang.is_none() {
        all.insert("LANG".into(), "en_US.UTF-8".into());
    }
    let mut folders = vec![("npm_config_cache", "npm"), ("YARN_CACHE_FOLDER", "yarn"), ("YARN_GLOBAL_FOLDER", "yarn-global"), ("BUN_INSTALL_CACHE_DIR", "bun"), ("CP_HOME_DIR", "cocoapods"), ("CP_CACHE_DIR", "cocoapods-cache"), ("COREPACK_HOME", "corepack")];
    if pnpm {
        folders.extend([("pnpm_config_store_dir", "pnpm-store"), ("npm_config_store_dir", "pnpm-store")]);
    }
    all.extend(folders.into_iter().map(|(key, folder)| (key.to_string(), text(&caches.join(folder)))));
    all
}

/// How the shell is asked for its `PATH`: login and interactive, where version managers set it.
const SHELL_ARGUMENTS: [&str; 4] = ["-l", "-i", "-c", "printf \"__PATH__%s__END__\" \"$PATH\""];

/// The `PATH` of the user's interactive login shell, given 10 seconds: its config can block.
fn shell_path() -> Option<String> {
    use std::io::Read;
    let shell = std::env::var("SHELL").ok().filter(|shell| !shell.is_empty())?;
    let mut child = Command::new(shell).args(SHELL_ARGUMENTS).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null()).process_group(0).spawn().ok()?;
    let mut pipe = child.stdout.take()?;
    let (send, printed) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        // Up to `__END__`: something the shell's config started may hold the pipe open for good.
        let (mut read, mut chunk) = (Vec::new(), [0u8; 4096]);
        while let Ok(count @ 1..) = pipe.read(&mut chunk) {
            read.extend_from_slice(&chunk[..count]);
            if String::from_utf8_lossy(&read).split_once("__PATH__").is_some_and(|(_, rest)| rest.contains("__END__")) {
                break;
            }
        }
        let _ = send.send(read);
    });
    let read = printed.recv_timeout(std::time::Duration::from_secs(10));
    // SAFETY: the child is not waited for yet, so its group id is still its own.
    unsafe { libc::kill(-(child.id() as i32), libc::SIGKILL) };
    let _ = child.wait();
    between_markers(&String::from_utf8_lossy(&read.ok()?))
}

/// What the shell printed between `__PATH__` and `__END__`; its config may print around it.
fn between_markers(printed: &str) -> Option<String> {
    let path = printed.split_once("__PATH__")?.1.split_once("__END__")?.0;
    (!path.is_empty()).then(|| path.to_string())
}

fn is_commit(name: &str) -> bool {
    matches!(name.len(), 40 | 64) && name.chars().all(|c| c.is_ascii_hexdigit())
}

/// Puts a pack's objects in the mirror and checks that all of `commit` is there: a pack leaves
/// out what the last build sent, which the mirror may have lost since.
fn unpack(mirror: &Path, file: &Path, commit: &str, base: &str) -> Result<(), IntentError> {
    let input = std::fs::File::open(file).map_err(|error| failed(format!("Couldn't read the changes: {error}")))?;
    let output = crate::projects::git_command().arg("-C").arg(mirror).args(["index-pack", "--stdin", "--fix-thin"]).stdin(input).output().map_err(|error| failed(format!("git: {error}")))?;
    if output.status.success() && git(Some(mirror), &["rev-list", "--objects", "--quiet", commit, "--not", base]).is_ok() {
        return Ok(());
    }
    Err(IntentError { code: "stale".into(), message: format!("{} {}", crate::mac_build_source::STALE, String::from_utf8_lossy(&output.stderr).trim()) })
}

/// The slot checked out at `base` with `patch` applied, or at the commit `pack` brings: git then
/// touches only the files that differ from the last build's, so Xcode rebuilds only those. `directory` is the app's folder, as given.
/// Whether its `ios` folder counts as tracked (`ios_tracked`).
fn sync(remote: &str, base: &str, patch: &[u8], pack: Option<(&Path, &str)>, mirror: &Path, slot: &Path, out: &Path, directory: Option<&str>) -> Result<bool, IntentError> {
    if base.starts_with('-') {
        return Err(invalid("Invalid “base”."));
    }
    if !mirror.join("HEAD").exists() {
        std::fs::create_dir_all(mirror.parent().unwrap_or(mirror)).map_err(|error| failed(error.to_string()))?;
        git(None, &["clone", "--bare", "--", remote, &text(mirror)]).map_err(failed)?;
    }
    git(Some(mirror), &["fetch", "origin", base]).map_err(failed)?;
    if !slot.join(".git").exists() {
        let _ = git(Some(mirror), &["worktree", "prune"]);
        git(Some(mirror), &["worktree", "add", "--force", "--detach", &text(slot), base]).map_err(failed)?;
    }
    if let Some((file, commit)) = pack {
        unpack(mirror, file, commit, base)?;
    }
    slot_git(mirror, slot, &["checkout", "--force", "--detach", pack.map_or(base, |(_, commit)| commit)]).map_err(failed)?;
    // Packages, pods and a prebuilt ios folder outlive the run, so the next one can skip their steps.
    let inside = directory.map(|directory| Path::new(directory).components().filter_map(|part| if let std::path::Component::Normal(name) = part { Some(name.to_string_lossy()) } else { None }).collect::<Vec<_>>().join("/"));
    let ios = ios_in(&inside.unwrap_or_default());
    let anchored = format!("/{ios}");
    let file = out.join("patch.diff");
    if !patch.is_empty() {
        std::fs::write(&file, patch).map_err(|error| failed(error.to_string()))?;
    }
    let files = slot_git(mirror, slot, &["ls-files", "--", &ios]).unwrap_or_default();
    let named = if patch.is_empty() { String::new() } else { slot_git(mirror, slot, &["apply", "--numstat", "-z", &text(&file)]).unwrap_or_default() };
    let tracked = ios_tracked(&ios, &files, &named);
    let mut clean = vec!["clean", "-ffdx", "-e", "DerivedData", "-e", "node_modules", "-e", "Pods"];
    // A tracked ios folder is cleaned like the rest: a file an earlier patch left there would be built.
    if !tracked {
        clean.extend(["-e", anchored.as_str()]);
    }
    slot_git(mirror, slot, &clean).map_err(failed)?;
    if !patch.is_empty() {
        slot_git(mirror, slot, &["apply", "--binary", &text(&file)]).map_err(|message| IntentError { code: "patch".into(), message })?;
    }
    Ok(tracked)
}

/// Git in a slot, which the last build could write to: its `.git` must still be this mirror's
/// worktree file, git is handed the folder it named rather than reading `.git` again, and no
/// hook or fsmonitor runs, so nothing the build left there runs here.
fn slot_git(mirror: &Path, slot: &Path, arguments: &[&str]) -> Result<String, String> {
    let git_dir = linked(mirror, slot)?;
    let all = hardened(&git_dir, slot, arguments);
    git(Some(slot), &all.iter().map(String::as_str).collect::<Vec<_>>())
}

fn hardened(git_dir: &Path, slot: &Path, arguments: &[&str]) -> Vec<String> {
    let flags = ["-c", "core.fsmonitor=", "-c", "core.hooksPath=/dev/null"].map(String::from);
    flags.into_iter().chain([format!("--git-dir={}", text(git_dir)), format!("--work-tree={}", text(slot))]).chain(arguments.iter().map(|argument| argument.to_string())).collect()
}

/// `slot/.git` is the one-line `gitdir:` file git wrote, naming a folder of `mirror/worktrees/`:
/// that folder, by its real path.
fn linked(mirror: &Path, slot: &Path) -> Result<PathBuf, String> {
    let file = slot.join(".git");
    let content = std::fs::symlink_metadata(&file).ok().filter(|meta| meta.is_file()).and_then(|_| std::fs::read_to_string(&file).ok()).unwrap_or_default();
    let named = content.strip_suffix('\n').unwrap_or(&content).strip_prefix("gitdir: ").filter(|path| !path.is_empty() && !path.contains('\n'));
    let worktrees = mirror.join("worktrees").canonicalize().ok();
    // A relative gitdir is relative to the slot; joining an absolute one gives it back as is.
    let folder = named.and_then(|path| slot.join(path).canonicalize().ok());
    folder.filter(|folder| worktrees.is_some() && folder.parent() == worktrees.as_deref()).ok_or_else(|| "This build slot's .git was changed: it no longer names the build's mirror.".into())
}

/// The device a build runs for: the card's for a simulator build, which the app booted (none is
/// made or booted here); none for macOS; `hidden`, the slot's own simulator, for an iOS test.
fn target(args: &IntentArgs, hidden: impl FnOnce() -> Result<String, IntentError>) -> Result<Option<String>, IntentError> {
    Ok(match args.destination.as_deref() {
        Some("simulator") => args.device.clone(),
        Some("macos") => None,
        _ if args.action.as_deref() == Some("test") => Some(hidden()?),
        _ => None,
    })
}

/// The hidden simulator of `mirror`'s `slot`, made once on the newest iOS runtime.
fn simulator(mirror: &Path, slot: i64) -> Result<String, IntentError> {
    let name = test_device_name(mirror, slot);
    let json = |arguments: &[&str]| -> Result<Value, IntentError> {
        let output = Command::new("xcrun").args(arguments).output().map_err(|error| failed(error.to_string()))?;
        serde_json::from_slice(&output.stdout).map_err(|_| failed("simctl gave no list."))
    };
    let devices = json(&["simctl", "list", "devices", "-j"])?;
    let existing = devices["devices"].as_object().into_iter().flat_map(|all| all.values()).filter_map(Value::as_array).flatten().find(|device| device["name"] == name.as_str());
    if let Some(udid) = existing.and_then(|device| device["udid"].as_str()) {
        return Ok(udid.into());
    }
    let runtimes = json(&["simctl", "list", "runtimes", "-j"])?;
    let runtime = runtimes["runtimes"].as_array().into_iter().flatten().filter(|runtime| runtime["platform"] == "iOS" && runtime["isAvailable"] == true).last().ok_or_else(|| failed("No iOS simulator runtime is installed."))?;
    let device_type = runtime["supportedDeviceTypes"].as_array().into_iter().flatten().find(|kind| kind["productFamily"] == "iPhone").and_then(|kind| kind["identifier"].as_str()).ok_or_else(|| failed("No iPhone simulator is available."))?;
    let output = Command::new("xcrun").args(["simctl", "create", &name, device_type, runtime["identifier"].as_str().unwrap_or_default()]).output().map_err(|error| failed(error.to_string()))?;
    let udid = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if !output.status.success() || udid.is_empty() {
        return Err(failed(String::from_utf8_lossy(&output.stderr).trim().to_string()));
    }
    Ok(udid)
}

/// Named by the mirror folder, so by repository and by owner: two repositories, or two owners
/// of one, testing in one slot would share a device the profile lets each write.
fn test_device_name(mirror: &Path, slot: i64) -> String {
    let folder = mirror.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    format!("agentboard-test-{}-{slot}", &hex(&Sha256::digest(folder.as_bytes()))[..8])
}

/// The app a simulator build left: a real folder `*.app` of `<configuration>-iphonesimulator`
/// (not `*-Runner.app`, a UI test's host) whose real path stays under `<derived>/Build/Products`;
/// the one `app` names, else the only one. Otherwise the warning the answer carries.
fn product(derived: &Path, configuration: &str, app: Option<&str>) -> Result<PathBuf, String> {
    let products = derived.canonicalize().map_err(|_| "The build left no app.")?.join("Build/Products");
    let mut found: Vec<(String, PathBuf)> = std::fs::read_dir(products.join(format!("{configuration}-iphonesimulator")))
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name().to_string_lossy().into_owned();
            let real = entry.path().canonicalize().ok()?;
            let fine = name.ends_with(".app") && !name.ends_with("-Runner.app") && entry.file_type().ok()?.is_dir() && real.starts_with(&products);
            fine.then_some((name, real))
        })
        .collect();
    found.sort();
    let names = found.iter().map(|(name, _)| name.as_str()).collect::<Vec<_>>().join(", ");
    match (found.len(), app) {
        (0, _) => Err("The build left no app.".into()),
        // Products keeps what earlier builds of the slot left: a lone app may be another's.
        (_, Some(app)) => found.into_iter().find(|(name, _)| name == app).map(|(_, real)| real).ok_or(format!("The build left no {app}; found: {names}.")),
        (1, None) => Ok(found.remove(0).1),
        (_, None) => Err(format!("Several apps were built: {names}. Name one with `app`.")),
    }
}

/// Copies the chosen product to `<out>/App.app` through `build-outputs/.<id>.app`, which no id
/// can name and so no build's profile reaches; `rename` then lands only on nothing or an empty
/// folder, never through a link or into a folder the build filled. Its artifact, else the warning.
fn copy_app(chosen: &Path, out: &Path, id: &str) -> Result<BuildArtifact, String> {
    let staging = out.with_file_name(format!(".{id}.app"));
    let copy = out.join("App.app");
    remove(&staging);
    let done = Command::new("cp").arg("-R").arg(chosen).arg(&staging).status().is_ok_and(|status| status.success()) && std::fs::rename(&staging, &copy).is_ok();
    remove(&staging);
    done.then(|| artifact(id, "app", out, &copy)).flatten().ok_or_else(|| "The build left no app.".into())
}

/// Removes `path` without following a link; nothing there is fine.
fn remove(path: &Path) {
    let _ = match std::fs::symlink_metadata(path) {
        Ok(meta) if meta.is_dir() => std::fs::remove_dir_all(path),
        Ok(_) => std::fs::remove_file(path),
        Err(_) => Ok(()),
    };
}

/// Keeps the run's last 60 output lines, each cut at 2000 characters, for a failure.
fn keep(tail: &mut VecDeque<String>, line: &str) {
    if tail.len() == 60 {
        tail.pop_front();
    }
    tail.push_back(line.chars().take(2000).collect());
}

/// The answer's `log`: the kept lines of any run that exits non-zero.
fn log(exit: i64, tail: VecDeque<String>) -> Option<Vec<String>> {
    (exit != 0).then(|| tail.into())
}

/// Runs `spec` in a process group of its own, each output line to `line`; its exit code.
fn execute(id: &str, spec: &LaunchSpec, line: &dyn Fn(String)) -> Result<i64, IntentError> {
    if cancelled(id) {
        return Err(stopped());
    }
    let mut child = Command::new(&spec.executable)
        .args(&spec.arguments)
        .envs(&spec.environment)
        .current_dir(&spec.directory)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .process_group(0)
        .spawn()
        .map_err(|error| failed(format!("{} didn't run: {error}", spec.executable)))?;
    let group = child.id() as i32;
    // Only a registered run is cancellable; a test's bare `execute` leaves nothing behind.
    if let Some(slot) = RUNNING.lock().unwrap().as_mut().and_then(|running| running.get_mut(id)) {
        *slot = Some(group);
    }
    // A cancel that came between the check above and the line before found no group to kill.
    if cancelled(id) {
        // SAFETY: the child is not waited for yet, so its group id is still its own.
        unsafe { libc::kill(-group, libc::SIGKILL) };
    }
    let (send, lines) = std::sync::mpsc::channel();
    let readers: Vec<_> = [child.stdout.take().map(|out| Box::new(out) as Box<dyn std::io::Read + Send>), child.stderr.take().map(|err| Box::new(err) as Box<dyn std::io::Read + Send>)]
        .into_iter()
        .flatten()
        .map(|stream| {
            let send = send.clone();
            std::thread::spawn(move || BufReader::new(stream).lines().map_while(Result::ok).for_each(|text| drop(send.send(text))))
        })
        .collect();
    drop(send);
    lines.iter().for_each(line);
    readers.into_iter().for_each(|reader| drop(reader.join()));
    let status = child.wait();
    // What the build left running keeps its sandbox profile and could write the next build's folders.
    unsafe { libc::kill(-group, libc::SIGKILL) };
    if let Some(slot) = RUNNING.lock().unwrap().as_mut().and_then(|running| running.get_mut(id)) {
        *slot = None;
    }
    if cancelled(id) {
        return Err(stopped());
    }
    Ok(status.map_err(|error| failed(error.to_string()))?.code().unwrap_or(-1) as i64)
}

fn xcresult(subcommand: &[&str], bundle: &Path) -> Option<Value> {
    let output = Command::new("xcrun").arg("xcresulttool").args(subcommand).args(["--path", &text(bundle), "--compact"]).output().ok()?;
    serde_json::from_slice(&output.stdout).ok()
}

/// `build-results` issues; a `sourceURL` is `file:///…#StartingLineNumber=…&StartingColumnNumber=…` (0-based).
fn diagnostics(json: &Value, slot: &Path) -> Vec<BuildDiagnostic> {
    let mut list = Vec::new();
    for (key, severity) in [("errors", "error"), ("warnings", "warning"), ("analyzerWarnings", "warning")] {
        for issue in json[key].as_array().into_iter().flatten() {
            let url = issue["sourceURL"].as_str().unwrap_or_default();
            let (path, fragment) = url.split_once('#').unwrap_or((url, ""));
            let number = |name: &str| fragment.split('&').find_map(|pair| pair.strip_prefix(name)?.strip_prefix('=')?.parse::<i64>().ok()).map(|n| n + 1).unwrap_or(0);
            list.push(BuildDiagnostic {
                file: relative(path.strip_prefix("file://").unwrap_or(path), slot),
                line: number("StartingLineNumber"),
                column: number("StartingColumnNumber"),
                severity: severity.into(),
                message: issue["message"].as_str().unwrap_or_default().into(),
            });
        }
    }
    list
}

/// Failed test cases of `test-results tests`; `screenshot` holds the test identifier of a UI
/// test until it is swapped for its attachment's artifact id. `files` is `git ls-files`.
fn failing_tests(json: &Value, slot: &Path, files: &str) -> Vec<BuildTest> {
    fn walk(node: &Value, ui: bool, slot: &Path, files: &str, list: &mut Vec<BuildTest>) {
        let ui = ui || node["nodeType"] == "UI test bundle";
        let children = node["children"].as_array().map(Vec::as_slice).unwrap_or_default();
        if node["nodeType"] == "Test Case" && node["result"] == "Failed" {
            let identifier = node["nodeIdentifier"].as_str().or(node["name"].as_str()).unwrap_or_default();
            for failure in children.iter().filter(|child| child["nodeType"] == "Failure Message") {
                let text = failure["name"].as_str().unwrap_or_default();
                let (file, line, message) = located(text).unwrap_or(("", 0, text));
                let file = if file.contains('/') { relative(file, slot) } else { files.lines().find(|path| *path == file || path.ends_with(&format!("/{file}"))).unwrap_or(file).to_string() };
                list.push(BuildTest { name: identifier.into(), file, line, message: message.into(), screenshot: ui.then(|| identifier.to_string()) });
            }
            return;
        }
        children.iter().for_each(|child| walk(child, ui, slot, files, list));
    }
    let mut list = Vec::new();
    json["testNodes"].as_array().into_iter().flatten().for_each(|node| walk(node, false, slot, files, &mut list));
    list
}

/// `File.swift:42: message` split in three.
fn located(text: &str) -> Option<(&str, i64, &str)> {
    text.match_indices(':').find_map(|(at, _)| {
        let rest = &text[at + 1..];
        let (number, message) = rest.split_once(": ")?;
        Some((&text[..at], number.parse().ok()?, message))
    })
}

/// The failure screenshots, by test identifier.
fn screenshots(bundle: &Path, out: &Path) -> HashMap<String, PathBuf> {
    let folder = out.join("attachments");
    let exported = Command::new("xcrun").args(["xcresulttool", "export", "attachments", "--only-failures", "--path", &text(bundle), "--output-path", &text(&folder)]).output();
    let manifest: Value = exported.ok().and_then(|_| std::fs::read(folder.join("manifest.json")).ok()).and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
    let mut found = HashMap::new();
    for test in manifest.as_array().into_iter().flatten() {
        let image = test["attachments"].as_array().into_iter().flatten().filter_map(|attachment| attachment["exportedFileName"].as_str()).find(|name| name.ends_with(".png") || name.ends_with(".jpeg") || name.ends_with(".jpg"));
        if let (Some(identifier), Some(image)) = (test["testIdentifier"].as_str(), image) {
            found.insert(identifier.to_string(), folder.join(image));
        }
    }
    found
}

/// What the build left at `path`, when it is its own: a file (or, for a bundle or an archive, a
/// folder) that is no link and lies in `out`. The build wrote `out` and the attachments manifest,
/// and the app reads what is listed here, so a link to a secret would carry it to the host.
fn artifact(id: &str, kind: &str, out: &Path, path: &Path) -> Option<BuildArtifact> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    let real = path.canonicalize().ok()?;
    let fine = (meta.is_file() || (kind != "screenshot" && meta.is_dir())) && real.starts_with(out.canonicalize().ok()?);
    let inside = path.strip_prefix(out).map(text).unwrap_or_default();
    fine.then(|| BuildArtifact { id: format!("{id}/{inside}"), kind: kind.into(), path: text(path), size: size(path) as i64 })
}

fn size(path: &Path) -> u64 {
    let Ok(meta) = std::fs::symlink_metadata(path) else { return 0 };
    if !meta.is_dir() {
        return meta.len();
    }
    std::fs::read_dir(path).map(|read| read.filter_map(|entry| entry.ok()).map(|entry| size(&entry.path())).sum()).unwrap_or(0)
}

/// `path` relative to the repo root, as the host maps it onto its own worktree.
fn relative(path: &str, slot: &Path) -> String {
    let real = std::fs::canonicalize(slot).unwrap_or_else(|_| slot.to_path_buf());
    [slot, real.as_path()].iter().find_map(|root| Path::new(path).strip_prefix(root).ok()).map(text).unwrap_or_else(|| path.to_string())
}

/// The real paths of the slot, its DerivedData and the mirror's caches, which the last build could
/// write to: each, when it exists, must be the folder itself at `canonical(mirror)/slots/<n>` (and
/// `…/DerivedData/<n>`, `…/caches`), not a link the profile's write allow would follow elsewhere.
fn own_folders(mirror: &Path, slot: i64) -> Result<[PathBuf; 3], IntentError> {
    let real = mirror.canonicalize().unwrap_or_else(|_| mirror.to_path_buf());
    let folders = [real.join("slots").join(slot.to_string()), real.join("DerivedData").join(slot.to_string()), real.join("caches")];
    for folder in &folders {
        let fine = match std::fs::symlink_metadata(folder) {
            Err(error) => error.kind() == std::io::ErrorKind::NotFound,
            Ok(meta) => meta.is_dir() && folder.canonicalize().ok().as_ref() == Some(folder),
        };
        if !fine {
            return Err(failed("This build slot, its DerivedData or its caches were changed: one is no longer a folder of the build's mirror."));
        }
    }
    Ok(folders)
}

/// The profile `run` builds on: it reads its mirror and output folder, and writes its slot,
/// DerivedData, caches and output folder, named by the real paths `own_folders` checked.
fn profile(home: &Path, data: &Path, mirror: &Path, slot: i64, out: &Path, device: Option<&str>) -> Result<String, IntentError> {
    let [slot, derived, caches] = own_folders(mirror, slot)?;
    // Neither can a build change: their parents are not writable to it.
    let real = |path: &Path| path.canonicalize().unwrap_or_else(|_| path.to_path_buf());
    let (mirror, out) = (real(mirror), real(out));
    // Made here, outside the sandbox: one made inside could not be allowed before it existed.
    ROOTS.iter().for_each(|root| drop(std::fs::create_dir_all(real(home).join(root))));
    Ok(seatbelt(home, data, &[&mirror, &out], &[&slot, &derived, &caches, &out], device))
}

/// The folders of the home Xcode and SwiftPM write: SwiftPM's package caches and clang/Swift
/// module caches, SwiftPM's config and fingerprints, and Xcode's preferences, updated every run.
const ROOTS: [&str; 4] = ["Library/Caches", "Library/org.swift.swiftpm", ".swiftpm", "Library/Preferences"];

/// The macOS sandbox (`sandbox-exec`) a build runs in: the project's own build scripts and
/// packages run inside it, so it reads no secrets and nothing of the data folder but `readable`
/// (its mirror and output folder), and writes only the build's own folders. `readable` and
/// `writable` are real paths already. `device` is the one simulator it may write to. Seatbelt's
/// last matching rule wins, so each allow follows its deny.
fn seatbelt(home: &Path, data: &Path, readable: &[&Path], writable: &[&Path], device: Option<&str>) -> String {
    // A rule with no path in it would match every file.
    assert!(!readable.is_empty() && !writable.is_empty());
    // The sandbox matches real paths: `/tmp` is `/private/tmp`, a home may sit behind a link.
    let real = |path: &Path| text(&path.canonicalize().unwrap_or_else(|_| path.to_path_buf()));
    let quoted = |path: String| format!("\"{}\"", path.replace('\\', "\\\\").replace('"', "\\\""));
    let subpaths = |paths: Vec<String>| paths.into_iter().map(|path| format!(" (subpath {})", quoted(path))).collect::<String>();
    let literals = |paths: Vec<String>| paths.into_iter().map(|path| format!(" (literal {})", quoted(path))).collect::<String>();
    // The data folder holds the account token, the board, vault and tools keys, the database and other builds.
    let secret = [home.join("Library/Keychains"), home.join(".ssh"), home.join(".claude"), data.to_path_buf()].iter().map(|path| real(path)).collect();
    let readable: Vec<String> = readable.iter().map(|path| text(path)).collect();
    // Tools stat each folder above their working directory; a folder's metadata lists nothing in it.
    let above: String = literals(readable.iter().flat_map(|path| Path::new(path).ancestors().skip(1).map(text).collect::<Vec<_>>()).collect());
    let own: Vec<String> = writable.iter().map(|path| text(path)).collect();
    let devices = PathBuf::from(real(&home.join("Library/Developer/CoreSimulator/Devices")));
    let derived_data = PathBuf::from(real(&home.join("Library/Developer/Xcode/DerivedData")));
    // Moved away, a parent of those two would take its denied folder along, writable under the new name.
    let parents: Vec<String> = ["Library/Developer", "Library/Developer/Xcode", "Library/Developer/CoreSimulator"].iter().map(|path| real(&home.join(path))).collect();
    // Another simulator's device or the user's own projects' DerivedData would be another app's code.
    // CoreSimulator names a device's folder by its uppercase UDID, and the sandbox matches paths as written.
    let own_device = device.map(|udid| format!("(allow file-write*{})\n", subpaths(vec![text(&devices.join(udid.to_uppercase()))]))).unwrap_or_default();
    let mut allowed = own.clone();
    allowed.extend([
        // Temporary files: the compiler, linker and xcodebuild's own.
        "/private/tmp".into(),
        "/private/var/folders".into(),
        // Terminals and /dev/null, which tools open for writing.
        "/dev".into(),
        // Simulators (CoreSimulator devices, logs), Xcode's caches and module caches, and
        // xcodebuild's records of devices and archives.
        parents[0].clone(),
    ]);
    // Only a real folder: a link there would carry the allow wherever it leads.
    let real_home = PathBuf::from(real(home));
    let roots: Vec<String> = ROOTS.iter().map(|root| real_home.join(root)).filter(|root| std::fs::symlink_metadata(root).is_ok_and(|meta| meta.is_dir())).map(|root| text(&root)).collect();
    allowed.extend(roots.iter().cloned());
    format!(
        "(version 1)\n(allow default)\n(deny file-read* file-write*{})\n(allow file-read-metadata{above})\n(allow file-read*{})\n(allow file-write*{})\n(deny file-write* (require-not (require-any{})))\n(deny file-write*{})\n{own_device}(deny file-write*{})\n(allow file-write*{})\n(deny file-write-unlink{})\n(deny file-write-unlink{})\n(deny mach-lookup (global-name \"com.apple.SecurityServer\") (global-name \"com.apple.securityd\"))\n",
        subpaths(secret),
        subpaths(readable),
        subpaths(own.clone()),
        subpaths(allowed),
        subpaths(vec![text(&devices)]),
        subpaths(vec![text(&derived_data)]),
        // Clang's shared module cache: only compiled system and package modules, rebuilt on a mismatch.
        subpaths(vec![text(&derived_data.join("ModuleCache.noindex"))]),
        // Removed or renamed, one of the build's own folders could come back as a link the allows above would follow.
        literals(own),
        // Removed, a root could come back as a link too.
        literals(parents.into_iter().chain(roots).collect()),
    )
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn text(path: &Path) -> String {
    path.to_string_lossy().into_owned()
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

    #[test]
    fn mac_build_seatbelt_hides_secrets_and_bounds_writes() {
        let home = Path::new("/nowhere/u");
        let (mirror, slot, out) = (Path::new("/nowhere/data/build-mirrors/m"), Path::new("/nowhere/data/build-mirrors/m/slots/0"), Path::new("/nowhere/data/build-outputs/out\"x"));
        let profile = seatbelt(home, Path::new("/nowhere/data"), &[mirror, out], &[slot, out], None);
        let lines: Vec<&str> = profile.lines().collect();
        let at = |rule: &str| lines.iter().position(|line| *line == rule).unwrap_or_else(|| panic!("no {rule} in {profile}"));
        let deny = lines.iter().position(|line| line.starts_with("(deny file-read*")).unwrap();
        for secret in ["/nowhere/u/Library/Keychains", "/nowhere/u/.ssh", "/nowhere/u/.claude", "/nowhere/data"] {
            assert!(lines[deny].contains(&format!("(subpath \"{secret}\")")), "{profile}");
        }
        // The build's own mirror and output come back after the data folder's deny, and nothing else of it.
        let reads = at("(allow file-read* (subpath \"/nowhere/data/build-mirrors/m\") (subpath \"/nowhere/data/build-outputs/out\\\"x\"))");
        assert!(reads > deny, "{profile}");
        let metadata = lines.iter().position(|line| line.starts_with("(allow file-read-metadata")).unwrap();
        assert!(metadata > deny && lines[metadata].contains("(literal \"/nowhere/data/build-mirrors\")") && !lines[metadata].contains("(subpath"), "{profile}");
        assert!(at("(allow file-write* (subpath \"/nowhere/data/build-mirrors/m/slots/0\") (subpath \"/nowhere/data/build-outputs/out\\\"x\"))") > deny);
        let writes = profile.lines().find(|line| line.starts_with("(deny file-write* (require-not")).unwrap();
        assert!(writes.contains("(subpath \"/nowhere/data/build-mirrors/m/slots/0\")") && writes.contains("(subpath \"/nowhere/data/build-outputs/out\\\"x\")"), "{profile}");
        assert!(!writes.contains("/nowhere/data\"") && !writes.contains("\"/nowhere/u\""));
        // No package manager's own folder: their caches live in the mirror's, given through the environment.
        for folder in ["/nowhere/u/.npm", "/nowhere/u/.yarn", "/nowhere/u/Library/pnpm", "/nowhere/u/.bun", "/nowhere/u/.cocoapods", "/nowhere/u/.expo"] {
            assert!(!profile.contains(&format!("\"{folder}")), "{folder}: {profile}");
        }
        // The Keychain answers over mach, not files: no lookup of its daemon.
        assert!(profile.contains("(deny mach-lookup (global-name \"com.apple.SecurityServer\") (global-name \"com.apple.securityd\"))"), "{profile}");
    }

    #[test]
    fn a_home_root_that_is_a_link_is_not_writable() {
        let root = scratch("roots");
        let home = root.join("home");
        std::fs::create_dir_all(home.join("Library/Caches")).unwrap();
        std::fs::create_dir_all(root.join("elsewhere")).unwrap();
        std::os::unix::fs::symlink(root.join("elsewhere"), home.join(".swiftpm")).unwrap();
        let (data, mirror) = (root.join("data"), root.join("data/m"));
        let profile = seatbelt(&home, &data, &[&mirror], &[&mirror], None);
        // A root is writable by being left out of the deny of every write elsewhere.
        let writes = profile.lines().find(|line| line.starts_with("(deny file-write* (require-not")).unwrap();
        assert!(writes.contains(&format!("(subpath \"{}\")", home.join("Library/Caches").display())), "{profile}");
        assert!(profile.contains(&format!("(literal \"{}\")", home.join("Library/Caches").display())), "{profile}");
        // The link, and roots that are not there, are named nowhere.
        for left in [".swiftpm", "Library/Preferences", "Library/org.swift.swiftpm"] {
            assert!(!profile.contains(&format!("\"{}\"", home.join(left).display())), "{left}: {profile}");
        }
        assert!(!profile.contains(&root.join("elsewhere").display().to_string()), "{profile}");
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn a_prepared_run_s_environment() {
        let caches = Path::new("/m/caches");
        let env = environment("/opt/homebrew/bin:/usr/bin", None, caches, false);
        for (key, value) in [("CI", "1"), ("RCT_NO_LAUNCH_PACKAGER", "1"), ("EXPO_NO_TELEMETRY", "1"), ("PATH", "/opt/homebrew/bin:/usr/bin"), ("LANG", "en_US.UTF-8")] {
            assert_eq!(env.get(key).map(String::as_str), Some(value), "{key}");
        }
        for key in ["npm_config_cache", "YARN_CACHE_FOLDER", "YARN_GLOBAL_FOLDER", "BUN_INSTALL_CACHE_DIR", "CP_HOME_DIR", "CP_CACHE_DIR", "COREPACK_HOME"] {
            let value = Path::new(env.get(key).unwrap_or_else(|| panic!("no {key}")));
            assert!(value.starts_with(caches) && value != caches, "{key}: {}", value.display());
        }
        assert!(!env.contains_key("pnpm_config_store_dir") && !env.contains_key("npm_config_store_dir"));
        // The core's own LANG is kept: it is inherited, not replaced.
        let pnpm = environment("/usr/bin", Some("pt_BR.UTF-8"), caches, true);
        assert!(!pnpm.contains_key("LANG"));
        for key in ["pnpm_config_store_dir", "npm_config_store_dir"] {
            assert!(Path::new(&pnpm[key]).starts_with(caches) && Path::new(&pnpm[key]) != caches, "{key}");
        }
        // The shell is asked as a login, interactive one; without an answer, the core's PATH and Homebrew's.
        assert_eq!(SHELL_ARGUMENTS, ["-l", "-i", "-c", "printf \"__PATH__%s__END__\" \"$PATH\""]);
        assert_eq!(path_or_fallback(Some("/a".into()), Some("/usr/bin")), "/a");
        let fallback = path_or_fallback(None, Some("/usr/bin"));
        assert!(fallback.split(':').any(|folder| folder == "/usr/bin") && fallback.split(':').any(|folder| folder == "/opt/homebrew/bin"), "{fallback}");
    }

    #[test]
    fn mac_build_seatbelt_keeps_other_simulators_and_derived_data() {
        let home = Path::new("/nowhere/u");
        let (data, mirror, out) = (Path::new("/nowhere/data"), Path::new("/nowhere/data/m"), Path::new("/nowhere/data/o"));
        let profile = seatbelt(home, data, &[mirror, out], &[mirror, out], Some("8e2c1a40-5b7d-4c3e-9f10-2a6b7c8d9e0f"));
        let lines: Vec<&str> = profile.lines().collect();
        let at = |rule: &str| lines.iter().position(|line| *line == rule).unwrap_or_else(|| panic!("no {rule} in {profile}"));
        let general = lines.iter().position(|line| line.starts_with("(deny file-write* (require-not")).unwrap();
        let devices = at("(deny file-write* (subpath \"/nowhere/u/Library/Developer/CoreSimulator/Devices\"))");
        let own = at("(allow file-write* (subpath \"/nowhere/u/Library/Developer/CoreSimulator/Devices/8E2C1A40-5B7D-4C3E-9F10-2A6B7C8D9E0F\"))");
        let derived = at("(deny file-write* (subpath \"/nowhere/u/Library/Developer/Xcode/DerivedData\"))");
        let cache = at("(allow file-write* (subpath \"/nowhere/u/Library/Developer/Xcode/DerivedData/ModuleCache.noindex\"))");
        // The last matching rule wins: each exception after its deny, both after the general one.
        assert!(general < devices && devices < own && general < derived && derived < cache, "{profile}");
        // With no device of its own, no simulator's folder is writable.
        let none = seatbelt(home, data, &[mirror, out], &[mirror, out], None);
        assert!(none.contains("CoreSimulator/Devices\"))") && !none.contains("Devices/"), "{none}");
        // Neither those two folders' parents may move, or the denied folder goes along under a new name.
        let parents = at("(deny file-write-unlink (literal \"/nowhere/u/Library/Developer\") (literal \"/nowhere/u/Library/Developer/Xcode\") (literal \"/nowhere/u/Library/Developer/CoreSimulator\"))");
        assert!(lines.iter().rposition(|line| line.starts_with("(allow file-write*")).unwrap() < parents, "{profile}");
    }

    /// A fresh folder for one test, by its real path.
    fn scratch(name: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!("mac-build-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        root.canonicalize().unwrap()
    }

    #[test]
    fn the_profile_reads_its_mirror_and_output_and_writes_its_own_real_folders() {
        let root = scratch("profile");
        let (home, data) = (root.join("home"), root.join("data"));
        let (mirror, out) = (data.join("build-mirrors/m"), data.join("build-outputs/b1"));
        let (slot, derived, caches) = (mirror.join("slots/0"), mirror.join("DerivedData/0"), mirror.join("caches"));
        for folder in [&slot, &derived, &caches, &out] {
            std::fs::create_dir_all(folder).unwrap();
        }
        let quoted = |path: &Path| format!("\"{}\"", path.display());
        let made = profile(&home, &data, &mirror, 0, &out, None).unwrap();
        let lines: Vec<&str> = made.lines().collect();
        let at = |rule: String| lines.iter().position(|line| *line == rule).unwrap_or_else(|| panic!("no {rule} in {made}"));
        at(format!("(allow file-read* (subpath {}) (subpath {}))", quoted(&mirror), quoted(&out)));
        let writes = at(format!("(allow file-write* (subpath {}) (subpath {}) (subpath {}) (subpath {}))", quoted(&slot), quoted(&derived), quoted(&caches), quoted(&out)));
        // Its own folders cannot be removed or renamed, so none comes back as a link: after every write allow.
        let kept = at(format!("(deny file-write-unlink (literal {}) (literal {}) (literal {}) (literal {}))", quoted(&slot), quoted(&derived), quoted(&caches), quoted(&out)));
        assert!(writes < kept && lines.iter().rposition(|line| line.starts_with("(allow file-write*")).unwrap() < kept, "{made}");

        // The home's writable roots were made, and each is left out of the write deny and can't be removed.
        for root in ROOTS {
            assert!(home.join(root).is_dir(), "{root}");
            let literal = format!("(literal {})", quoted(&home.join(root)));
            assert!(lines.iter().any(|line| line.starts_with("(deny file-write* (require-not") && line.contains(&format!("(subpath {})", quoted(&home.join(root))))), "{root}: {made}");
            assert!(lines.iter().any(|line| line.starts_with("(deny file-write-unlink") && line.contains(&literal)), "{root}: {made}");
        }
        // The caches made a link elsewhere: no run.
        std::fs::remove_dir(&caches).unwrap();
        std::os::unix::fs::symlink(&home, &caches).unwrap();
        assert_eq!(profile(&home, &data, &mirror, 0, &out, None).unwrap_err().code, "failed");
        std::fs::remove_file(&caches).unwrap();
        // DerivedData made a link to the data folder, or the slot a link to an empty folder: no run.
        std::fs::remove_dir(&derived).unwrap();
        std::os::unix::fs::symlink(&data, &derived).unwrap();
        assert_eq!(profile(&home, &data, &mirror, 0, &out, None).unwrap_err().code, "failed");
        assert!(own_folders(&mirror, 0).is_err());
        std::fs::remove_file(&derived).unwrap();
        std::fs::remove_dir_all(&slot).unwrap();
        std::fs::create_dir(root.join("empty")).unwrap();
        std::os::unix::fs::symlink(root.join("empty"), &slot).unwrap();
        assert!(own_folders(&mirror, 0).is_err());
        // Not made yet is fine: the run makes them.
        std::fs::remove_file(&slot).unwrap();
        assert_eq!(own_folders(&mirror, 0).unwrap(), [slot, derived, caches]);
        let _ = std::fs::remove_dir_all(root);
    }

    fn args(action: &str) -> IntentArgs {
        IntentArgs { id: Some("b1".into()), action: Some(action.into()), scheme: Some("App".into()), remote: Some("git@github.com:a/b.git".into()), owner: Some("local".into()), ..Default::default() }
    }

    #[test]
    fn owner_is_required_and_plain() {
        let with = |owner: Option<&str>| validate(&IntentArgs { owner: owner.map(String::from), ..args("build") });
        assert!(with(Some("335281a9-9d21-4878-a39f-5672160334d9")).is_ok());
        let long = "a".repeat(65);
        for bad in [None, Some(""), Some("Host"), Some("a/b"), Some("../x"), Some("a_b"), Some(long.as_str())] {
            assert_eq!(with(bad).unwrap_err().code, "invalid", "{bad:?}");
        }
        assert!(with(Some(&long[..64])).is_ok());
        assert!(with(Some("a")).is_ok());
    }

    #[test]
    fn a_remote_from_another_machine_is_a_network_address() {
        let with = |owner: &str, remote: &str| validate(&IntentArgs { owner: Some(owner.into()), remote: Some(remote.into()), ..args("build") });
        for good in ["https://github.com/a/b.git", "http://h.local/a/b", "ssh://git@github.com/a/b.git", "git://h/a/b", "git@github.com:a/b.git", "github.com:a/b", "u.ser@h-1.example.com:a"] {
            assert!(with("host-a", good).is_ok(), "{good}");
        }
        // Paths on this Mac, in every spelling git takes for one.
        let mirror = "/Users/u/Library/Application Support/x/build-mirrors/0f1e";
        for bad in [mirror, "./repo", "../repo", "~/repo", "repo", "file:///Users/u/repo", "a/b@h:x", "dir/h:x", "h:", ":x", "h_x:y", "[::1]:x"] {
            let error = with("host-a", bad).unwrap_err();
            assert_eq!(error.code, "invalid", "{bad}");
            assert!(error.message == "“remote” must be a network address." || error.message == "Invalid “remote”.", "{bad}: {error:?}");
        }
        // This Mac's own agents keep any remote; the tests clone from local paths.
        assert!(with("local", mirror).is_ok());
        assert!(with("local", "./repo").is_ok());
    }

    #[test]
    fn local_keeps_the_old_mirror_and_another_owner_gets_its_own() {
        let data = Path::new("/d");
        let remote = "git@github.com:a/b.git";
        let local = mirror_folder(data, remote, "local");
        let name = local.file_name().unwrap().to_string_lossy().into_owned();
        assert_eq!(local.parent(), Some(Path::new("/d/build-mirrors")));
        assert_eq!(name, Sha256::digest(remote.as_bytes()).iter().map(|byte| format!("{byte:02x}")).collect::<String>());
        assert_eq!(mirror_folder(data, remote, "host-a"), Path::new("/d/build-mirrors").join(format!("{name}-host-a")));
        assert_ne!(mirror_folder(data, remote, "host-a"), mirror_folder(data, remote, "host-b"));
    }

    #[test]
    fn each_repository_and_owner_tests_on_its_own_hidden_simulator() {
        let data = Path::new("/d");
        let (a, b) = ("git@github.com:a/b.git", "git@github.com:a/c.git");
        let device = |remote: &str, owner: &str, slot: i64| test_device_name(&mirror_folder(data, remote, owner), slot);
        assert_ne!(device(a, "local", 0), device(b, "local", 0));
        assert_ne!(device(a, "host-a", 0), device(a, "host-b", 0));
        assert_ne!(device(a, "host-a", 0), device(a, "local", 0));
        assert_ne!(device(a, "local", 0), device(a, "local", 1));
        let name = test_device_name(Path::new("/d/build-mirrors/abc-host-a"), 3);
        let middle = name.strip_prefix("agentboard-test-").and_then(|rest| rest.strip_suffix("-3")).unwrap();
        assert_eq!(middle, &Sha256::digest(b"abc-host-a").iter().map(|byte| format!("{byte:02x}")).collect::<String>()[..8]);
    }

    #[test]
    fn an_artifact_is_only_a_file_or_folder_of_the_output_itself() {
        let root = scratch("artifacts");
        let out = root.join("out");
        std::fs::create_dir_all(out.join("attachments")).unwrap();
        std::fs::create_dir_all(out.join("App.xcarchive")).unwrap();
        std::fs::create_dir_all(root.join("elsewhere.xcarchive")).unwrap();
        std::fs::write(out.join("attachments/shot.png"), "png").unwrap();
        std::fs::write(root.join("secret"), "key").unwrap();
        let shot = artifact("b1", "screenshot", &out, &out.join("attachments/shot.png")).unwrap();
        assert_eq!((shot.id.as_str(), shot.kind.as_str(), shot.size), ("b1/attachments/shot.png", "screenshot", 3));
        assert_eq!(artifact("b1", "archive", &out, &out.join("App.xcarchive")).unwrap().id, "b1/App.xcarchive");
        // Links the build left, to a secret or even to its own file, and names reaching out of the folder.
        std::os::unix::fs::symlink(root.join("secret"), out.join("attachments/x.png")).unwrap();
        std::os::unix::fs::symlink(out.join("attachments/shot.png"), out.join("attachments/y.png")).unwrap();
        std::os::unix::fs::symlink(root.join("elsewhere.xcarchive"), out.join("Other.xcarchive")).unwrap();
        for (kind, path) in [
            ("screenshot", out.join("attachments/x.png")),
            ("screenshot", out.join("attachments/y.png")),
            ("screenshot", out.join("attachments/../../secret")),
            ("screenshot", out.join(root.join("secret"))),
            ("screenshot", out.join("attachments")),
            ("archive", out.join("Other.xcarchive")),
            ("xcresult", out.join("result.xcresult")),
        ] {
            assert!(artifact("b1", kind, &out, &path).is_none(), "{kind} {}", path.display());
        }
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn a_run_writes_its_owner_before_anything_can_fail() {
        let data = scratch("owner");
        let remote = text(&data.join("missing"));
        let error = run(&IntentArgs { id: Some("b2".into()), base: Some("abc".into()), remote: Some(remote), ..args("build") }, &data, &|_| {}).unwrap_err();
        assert_eq!(error.code, "failed", "{error:?}");
        assert_eq!(std::fs::read_to_string(data.join("build-outputs/b2/owner")).unwrap(), "local");
        let _ = std::fs::remove_dir_all(data);
    }

    #[test]
    fn a_used_build_id_is_refused() {
        let data = std::env::temp_dir().join(format!("mac-build-reuse-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&data);
        std::fs::create_dir_all(data.join("build-outputs/b1")).unwrap();
        let error = run(&IntentArgs { base: Some("abc".into()), ..args("build") }, &data, &|_| {}).unwrap_err();
        assert_eq!((error.code.as_str(), error.message.as_str()), ("invalid", "This build id was already used."));
        assert!(!data.join("build-mirrors").exists());
        let _ = std::fs::remove_dir_all(data);
    }

    #[test]
    fn commands_per_action_and_destination() {
        let (derived, out) = (Path::new("/d"), Path::new("/o"));
        let build = command(&args("build"), Some(("-project", "App.xcodeproj")), "generic/platform=iOS", derived, out);
        assert_eq!(build.join(" "), "xcodebuild build -scheme App -project App.xcodeproj -configuration Debug -destination generic/platform=iOS -derivedDataPath /d -resultBundlePath /o/result.xcresult -IDEPackageSupportDisableManifestSandbox=YES OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox CODE_SIGNING_ALLOWED=NO");
        let archive = command(&args("archive"), Some(("-workspace", "App.xcworkspace")), "platform=macOS", derived, out);
        assert_eq!(archive.join(" "), "xcodebuild archive -scheme App -workspace App.xcworkspace -configuration Release -destination platform=macOS -derivedDataPath /d -resultBundlePath /o/result.xcresult -archivePath /o/App.xcarchive -IDEPackageSupportDisableManifestSandbox=YES OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox CODE_SIGNING_ALLOWED=NO");
        let test = command(&args("test"), None, "id=ABC", derived, out);
        assert_eq!(test.join(" "), "xcodebuild test -scheme App -configuration Debug -destination id=ABC -derivedDataPath /d -resultBundlePath /o/result.xcresult -IDEPackageSupportDisableManifestSandbox=YES OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox CODE_SIGN_IDENTITY=-");
    }

    #[test]
    fn a_simulator_build_goes_to_the_card_device() {
        let (derived, out) = (Path::new("/d"), Path::new("/o"));
        let device = "8E2C1A40-5B7D-4C3E-9F10-2A6B7C8D9E0F";
        let simulator = IntentArgs { destination: Some("simulator".into()), device: Some(device.into()), ..args("build") };
        let to = destination(simulator.destination.as_deref(), simulator.device.as_deref());
        assert_eq!(to, "id=8E2C1A40-5B7D-4C3E-9F10-2A6B7C8D9E0F");
        let build = command(&simulator, Some(("-workspace", "ios/App.xcworkspace")), &to, derived, out);
        assert_eq!(build.join(" "), "xcodebuild build -scheme App -workspace ios/App.xcworkspace -configuration Debug -destination id=8E2C1A40-5B7D-4C3E-9F10-2A6B7C8D9E0F -derivedDataPath /d -resultBundlePath /o/result.xcresult -IDEPackageSupportDisableManifestSandbox=YES OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox CODE_SIGN_IDENTITY=-");
        // The line `run` takes its device from: the card's, none for macOS, the hidden one only for a test.
        let never = || -> Result<String, IntentError> { panic!("no hidden simulator here") };
        assert_eq!(target(&simulator, never).unwrap().as_deref(), Some(device));
        assert_eq!(target(&IntentArgs { destination: Some("macos".into()), ..args("test") }, never).unwrap(), None);
        assert_eq!(target(&args("build"), never).unwrap(), None);
        assert_eq!(target(&args("test"), || Ok("HIDDEN".into())).unwrap().as_deref(), Some("HIDDEN"));
        assert_eq!(destination(None, None), "generic/platform=iOS");
        assert_eq!(destination(Some("device"), None), "generic/platform=iOS");
        assert_eq!(destination(Some("macos"), Some(device)), "platform=macOS");
    }

    #[test]
    fn simulator_only_builds_for_a_device_named_by_its_udid() {
        let udid = "8E2C1A40-5B7D-4C3E-9F10-2A6B7C8D9E0F";
        let with = |action: &str, device: Option<&str>, app: Option<&str>| validate(&IntentArgs { destination: Some("simulator".into()), device: device.map(String::from), app: app.map(String::from), ..args(action) });
        assert!(with("build", Some(udid), None).is_ok());
        assert!(with("build", Some(&udid.to_lowercase()), Some("My App.app")).is_ok());
        for action in ["test", "archive"] {
            let error = with(action, Some(udid), None).unwrap_err();
            assert_eq!((error.code.as_str(), error.message.as_str()), ("invalid", "“simulator” only builds; use test or archive without it."));
        }
        assert_eq!(with("build", None, None).unwrap_err().message, "Missing “device”.");
        for device in ["", "booted", "8E2C1A40-5B7D-4C3E-9F10-2A6B7C8D9E0", "8E2C1A40-5B7D-4C3E-9F10-2A6B7C8D9E0G", "8E2C1A405B7D-4C3E-9F10-2A6B7C8D9E0F-", "../8E2C1A40-5B7D-4C3E-9F10-2A6B7C8D9E0F", "-8E2C1A40-5B7D-4C3E-9F10-2A6B7C8D9E0"] {
            assert_eq!(with("build", Some(device), None).unwrap_err().message, "Invalid “device”.", "{device}");
        }
        for app in ["App", "a/App.app", "../App.app", ".app", "-App.app", "App;x.app", "App.app/x", ""] {
            assert_eq!(with("build", Some(udid), Some(app)).unwrap_err().message, "Invalid “app”.", "{app}");
        }
    }

    #[test]
    fn directory_is_a_folder_inside_the_repository() {
        let with = |directory: &str| validate(&IntentArgs { directory: Some(directory.into()), ..args("build") });
        assert!(with("apps/mobile").is_ok());
        assert!(with(".").is_ok());
        for bad in ["../x", "apps/../../x", "/etc", "-C", "a;b", "a\nb", ""] {
            assert_eq!(with(bad).unwrap_err().code, "invalid", "{bad}");
        }
        let root = scratch("directory");
        let slot = root.join("slot");
        std::fs::create_dir_all(slot.join("apps/mobile")).unwrap();
        std::fs::create_dir_all(root.join("outside")).unwrap();
        std::fs::write(slot.join("file"), "x").unwrap();
        std::os::unix::fs::symlink(root.join("outside"), slot.join("out")).unwrap();
        std::os::unix::fs::symlink(slot.join("apps"), slot.join("inner")).unwrap();
        assert_eq!(app_folder(&slot, None).unwrap(), slot);
        assert_eq!(app_folder(&slot, Some("apps/mobile")).unwrap(), slot.join("apps/mobile"));
        // A link the repository holds counts where it leads.
        assert_eq!(app_folder(&slot, Some("inner/mobile")).unwrap(), slot.join("apps/mobile"));
        for bad in ["missing", "file", "out"] {
            let error = app_folder(&slot, Some(bad)).unwrap_err();
            assert_eq!((error.code.as_str(), error.message.as_str()), ("invalid", "“directory” isn't a folder in the repository."), "{bad}");
        }
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn each_lockfile_gives_its_install_command() {
        let root = scratch("lockfiles");
        let slot = root.join("slot");
        let app = slot.join("apps/mobile");
        std::fs::create_dir_all(&app).unwrap();
        // Above the slot is not the repository's.
        std::fs::write(root.join("package-lock.json"), "{}").unwrap();
        let found = || {
            let (folder, command, inputs) = dependencies(&app, &slot);
            (folder, command.join(" "), inputs)
        };
        assert_eq!(found(), (app.clone(), "npm install".into(), vec![app.join("package.json")]));
        std::fs::write(slot.join("package-lock.json"), "{}").unwrap();
        assert_eq!(found(), (slot.clone(), "npm ci".into(), vec![slot.join("package-lock.json")]));
        // The nearest folder with a lockfile wins; in one folder bun, then pnpm, then yarn, then npm.
        for (lock, command) in [("yarn.lock", "yarn install --frozen-lockfile"), ("pnpm-lock.yaml", "pnpm install --frozen-lockfile"), ("bun.lockb", "bun install --frozen-lockfile"), ("bun.lock", "bun install --frozen-lockfile")] {
            std::fs::write(app.join(lock), "x").unwrap();
            assert_eq!(found(), (app.clone(), command.into(), vec![app.join(lock)]), "{lock}");
        }
        for lock in ["bun.lock", "bun.lockb", "pnpm-lock.yaml"] {
            std::fs::remove_file(app.join(lock)).unwrap();
        }
        // npm's lockfile beside Yarn's: Yarn wins.
        std::fs::write(app.join("package-lock.json"), "{}").unwrap();
        assert_eq!(found().1, "yarn install --frozen-lockfile");
        std::fs::remove_file(app.join("package-lock.json")).unwrap();
        std::fs::write(app.join(".yarnrc.yml"), "nodeLinker: node-modules\n").unwrap();
        assert_eq!(found().1, "yarn install --immutable");
        // A lockfile that is a link is not read: it could lead out of the repository.
        std::fs::remove_file(app.join("yarn.lock")).unwrap();
        std::os::unix::fs::symlink(root.join("package-lock.json"), app.join("package-lock.json")).unwrap();
        assert_eq!(found().1, "npm ci");
        assert_eq!(found().0, slot);
        let _ = std::fs::remove_dir_all(root);
    }

    /// Runs `prepare` on `folder` with a step that only records what it was asked and leaves what a
    /// real run would (packages; for prebuild an ios folder with a project, `rm -rf ios` removing
    /// it; pods, a workspace and a new `Podfile.lock`), answering 1 for the step named `failing`
    /// and `cancelled` for the one named `cancelling`.
    fn preparing(folder: &Path, prepared: Prepared, ios_tracked: bool, failing: Option<&str>, cancelling: Option<&str>) -> (Vec<String>, Result<Option<Failure>, IntentError>) {
        let asked = RefCell::new(Vec::new());
        let step = |name: &str, command: &[String], directory: &Path| -> Result<(i64, VecDeque<String>), IntentError> {
            asked.borrow_mut().push(format!("{name}: {} in {}", command.join(" "), directory.strip_prefix(folder).map(text).unwrap_or_default()));
            if cancelling == Some(name) {
                return Err(stopped());
            }
            if failing == Some(name) {
                return Ok((1, VecDeque::from(["boom".to_string()])));
            }
            match (name, command[0].as_str()) {
                ("deps", _) => std::fs::create_dir_all(directory.join("node_modules")).unwrap(),
                ("prebuild", "/bin/rm") => remove(&directory.join("ios")),
                ("prebuild", _) => std::fs::create_dir_all(directory.join("ios/App.xcodeproj")).unwrap(),
                ("pods", _) => {
                    std::fs::create_dir_all(directory.join("Pods")).unwrap();
                    std::fs::create_dir_all(directory.join("App.xcworkspace")).unwrap();
                    std::fs::write(directory.join("Podfile.lock"), "PODFILE CHECKSUM: fake").unwrap();
                }
                _ => {}
            }
            Ok((0, VecDeque::new()))
        };
        let result = prepare(folder, folder, prepared, ios_tracked, &folder.join(".stamps"), &step);
        (asked.into_inner(), result)
    }

    fn prepared(folder: &Path, prepared: Prepared, ios_tracked: bool, failing: Option<&str>) -> (Vec<String>, Option<Failure>) {
        let (asked, result) = preparing(folder, prepared, ios_tracked, failing, None);
        (asked, result.unwrap())
    }

    const EXPO: Prepared = Prepared::JavaScript { expo: true };
    const BARE: Prepared = Prepared::JavaScript { expo: false };

    #[test]
    fn prebuild_runs_for_expo_when_the_repository_holds_no_ios_folder() {
        let package: Value = serde_json::json!({"dependencies": {"react-native": "0.80.0"}, "devDependencies": {"expo": "54.0.0"}, "peerDependencies": {"left-pad": "1"}});
        assert!(listed(&package, "react-native") && listed(&package, "expo") && !listed(&package, "left-pad"));
        assert!(!listed(&serde_json::json!({"dependencies": []}), "expo"));
        let folder = scratch("prebuild");
        std::fs::write(folder.join("package-lock.json"), "{}").unwrap();
        std::fs::write(folder.join("app.json"), "{\"expo\": {}}").unwrap();
        let (rm, prebuild) = ("prebuild: /bin/rm -rf ios in ", "prebuild: npx expo prebuild --platform ios --no-install in ");
        assert_eq!(prepared(&folder, EXPO, false, None).0, ["deps: npm ci in ", rm, prebuild]);
        // It runs on every build; with its inputs unchanged and a project there, nothing is removed first.
        assert_eq!(prepared(&folder, EXPO, false, None).0, [prebuild]);
        std::fs::write(folder.join("app.json"), "{\"expo\": {\"name\": \"B\"}}").unwrap();
        assert_eq!(prepared(&folder, EXPO, false, None).0, [rm, prebuild]);
        assert_eq!(prepared(&folder, EXPO, false, None).0, [prebuild]);
        std::fs::remove_dir_all(folder.join("ios/App.xcodeproj")).unwrap();
        assert_eq!(prepared(&folder, EXPO, false, None).0, [rm, prebuild]);
        // A failing prebuild stops the run: the pods it would have reached are not installed.
        std::fs::write(folder.join("ios/Podfile"), "pod 'A'").unwrap();
        let (asked, failure) = prepared(&folder, EXPO, false, Some("prebuild"));
        assert_eq!((asked, failure.map(|failure| failure.0)), (vec![prebuild.to_string()], Some(1)));
        assert_eq!(prepared(&folder, EXPO, true, None).0, ["pods: pod install in ios"]);
        assert_eq!(prepared(&folder, BARE, false, None).0, Vec::<String>::new());
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_step_is_skipped_while_its_inputs_and_its_output_stay() {
        let folder = scratch("stamps");
        std::fs::create_dir_all(folder.join("ios")).unwrap();
        std::fs::write(folder.join("yarn.lock"), "one").unwrap();
        std::fs::write(folder.join("ios/Podfile"), "pod 'A'").unwrap();
        let (deps, pods) = ("deps: yarn install --frozen-lockfile in ", "pods: pod install in ios");
        assert_eq!(prepared(&folder, BARE, true, None).0, [deps, pods]);
        // The pods stamp is taken after the step, from the Podfile.lock pod install wrote.
        assert_eq!(prepared(&folder, BARE, true, None).0, Vec::<String>::new());
        // The pods follow the packages: a new lockfile runs both.
        std::fs::write(folder.join("yarn.lock"), "two").unwrap();
        assert_eq!(prepared(&folder, BARE, true, None).0, [deps, pods]);
        std::fs::write(folder.join("ios/Podfile.lock"), "A: 1").unwrap();
        assert_eq!(prepared(&folder, BARE, true, None).0, [pods]);
        std::fs::remove_dir_all(folder.join("node_modules")).unwrap();
        assert_eq!(prepared(&folder, BARE, true, None).0, [deps]);
        std::fs::remove_dir_all(folder.join("ios/Pods")).unwrap();
        assert_eq!(prepared(&folder, BARE, true, None).0, [pods]);
        std::fs::remove_dir_all(folder.join("ios/App.xcworkspace")).unwrap();
        assert_eq!(prepared(&folder, BARE, true, None).0, [pods]);
        // What the deps stamp reads: package.json and the patches folder's files.
        std::fs::write(folder.join("package.json"), "{}").unwrap();
        assert_eq!(prepared(&folder, BARE, true, None).0, [deps, pods]);
        std::fs::create_dir_all(folder.join("patches")).unwrap();
        std::fs::write(folder.join("patches/a+1.0.0.patch"), "x").unwrap();
        assert_eq!(prepared(&folder, BARE, true, None).0, [deps, pods]);
        // Yarn 2 moved in: another command, so both run again.
        std::fs::write(folder.join(".yarnrc.yml"), "nodeLinker: node-modules\n").unwrap();
        let immutable = "deps: yarn install --immutable in ";
        assert_eq!(prepared(&folder, BARE, true, None).0, [immutable, pods]);
        // A failed step stamps nothing, stops the rest and answers its command and lines.
        std::fs::write(folder.join("yarn.lock"), "three").unwrap();
        let (asked, failure) = prepared(&folder, BARE, true, Some("deps"));
        assert_eq!(asked, [immutable]);
        assert_eq!(failure, Some((1, vec!["yarn".to_string(), "install".into(), "--immutable".into()], VecDeque::from(["boom".to_string()]))));
        // Back to the lockfile of the last success, the step runs anyway: the failed one may have left half its packages.
        std::fs::write(folder.join("yarn.lock"), "two").unwrap();
        assert_eq!(prepared(&folder, BARE, true, None).0, [immutable]);
        // The same for a cancelled step.
        std::fs::write(folder.join("yarn.lock"), "three").unwrap();
        assert_eq!(preparing(&folder, BARE, true, None, Some("deps")).1.unwrap_err().code, "cancelled");
        std::fs::write(folder.join("yarn.lock"), "two").unwrap();
        assert_eq!(prepared(&folder, BARE, true, None).0, [immutable]);
        // A failed pods runs again next time, though its inputs are back to its last success.
        std::fs::write(folder.join("ios/Podfile"), "pod 'B'").unwrap();
        assert_eq!(prepared(&folder, BARE, true, Some("pods")).1.map(|failure| failure.0), Some(1));
        std::fs::write(folder.join("ios/Podfile"), "pod 'A'").unwrap();
        std::fs::write(folder.join("ios/Podfile.lock"), "PODFILE CHECKSUM: fake").unwrap();
        assert_eq!(prepared(&folder, BARE, true, None).0, [pods]);
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_native_app_with_a_podfile_installs_its_pods_in_its_folder() {
        let folder = scratch("native-pods");
        std::fs::write(folder.join("Podfile"), "pod 'A'").unwrap();
        // The choice `run` makes: JavaScript first, else a Podfile of the folder's own.
        let react = serde_json::json!({"dependencies": {"react-native": "0.80.0"}});
        assert_eq!(preparation(Some(&react), &folder), Some(BARE));
        assert_eq!(preparation(None, &folder), Some(Prepared::Pods));
        assert_eq!(preparation(None, &folder.join("ios")), None);
        assert_eq!(prepared(&folder, Prepared::Pods, false, None).0, ["pods: pod install in "]);
        assert_eq!(prepared(&folder, Prepared::Pods, false, None).0, Vec::<String>::new());
        std::fs::write(folder.join("Podfile"), "pod 'B'").unwrap();
        assert_eq!(prepared(&folder, Prepared::Pods, false, None).0, ["pods: pod install in "]);
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_file_the_core_cannot_read_as_its_own_makes_its_step_not_fresh() {
        let folder = scratch("own-files");
        let command = words(&["npm", "ci"]);
        std::fs::write(folder.join("lock"), "x").unwrap();
        let read = stamp(&command, &[folder.join("lock")], "").unwrap();
        assert_ne!(stamp(&command, &[folder.join("absent")], ""), None);
        assert_ne!(stamp(&command, &[folder.join("absent")], "").unwrap(), read);
        std::os::unix::fs::symlink(folder.join("lock"), folder.join("link")).unwrap();
        let big = std::fs::File::create(folder.join("big")).unwrap();
        big.set_len(CAP + 1).unwrap();
        for file in ["link", "big"] {
            assert_eq!(stamp(&command, &[folder.join(file)], ""), None, "{file}");
            assert_eq!(own_file(&folder.join(file)), None, "{file}");
        }
        assert_eq!(own_file(&folder.join("lock")).as_deref(), Some(&b"x"[..]));
        // Not fresh, even with a stamp file and an output there.
        std::fs::create_dir_all(folder.join("out")).unwrap();
        std::fs::write(folder.join("stamp"), &read).unwrap();
        assert!(fresh(&folder.join("stamp"), Some(&read), &folder.join("out")) && !fresh(&folder.join("stamp"), None, &folder.join("out")));
        // Patches: only a real folder's regular files, sorted, and at most 200.
        let patches_folder = folder.join("app/patches");
        std::fs::create_dir_all(patches_folder.join("nested")).unwrap();
        for name in ["b.patch", "a.patch"] {
            std::fs::write(patches_folder.join(name), "x").unwrap();
        }
        std::os::unix::fs::symlink(folder.join("lock"), patches_folder.join("c.patch")).unwrap();
        assert_eq!(patches(&folder.join("app")), Some(vec![patches_folder.join("a.patch"), patches_folder.join("b.patch")]));
        for n in 0..199 {
            std::fs::write(patches_folder.join(format!("p{n}.patch")), "x").unwrap();
        }
        assert_eq!(patches(&folder.join("app")), None);
        std::fs::create_dir_all(folder.join("linked")).unwrap();
        std::os::unix::fs::symlink(&patches_folder, folder.join("linked/patches")).unwrap();
        assert_eq!(patches(&folder.join("linked")), Some(Vec::new()));
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn every_step_runs_through_sandbox_exec_with_the_profile() {
        let folder = scratch("launch");
        let env = HashMap::from([("CI".to_string(), "1".to_string())]);
        let spec = launch(&words(&["/bin/rm", "-rf", "ios"]), &folder, &env, &folder, &folder, Some("(version 1)"));
        assert_eq!(spec.executable, "/usr/bin/sandbox-exec");
        assert_eq!(spec.arguments[..2], ["-p", "(version 1)"]);
        assert!(spec.arguments.ends_with(&words(&["/bin/rm", "-rf", "ios"])), "{:?}", spec.arguments);
        assert_ne!(launch(&words(&["npm", "ci"]), &folder, &env, &folder, &folder, None).executable, "/usr/bin/sandbox-exec");
        // A program missing from the PATH ends the run with code tools.
        let error = installed("pod", "/nowhere").unwrap_err();
        assert_eq!((error.code.as_str(), error.message.as_str()), ("tools", "CocoaPods isn't installed on this Mac."));
        assert!(installed("rm", "/bin").is_ok());
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_javascript_app_builds_the_one_workspace_of_its_ios_folder() {
        let folder = scratch("container");
        std::fs::create_dir_all(folder.join("ios/App.xcworkspace")).unwrap();
        std::fs::create_dir_all(folder.join("ios/App.xcodeproj")).unwrap();
        std::fs::create_dir_all(folder.join("Root.xcodeproj")).unwrap();
        let found = |args: &IntentArgs, javascript: bool| container(args, &folder, javascript).unwrap();
        assert_eq!(found(&args("build"), true), Some(("-workspace", "ios/App.xcworkspace".to_string())));
        assert_eq!(found(&args("build"), false), Some(("-project", "Root.xcodeproj".to_string())));
        assert_eq!(found(&IntentArgs { workspace: Some("Other.xcworkspace".into()), ..args("build") }, true), Some(("-workspace", "Other.xcworkspace".to_string())));
        // Two workspaces there: the folder's own rule.
        std::fs::create_dir_all(folder.join("ios/Second.xcworkspace")).unwrap();
        assert_eq!(found(&args("build"), true), Some(("-project", "Root.xcodeproj".to_string())));
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_missing_program_says_what_this_mac_lacks() {
        for (program, message) in [("npm", "Node isn't installed on this Mac."), ("npx", "Node isn't installed on this Mac."), ("pod", "CocoaPods isn't installed on this Mac."), ("bun", "Bun isn't installed on this Mac."), ("pnpm", "pnpm isn't installed on this Mac."), ("yarn", "Yarn isn't installed on this Mac.")] {
            assert_eq!(missing(program), message);
        }
        use std::os::unix::fs::PermissionsExt;
        let folder = scratch("found");
        std::fs::create_dir_all(folder.join("bin")).unwrap();
        std::fs::write(folder.join("bin/pod"), "#!/bin/sh\n").unwrap();
        std::fs::write(folder.join("bin/npm"), "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(folder.join("bin/pod"), std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::create_dir_all(folder.join("bin/yarn")).unwrap();
        let path = format!("/nowhere::{}", folder.join("bin").display());
        assert!(found("pod", &path));
        // Not executable, a folder, or absent.
        assert!(!found("npm", &path) && !found("yarn", &path) && !found("bun", &path));
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn the_shell_path_is_what_lies_between_the_markers() {
        assert_eq!(between_markers("Welcome!\n__PATH__/opt/homebrew/bin:/usr/bin__END__bye").as_deref(), Some("/opt/homebrew/bin:/usr/bin"));
        assert_eq!(between_markers("__PATH____END__"), None);
        assert_eq!(between_markers("/usr/bin"), None);
        assert_eq!(between_markers("__PATH__/usr/bin"), None);
    }

    #[test]
    fn a_simulator_build_takes_its_one_real_app_from_products() {
        let root = scratch("products");
        let derived = root.join("derived");
        let products = derived.join("Build/Products");
        let folder = products.join("Debug-iphonesimulator");
        std::fs::create_dir_all(&folder).unwrap();
        let take = |app: Option<&str>| product(&derived, "Debug", app);
        assert_eq!(take(None).unwrap_err(), "The build left no app.");
        // A UI test's runner, a link (even to an app inside Products) and a file are no product.
        std::fs::create_dir_all(folder.join("AppUITests-Runner.app")).unwrap();
        std::fs::create_dir_all(products.join("Hidden.app")).unwrap();
        std::os::unix::fs::symlink(products.join("Hidden.app"), folder.join("Linked.app")).unwrap();
        std::fs::write(folder.join("File.app"), "x").unwrap();
        assert_eq!(take(None).unwrap_err(), "The build left no app.");
        std::fs::create_dir_all(folder.join("A.app")).unwrap();
        assert_eq!(take(None).unwrap(), folder.join("A.app"));
        assert_eq!(take(Some("Other.app")).unwrap_err(), "The build left no Other.app; found: A.app.");
        assert_eq!(take(Some("A.app")).unwrap(), folder.join("A.app"));
        std::fs::create_dir_all(folder.join("B.app")).unwrap();
        assert_eq!(take(None).unwrap_err(), "Several apps were built: A.app, B.app. Name one with `app`.");
        assert_eq!(take(Some("B.app")).unwrap(), folder.join("B.app"));
        assert_eq!(take(Some("C.app")).unwrap_err(), "The build left no C.app; found: A.app, B.app.");
        // A configuration folder linked out of Products holds real folders, but not the build's.
        std::fs::create_dir_all(root.join("elsewhere/E.app")).unwrap();
        std::os::unix::fs::symlink(root.join("elsewhere"), products.join("Release-iphonesimulator")).unwrap();
        assert_eq!(product(&derived, "Release", None).unwrap_err(), "The build left no app.");
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn the_product_is_copied_to_app_app_never_through_what_the_build_left() {
        let root = scratch("copy");
        let chosen = root.join("A.app");
        std::fs::create_dir_all(chosen.join("A.app")).unwrap();
        std::fs::write(chosen.join("A.app/x.plist"), "x").unwrap();
        let outputs = root.join("build-outputs");
        let target = root.join("target");
        std::fs::create_dir_all(&target).unwrap();
        let fresh = |id: &str| {
            let out = outputs.join(id);
            std::fs::create_dir_all(&out).unwrap();
            out
        };
        // A plain copy.
        let out = fresh("b1");
        let app = copy_app(&chosen, &out, "b1").unwrap();
        assert_eq!((app.id.as_str(), app.kind.as_str()), ("b1/App.app", "app"));
        assert!(out.join("App.app/A.app/x.plist").is_file() && !outputs.join(".b1.app").exists());
        // An empty folder there is replaced.
        let out = fresh("b2");
        std::fs::create_dir(out.join("App.app")).unwrap();
        assert_eq!(copy_app(&chosen, &out, "b2").unwrap().id, "b2/App.app");
        assert!(out.join("App.app/A.app/x.plist").is_file());
        // A link, a file or a folder holding a link: nothing is written through them.
        let planted: [(&str, &dyn Fn(&Path)); 3] = [
            ("b3", &|copy: &Path| std::os::unix::fs::symlink(&target, copy).unwrap()),
            ("b4", &|copy: &Path| std::fs::write(copy, "x").unwrap()),
            ("b5", &|copy: &Path| {
                std::fs::create_dir(copy).unwrap();
                std::os::unix::fs::symlink(&target, copy.join("A.app")).unwrap();
            }),
        ];
        for (id, plant) in planted {
            let out = fresh(id);
            plant(&out.join("App.app"));
            assert_eq!(copy_app(&chosen, &out, id).unwrap_err(), "The build left no app.", "{id}");
            assert!(std::fs::read_dir(&target).unwrap().next().is_none(), "{id}");
            assert!(std::fs::symlink_metadata(outputs.join(format!(".{id}.app"))).is_err(), "{id}");
        }
        // A copy that fails.
        let out = fresh("b6");
        assert_eq!(copy_app(&root.join("Missing.app"), &out, "b6").unwrap_err(), "The build left no app.");
        assert!(std::fs::symlink_metadata(out.join("App.app")).is_err() && std::fs::symlink_metadata(outputs.join(".b6.app")).is_err());
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn any_failed_run_answers_its_log() {
        let tail = VecDeque::from(["ld: error".to_string()]);
        assert_eq!(log(65, tail.clone()), Some(vec!["ld: error".to_string()]));
        assert_eq!(log(0, tail), None);
    }

    #[test]
    fn a_failure_keeps_the_last_sixty_lines_each_cut() {
        let mut tail = VecDeque::new();
        for n in 0..100 {
            keep(&mut tail, &format!("line {n}"));
        }
        assert_eq!((tail.len(), tail.front().unwrap().as_str(), tail.back().unwrap().as_str()), (60, "line 40", "line 99"));
        keep(&mut tail, &"é".repeat(2500));
        assert_eq!((tail.len(), tail.front().unwrap().as_str(), tail.back().unwrap().chars().count()), (60, "line 41", 2000));
    }

    #[test]
    fn prune_drops_day_old_outputs_and_week_old_archives() {
        let root = std::env::temp_dir().join(format!("mac-build-prune-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let hours = |count: u64| std::time::SystemTime::now() - std::time::Duration::from_secs(count * 3600);
        let entry = |name: &str, archive: bool, modified: std::time::SystemTime| {
            let folder = root.join(name);
            std::fs::create_dir_all(if archive { folder.join("App.xcarchive") } else { folder.clone() }).unwrap();
            std::fs::File::open(&folder).unwrap().set_modified(modified).unwrap();
        };
        entry("fresh", false, hours(1));
        entry("stale", false, hours(25));
        entry("archive", true, hours(48));
        entry("old-archive", true, hours(8 * 24));
        prune(&root, std::time::SystemTime::now());
        let left: HashSet<String> = std::fs::read_dir(&root).unwrap().flatten().map(|entry| entry.file_name().to_string_lossy().into_owned()).collect();
        assert_eq!(left, HashSet::from(["fresh".to_string(), "archive".to_string()]));
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn rejects_unsafe_fields() {
        assert!(validate(&args("build")).is_ok());
        let cases: [fn(&mut IntentArgs); 8] = [
            |a| a.scheme = Some("App;rm".into()),
            |a| a.scheme = Some("-quiet".into()),
            |a| a.project = Some("../x.xcodeproj".into()),
            |a| a.workspace = Some("/etc/x.xcworkspace".into()),
            |a| a.action = Some("clean".into()),
            |a| a.destination = Some("tvos".into()),
            |a| a.id = Some("../x".into()),
            |a| a.remote = Some("ext::sh -c x".into()),
        ];
        for change in cases {
            let mut bad = args("build");
            change(&mut bad);
            assert_eq!(validate(&bad).unwrap_err().code, "invalid", "{bad:?}");
        }
    }

    /// A repository of one commit at `<root>/origin`, made with none of the machine's own git
    /// config that could change it (signing, hooks): its path and that commit.
    fn origin(root: &Path) -> (PathBuf, String) {
        let origin = root.join("origin");
        std::fs::create_dir_all(&origin).unwrap();
        let run = |list: &[&str]| git(Some(&origin), list).unwrap();
        run(&["init", "-q"]);
        std::fs::write(origin.join("a.txt"), "one\n").unwrap();
        run(&["add", "."]);
        run(&["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "a"]);
        let base = run(&["rev-parse", "HEAD"]);
        (origin, base)
    }

    #[test]
    fn a_pack_brings_only_the_changes_and_leaves_the_other_files_alone() {
        let root = scratch("pack");
        let (origin, base) = origin(&root);
        let (mirror, out) = (root.join("mirror"), root.join("out"));
        let slot = mirror.join("slots/0");
        std::fs::create_dir_all(&out).unwrap();
        let work = root.join("work");
        git(None, &["clone", &text(&origin), &text(&work)]).unwrap();
        std::fs::write(work.join(".git/info/exclude"), "Builds\n").unwrap();
        std::fs::create_dir_all(work.join("Builds")).unwrap();
        std::fs::write(work.join("Builds/kept"), "kept").unwrap();
        std::fs::write(work.join("Builds/gone"), "gone").unwrap();
        let send = |whole: bool| {
            let source = crate::mac_build_source::source(&work, Some("Builds"), whole).unwrap();
            assert_eq!(source.base, base);
            let done = sync(&text(&origin), &base, &[], Some((&source.pack.unwrap().file, &source.state)), &mirror, &slot, &out, None);
            (source.state, done)
        };
        let (first, done) = send(false);
        done.unwrap();
        crate::mac_build_source::sent(&work, &first);
        let modified = || std::fs::metadata(slot.join("Builds/kept")).unwrap().modified().unwrap();
        let before = modified();
        std::fs::remove_file(work.join("Builds/gone")).unwrap();
        std::fs::write(work.join("Builds/new"), "new").unwrap();
        send(false).1.unwrap();
        assert_eq!(modified(), before);
        assert!(slot.join("Builds/new").exists() && !slot.join("Builds/gone").exists());
        // A mirror made anew lacks the last build: said as `stale`, and everything sent mends it.
        std::fs::remove_dir_all(&mirror).unwrap();
        assert_eq!(send(false).1.unwrap_err().code, "stale");
        send(true).1.unwrap();
        assert_eq!(std::fs::read_to_string(slot.join("Builds/kept")).unwrap(), "kept");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_patch_that_does_not_apply_is_code_patch() {
        let root = scratch("patch");
        let (origin, base) = origin(&root);
        let (mirror, out) = (root.join("mirror"), root.join("out"));
        let slot = mirror.join("slots/0");
        std::fs::create_dir_all(&out).unwrap();
        let patch = b"--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-nope\n+two\n";
        let error = sync(&text(&origin), &base, patch, None, &mirror, &slot, &out, None).unwrap_err();
        assert_eq!(error.code, "patch", "{error:?}");
        let good = b"--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-one\n+two\n";
        sync(&text(&origin), &base, good, None, &mirror, &slot, &out, None).unwrap();
        assert_eq!(std::fs::read_to_string(slot.join("a.txt")).unwrap(), "two\n");
        assert_eq!(slot_git(&mirror, &slot, &["ls-files"]).unwrap(), "a.txt");
        // A hook in the mirror runs at a checkout of the slot when hooks are on, as plain git shows.
        use std::os::unix::fs::PermissionsExt;
        let (hook, hooked) = (mirror.join("hooks/post-checkout"), root.join("hooked"));
        std::fs::create_dir_all(hook.parent().unwrap()).unwrap();
        std::fs::write(&hook, format!("#!/bin/sh\ntouch '{}'\n", hooked.display())).unwrap();
        std::fs::set_permissions(&hook, std::fs::Permissions::from_mode(0o755)).unwrap();
        let hooks = format!("core.hooksPath={}", mirror.join("hooks").display());
        git(Some(&slot), &["-c", &hooks, "checkout", "--force", "--detach", &base]).unwrap();
        assert!(hooked.exists(), "the hook never runs here, so its absence below would prove nothing");
        std::fs::remove_file(&hooked).unwrap();
        sync(&text(&origin), &base, good, None, &mirror, &slot, &out, None).unwrap();
        assert!(!hooked.exists());
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn packages_pods_and_an_untracked_ios_folder_survive_the_sync() {
        let root = scratch("survive");
        let (origin, base) = origin(&root);
        let (mirror, out) = (root.join("mirror"), root.join("out"));
        let slot = mirror.join("slots/0");
        std::fs::create_dir_all(&out).unwrap();
        let sync_to = |base: &str, directory: Option<&str>| sync(&text(&origin), base, &[], None, &mirror, &slot, &out, directory).unwrap();
        let write = |files: &[&str]| {
            for file in files {
                std::fs::create_dir_all(slot.join(file).parent().unwrap()).unwrap();
                std::fs::write(slot.join(file), "x").unwrap();
            }
        };
        sync_to(&base, Some("apps/mobile"));
        let kept = ["apps/mobile/node_modules/a/index.js", "node_modules/b.js", "apps/mobile/ios/Pods/x", "apps/mobile/ios/App.xcworkspace/y"];
        let gone = ["ios/stray", "stray.txt", "apps/mobile/stray.txt"];
        write(&kept);
        write(&gone);
        // The folder as given, spelled loosely, is the same folder.
        sync_to(&base, Some("./apps//mobile"));
        for file in kept {
            assert!(slot.join(file).exists(), "{file}");
        }
        for file in gone {
            assert!(!slot.join(file).exists(), "{file}");
        }
        // An ios folder the repository tracks keeps only its Pods.
        let commit = |list: &[&str]| git(Some(&origin), list).unwrap();
        std::fs::create_dir_all(origin.join("ios")).unwrap();
        std::fs::write(origin.join("ios/App.swift"), "x").unwrap();
        commit(&["add", "."]);
        commit(&["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "ios"]);
        let tracked_base = commit(&["rev-parse", "HEAD"]);
        sync_to(&tracked_base, None);
        write(&["ios/Old.swift", "ios/Pods/x"]);
        sync_to(&tracked_base, None);
        assert!(slot.join("ios/App.swift").exists() && slot.join("ios/Pods/x").exists());
        assert!(!slot.join("ios/Old.swift").exists());
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn ios_counts_as_tracked_from_the_base_or_from_the_patch() {
        let ios = "apps/mobile/ios";
        // A file in a nested folder of it; a sibling whose name only starts the same is not in it.
        assert!(ios_tracked(ios, "apps/mobile/ios/App/AppDelegate.swift", ""));
        assert!(!ios_tracked(ios, "apps/mobile/ios-old/x\napps/mobile/iosfile", ""));
        assert!(!ios_tracked(ios, "", ""));
        // The patch's paths, a rename's included, on a base without it.
        assert!(ios_tracked(ios, "", "3\t0\tapps/mobile/ios/Podfile\0"));
        assert!(ios_tracked(ios, "", "0\t0\t\0apps/mobile/old\0apps/mobile/ios/App/new.swift\0"));
        assert!(!ios_tracked(ios, "", "1\t1\tapps/mobile/package.json\0-\t-\tapps/mobile/ios.png\0"));
    }

    #[test]
    fn a_patch_that_adds_an_ios_folder_applies_again_on_the_next_sync() {
        let root = scratch("patch-ios");
        let (origin, base) = origin(&root);
        let (mirror, out) = (root.join("mirror"), root.join("out"));
        let slot = mirror.join("slots/0");
        std::fs::create_dir_all(&out).unwrap();
        let patch = b"diff --git a/ios/App.swift b/ios/App.swift\nnew file mode 100644\n--- /dev/null\n+++ b/ios/App.swift\n@@ -0,0 +1 @@\n+x\n";
        assert!(!sync(&text(&origin), &base, &[], None, &mirror, &slot, &out, None).unwrap());
        assert!(sync(&text(&origin), &base, patch, None, &mirror, &slot, &out, None).unwrap());
        // Counted tracked, the folder is cleaned, so the same new file applies again.
        assert!(sync(&text(&origin), &base, patch, None, &mirror, &slot, &out, None).unwrap());
        assert_eq!(std::fs::read_to_string(slot.join("ios/App.swift")).unwrap(), "x\n");
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn a_dot_git_changed_after_a_build_stops_the_next_sync() {
        let root = scratch("dotgit");
        let (origin, base) = origin(&root);
        let (mirror, out) = (root.join("mirror"), root.join("out"));
        let slot = mirror.join("slots/0");
        std::fs::create_dir_all(&out).unwrap();
        sync(&text(&origin), &base, &[], None, &mirror, &slot, &out, None).unwrap();
        // The build points the slot at a git folder of its own, whose config could run a filter.
        let elsewhere = root.join("other/worktrees/0");
        std::fs::create_dir_all(&elsewhere).unwrap();
        std::fs::write(slot.join(".git"), format!("gitdir: {}\n", elsewhere.display())).unwrap();
        let error = sync(&text(&origin), &base, &[], None, &mirror, &slot, &out, None).unwrap_err();
        assert!(error.message.contains(".git was changed"), "{error:?}");
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn slot_git_is_hardened_and_refuses_a_changed_dot_git() {
        // Git is told its folder and work tree, so it never reads the slot's .git after `linked` did.
        assert_eq!(
            hardened(Path::new("/m/worktrees/0"), Path::new("/m/slots/0"), &["checkout", "--force"]),
            ["-c", "core.fsmonitor=", "-c", "core.hooksPath=/dev/null", "--git-dir=/m/worktrees/0", "--work-tree=/m/slots/0", "checkout", "--force"]
        );
        let root = std::env::temp_dir().join(format!("mac-build-slot-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let (mirror, slot, elsewhere) = (root.join("mirror"), root.join("mirror/slots/0"), root.join("other/worktrees/0"));
        for folder in [mirror.join("worktrees/0"), slot.clone(), elsewhere.clone()] {
            std::fs::create_dir_all(folder).unwrap();
        }
        let dot_git = slot.join(".git");
        let with = |content: String| {
            std::fs::write(&dot_git, content).unwrap();
            linked(&mirror, &slot)
        };
        let real = mirror.join("worktrees/0").canonicalize().unwrap();
        assert_eq!(with(format!("gitdir: {}\n", mirror.join("worktrees/0").display())), Ok(real.clone()));
        assert_eq!(with("gitdir: ../../worktrees/0\n".into()), Ok(real));
        for content in [
            format!("gitdir: {}\n", elsewhere.display()),
            format!("gitdir: {}\n", mirror.join("worktrees").display()),
            format!("gitdir: {}\n", mirror.display()),
            format!("gitdir: {}\ngitdir: x\n", mirror.join("worktrees/0").display()),
            format!("gitdir:{}\n", mirror.join("worktrees/0").display()),
            String::new(),
        ] {
            assert!(with(content.clone()).is_err(), "{content}");
        }
        // A link to a good file, or a folder, is not the file git wrote.
        let good = root.join("good");
        std::fs::write(&good, format!("gitdir: {}\n", mirror.join("worktrees/0").display())).unwrap();
        std::fs::remove_file(&dot_git).unwrap();
        std::os::unix::fs::symlink(&good, &dot_git).unwrap();
        assert!(linked(&mirror, &slot).is_err());
        std::fs::remove_file(&dot_git).unwrap();
        std::fs::create_dir(&dot_git).unwrap();
        assert!(linked(&mirror, &slot).is_err());
        // A mirror with no worktrees folder and a .git that names nothing: no folder matches.
        let (bare, lone) = (root.join("bare"), root.join("bare/slots/0"));
        std::fs::create_dir_all(&lone).unwrap();
        std::fs::write(lone.join(".git"), "garbage\n").unwrap();
        assert!(linked(&bare, &lone).is_err());
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn reads_the_result_bundle() {
        let slot = Path::new("/m/slots/0");
        let build: Value = serde_json::json!({"errors": [{"issueType": "Swift Compiler Error", "message": "cannot find 'x' in scope",
            "sourceURL": "file:///m/slots/0/App/View.swift#EndingColumnNumber=9&EndingLineNumber=11&StartingColumnNumber=4&StartingLineNumber=11"}],
            "warnings": [{"issueType": "Warning", "message": "linker said so"}], "analyzerWarnings": []});
        assert_eq!(diagnostics(&build, slot), vec![
            BuildDiagnostic { file: "App/View.swift".into(), line: 12, column: 5, severity: "error".into(), message: "cannot find 'x' in scope".into() },
            BuildDiagnostic { file: "".into(), line: 0, column: 0, severity: "warning".into(), message: "linker said so".into() },
        ]);
        let tests: Value = serde_json::json!({"testNodes": [{"nodeType": "Test Plan", "name": "App", "children": [
            {"nodeType": "Unit test bundle", "name": "AppTests", "children": [{"nodeType": "Test Suite", "name": "MathTests", "children": [
                {"nodeType": "Test Case", "name": "testAdd()", "nodeIdentifier": "MathTests/testAdd()", "result": "Failed", "children": [
                    {"nodeType": "Failure Message", "name": "MathTests.swift:7: XCTAssertEqual failed: (\"1\") is not equal to (\"2\")"}]},
                {"nodeType": "Test Case", "name": "testOk()", "result": "Passed"}]}]},
            {"nodeType": "UI test bundle", "name": "AppUITests", "children": [
                {"nodeType": "Test Case", "name": "testTap()", "nodeIdentifier": "UITests/testTap()", "result": "Failed", "children": [
                    {"nodeType": "Failure Message", "name": "UITests.swift:3: No button"}]}]}]}]});
        let found = failing_tests(&tests, slot, "AppTests/MathTests.swift\nAppUITests/UITests.swift\n");
        assert_eq!(found, vec![
            BuildTest { name: "MathTests/testAdd()".into(), file: "AppTests/MathTests.swift".into(), line: 7, message: "XCTAssertEqual failed: (\"1\") is not equal to (\"2\")".into(), screenshot: None },
            BuildTest { name: "UITests/testTap()".into(), file: "AppUITests/UITests.swift".into(), line: 3, message: "No button".into(), screenshot: Some("UITests/testTap()".into()) },
        ]);
    }

    #[test]
    fn what_a_build_leaves_running_ends_with_it() {
        let folder = scratch("left-running");
        let late = folder.join("late");
        // The leftover closes its output, as one that outlives its build must: the build waits for the pipe.
        // Two seconds of slack: under a loaded test run the build's end can come a second late.
        let script = format!("(sleep 2; touch '{}') >/dev/null 2>&1 & echo started", late.display());
        let spec = LaunchSpec { executable: "/bin/sh".into(), arguments: vec!["-c".into(), script], environment: HashMap::new(), directory: text(&folder) };
        let lines = std::sync::Mutex::new(Vec::new());
        assert_eq!(execute("left-running", &spec, &|line| lines.lock().unwrap().push(line)).unwrap(), 0);
        assert_eq!(*lines.lock().unwrap(), ["started"]);
        std::thread::sleep(std::time::Duration::from_secs(4));
        assert!(!late.exists(), "what the build left running went on after it");
    }

    #[test]
    fn a_cancel_between_two_processes_starts_no_later_one() {
        let folder = scratch("cancel-idle");
        let ran = folder.join("ran");
        let spec = LaunchSpec { executable: "/usr/bin/touch".into(), arguments: vec![text(&ran)], environment: HashMap::new(), directory: text(&folder) };
        let cancel_it = || cancel(&IntentArgs { id: Some("cancel-idle".into()), ..Default::default() });
        assert_eq!(cancel_it().unwrap_err().message, "No such build is running.");
        {
            let _registered = register("cancel-idle");
            // No process runs: nothing is killed (a group of 0 would be the core's own), the id is marked.
            assert!(cancel_it().is_ok());
            assert_eq!(execute("cancel-idle", &spec, &|_| {}).unwrap_err().code, "cancelled");
            assert!(!ran.exists(), "a process started after the cancel");
        }
        // The run's end forgets the id and its mark.
        assert_eq!(cancel_it().unwrap_err().message, "No such build is running.");
        let _registered = register("cancel-idle");
        assert_eq!(execute("cancel-idle", &spec, &|_| {}).unwrap(), 0);
        assert!(ran.exists());
        drop(_registered);
        let _ = std::fs::remove_dir_all(folder);
    }
}
