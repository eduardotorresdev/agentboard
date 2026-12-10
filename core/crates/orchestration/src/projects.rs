//! Projects and worktrees made on the host, for a board that can't run git itself (the phone).
//! A port of `Git.createWorktree`, `Git.createRepository` and the clone in `ProjectTools.create`
//! (`Sources/AgentBoard`), with the checks a request from another device needs: everything it
//! names stays inside the projects folder, and clones come only from https or ssh.

use std::path::{Component, Path, PathBuf};
use std::collections::HashMap;
use std::io::Read;
use std::process::{Command, Stdio};
use std::sync::mpsc::{channel, Receiver};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// What a create made, or why it didn't.
pub type Created = Result<PathBuf, String>;

/// A folder name for a new project: one plain component, never one that climbs out.
pub fn check_name(name: &str) -> Result<(), String> {
    if name.trim().is_empty() {
        return Err("Give the project a name.".into());
    }
    if name == "." || name == ".." || name.contains('/') || name.contains('\\') || name.contains('\0') {
        return Err("A project name is one folder name: no “/”, and not “.” or “..”.".into());
    }
    if name.starts_with('-') || name.starts_with('.') || name.chars().any(char::is_control) || name.len() > 255 {
        return Err("A project name can't start with “-” or “.”, nor hold control characters.".into());
    }
    Ok(())
}

/// A repository URL to clone: `https://…`, `ssh://…` or the scp form (`git@host:owner/repo`).
/// Anything else (`file://`, `ext::`, a local path, an option) could run or read things on
/// the host.
pub fn check_clone_url(url: &str) -> Result<(), String> {
    let refused = || Err("Clone from an https or ssh URL (https://…, ssh://… or git@host:owner/repo).".to_string());
    if url.is_empty() || url.starts_with('-') || url.chars().any(|c| c.is_whitespace() || c.is_control()) || url.contains("::") {
        return refused();
    }
    let rest = if let Some(rest) = url.strip_prefix("https://").or_else(|| url.strip_prefix("ssh://")) {
        rest
    } else if let Some((user_host, path)) = url.split_once(':') {
        // scp form: user@host:path, with no "/" before the colon (else it's a local path).
        if user_host.contains('/') || !user_host.contains('@') || path.is_empty() || path.starts_with("//") {
            return refused();
        }
        user_host
    } else {
        return refused();
    };
    let host = rest.split(['/', ':']).next().unwrap_or("").rsplit('@').next().unwrap_or("");
    if host.is_empty() || host.starts_with('-') {
        return refused();
    }
    Ok(())
}

/// The repository's folder name a clone of `url` takes: its last component, less `.git`.
pub fn repository_name(url: &str) -> String {
    let last = url.trim_end_matches('/').rsplit(['/', ':']).next().unwrap_or("");
    last.strip_suffix(".git").unwrap_or(last).to_string()
}

/// `path`, made absolute against nothing and resolved through any symlinks that exist, only if
/// it lies inside `projects` (itself resolved).
pub fn inside(projects: &Path, path: &Path) -> Result<PathBuf, String> {
    let outside = || Err(format!("{} isn't inside the projects folder.", path.display()));
    if !path.is_absolute() || path.components().any(|part| matches!(part, Component::ParentDir | Component::CurDir)) {
        return outside();
    }
    let root = projects.canonicalize().map_err(|_| format!("The projects folder {} isn't there.", projects.display()))?;
    // The deepest part that exists is resolved; what doesn't exist yet can't be a link.
    let mut existing = path.to_path_buf();
    let mut missing = Vec::new();
    while !existing.exists() {
        let Some(name) = existing.file_name() else { return outside() };
        missing.push(name.to_owned());
        existing.pop();
    }
    let mut resolved = existing.canonicalize().map_err(|error| error.to_string())?;
    resolved.extend(missing.iter().rev());
    if resolved == root || !resolved.starts_with(&root) {
        return outside();
    }
    Ok(resolved)
}

/// Makes the project `name` in `projects`: a clone of `clone`, or a new repository on `main`
/// with an empty first commit. A folder it made is removed when making it fails, so a retry
/// finds the name free; one that was there is never touched. If only the first commit fails
/// (commit signing that can't run here, say), the repository stays and the error says so.
pub fn create_project(projects: &Path, name: Option<&str>, clone: Option<&str>) -> Created {
    create_project_with(projects, name, clone, &|_| {})
}

/// `create_project`, telling `progress` each of git's lines while it clones.
pub fn create_project_with(projects: &Path, name: Option<&str>, clone: Option<&str>, progress: &dyn Fn(&str)) -> Created {
    if let Some(url) = clone {
        check_clone_url(url)?;
    }
    let name = match (name.map(str::trim).filter(|name| !name.is_empty()), clone) {
        (Some(name), _) => name.to_string(),
        (None, Some(url)) => repository_name(url),
        (None, None) => return Err("Give a name, or a URL to clone.".into()),
    };
    check_name(&name)?;
    std::fs::create_dir_all(projects).map_err(|error| format!("Can't make the projects folder: {error}"))?;
    let destination = inside(projects, &projects.join(&name))?;
    if destination.exists() {
        return Err(format!("{} already exists.", destination.display()));
    }
    let undo = |error: String| {
        let _ = std::fs::remove_dir_all(&destination);
        Err(error)
    };
    if let Some(url) = clone {
        if let Err(error) = clone_repository(url, &destination, progress) {
            return undo(error);
        }
        return Ok(destination);
    }
    if let Err(error) = std::fs::create_dir(&destination).map_err(|error| error.to_string()).and_then(|()| git(Some(&destination), &["init", "-b", "main"])) {
        return undo(error);
    }
    if let Err(error) = git(Some(&destination), &["commit", "--allow-empty", "-m", "Initial commit"]) {
        return Err(format!("Created {}, but the first commit failed: {error} The repository was kept; fix the problem (often commit signing) and commit there.", destination.display()));
    }
    Ok(destination)
}

/// Where a new worktree for `branch` goes: `<repository>-worktrees/<branch>` beside the
/// repository, the branch's slashes turned into dashes.
pub fn worktree_location(repository: &Path, branch: &str) -> PathBuf {
    let name = repository.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    repository.with_file_name(format!("{name}-worktrees")).join(branch.replace('/', "-"))
}

/// What a worktree for a branch checks out: the local branch with exactly that name; else a
/// remote's (origin's when several have it), as a new local branch tracking it; else a new
/// branch from HEAD.
#[derive(Debug, PartialEq)]
pub enum Start {
    Existing,
    Remote(String),
    New,
}

pub fn start(repository: &Path, branch: &str) -> Start {
    if !refs(repository, &format!("refs/heads/{branch}")).is_empty() {
        return Start::Existing;
    }
    let mut remotes: Vec<String> = refs(repository, &format!("refs/remotes/*/{branch}")).into_iter().map(|name| name.trim_start_matches("refs/remotes/").to_string()).collect();
    remotes.sort();
    let origin = format!("origin/{branch}");
    match remotes.iter().find(|remote| **remote == origin).or(remotes.first()) {
        Some(remote) => Start::Remote(remote.clone()),
        None => Start::New,
    }
}

/// Adds a worktree on `branch` to the project at `repository` (inside `projects`). After a
/// failure it undoes only what it made: the branch only if it made it and nothing moved it
/// since, the worktree through a plain `git worktree remove`, the folder only if empty.
/// Never forces, prunes or deletes recursively; what it couldn't undo, the error names.
pub fn create_worktree(projects: &Path, repository: &Path, branch: &str) -> Created {
    let repository = inside(projects, repository)?;
    if !repository.join(".git").exists() {
        return Err(format!("{} isn't a project's repository.", repository.display()));
    }
    // `--branch` expands "@{-1}" to the last branch of whatever repository git runs in.
    if branch.is_empty() || branch.starts_with('-') || branch.contains("@{") || git(None, &["check-ref-format", "--branch", branch]).is_err() {
        return Err(format!("“{branch}” isn't a valid branch name."));
    }
    inside(projects, &worktree_location(&repository, branch))?;
    make_worktree(&repository, branch, None, false).map(|(path, _)| path)
}

/// `create_worktree` in any repository: a new branch starts from `base` (else HEAD), as origin
/// has it when `from_origin` (a clone that is fetched, never pulled). With the path comes a
/// warning when the worktree was made but a later step (a post-checkout hook) failed.
/// Why the app locks the worktrees it makes. The lock lives in git, so any core tells a
/// workspace from an agent's own worktree by it (`IntentWorktree::workspace`).
pub const LOCK_REASON: &str = "kept by the board; remove it from the sidebar";

pub fn make_worktree(repository: &Path, branch: &str, base: Option<&str>, from_origin: bool) -> Result<(PathBuf, Option<String>), String> {
    let repository = repository.to_path_buf();
    // One create at a time per repository, as `Git.creationLock` does.
    let lock = creation_lock(&repository);
    let _creating = lock.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let location = worktree_location(&repository, branch);
    if location.exists() {
        return Err(format!("{} already exists.", location.display()));
    }
    let parent = location.parent().map(Path::to_path_buf).unwrap_or_default();
    std::fs::create_dir_all(&parent).map_err(|error| error.to_string())?;
    let mut made_branch: Option<String> = None;
    let result = (|| {
        let make_branch = |commit: String, made: &mut Option<String>| -> Result<(), String> {
            // Compare-and-swap against "doesn't exist": a branch someone else made is never taken for ours.
            git(Some(&repository), &["update-ref", &format!("refs/heads/{branch}"), &commit, ""])?;
            *made = Some(commit);
            Ok(())
        };
        match start(&repository, branch) {
            Start::Existing => {}
            Start::Remote(remote) => {
                // Named in full so a tag with the branch's name can't be picked instead.
                let commit = git(Some(&repository), &["rev-parse", "--verify", &format!("refs/remotes/{remote}^{{commit}}")])?;
                make_branch(commit, &mut made_branch)?;
                let _ = git(Some(&repository), &["branch", &format!("--set-upstream-to={remote}"), branch]);
            }
            Start::New => {
                let at = |reference: String| git(Some(&repository), &["rev-parse", "--verify", "--quiet", &format!("{reference}^{{commit}}")]).ok();
                let head = if from_origin {
                    base.and_then(|base| at(format!("refs/remotes/origin/{base}")))
                        .or_else(|| at("refs/remotes/origin/HEAD".into()))
                        .ok_or_else(|| crate::l10n::l("origin has no branch to start %@ from. Push one, then try again.", &[&branch]))?
                } else {
                    base.and_then(|base| at(format!("refs/heads/{base}")))
                        .or_else(|| at("HEAD".into()))
                        .ok_or_else(|| crate::l10n::l("The repository has no commits yet. Make a first commit, then add worktrees.", &[]))?
                };
                make_branch(head, &mut made_branch)?;
            }
        }
        // Locked as Swift does (`Git.lockReason`): a prune where the folder can't be seen keeps it.
        git(Some(&repository), &["worktree", "add", "--lock", "--reason", LOCK_REASON, "--", &location.to_string_lossy(), branch])
    })();
    // A worktree in place when a later step failed (a post-checkout hook) is usable: kept, as Swift does.
    let error = match result {
        Ok(_) => return Ok((location, None)),
        Err(error) if location.join(".git").exists() => return Ok((location, Some(error))),
        Err(error) => error,
    };
    let mut left = Vec::new();
    // rmdir only removes an empty folder: anyone's files in it stay.
    if location.exists() && std::fs::remove_dir(&location).is_err() {
        left.push(location.display().to_string());
    }
    // Empty, whether this call made it or a failed one before did: nothing is lost with it.
    let _ = std::fs::remove_dir(&parent);
    if let Some(commit) = made_branch {
        if git(Some(&repository), &["update-ref", "-d", &format!("refs/heads/{branch}"), &commit]).is_err() && !refs(&repository, &format!("refs/heads/{branch}")).is_empty() {
            left.push(crate::l10n::l("the branch %@", &[&branch]));
        }
    }
    if left.is_empty() {
        Err(error)
    } else {
        Err(format!("{error}\n{}", crate::l10n::l("Left in place: %@.", &[&left.join(", ")])))
    }
}

fn creation_lock(repository: &Path) -> Arc<Mutex<()>> {
    static LOCKS: Mutex<Option<HashMap<PathBuf, Arc<Mutex<()>>>>> = Mutex::new(None);
    let key = std::fs::canonicalize(repository).unwrap_or_else(|_| repository.to_path_buf());
    LOCKS.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).get_or_insert_with(HashMap::new).entry(key).or_default().clone()
}

pub(crate) fn refs(repository: &Path, pattern: &str) -> Vec<String> {
    git(Some(repository), &["for-each-ref", "--format=%(refname)", pattern]).map(|out| out.lines().map(str::to_string).collect()).unwrap_or_default()
}

/// Runs git (in `directory` when given): its output, trimmed, or what it wrote to stderr (all
/// of it, as `Git.run` keeps). Stops git after `GIT_TIMEOUT`.
pub(crate) fn git(directory: Option<&Path>, arguments: &[&str]) -> Result<String, String> {
    let directory = directory.map(|directory| directory.to_string_lossy().into_owned());
    let mut all: Vec<&str> = Vec::new();
    if let Some(directory) = &directory {
        all.extend(["-C", directory]);
    }
    all.extend(arguments);
    let (ok, output, errors) = run_git(&all, GIT_TIMEOUT, |_| {})?;
    if ok { Ok(output.trim().to_string()) } else { Err(failure_message(&errors, &all)) }
}

thread_local! {
    /// The prefix git runs behind on this thread (see `in_namespace`).
    static NAMESPACE_PREFIX: std::cell::RefCell<Option<Vec<String>>> = const { std::cell::RefCell::new(None) };
}

/// While it lives, every git this thread runs through this module (`git`, `clone_repository`,
/// `git_command`) goes behind `prefix` (a project network's `Namespace::prefix()`: it ends in
/// `--`, git follows), so it runs inside the project's network. It nests and restores what
/// was there. Not `Send`: it belongs to the thread that made it.
pub(crate) struct NamespaceScope {
    previous: Option<Vec<String>>,
    _on_this_thread: std::marker::PhantomData<*const ()>,
}

/// Runs this thread's git behind `prefix` until the returned scope drops.
pub(crate) fn in_namespace(prefix: Vec<String>) -> NamespaceScope {
    let previous = NAMESPACE_PREFIX.with(|slot| slot.replace(Some(prefix)));
    NamespaceScope { previous, _on_this_thread: std::marker::PhantomData }
}

impl Drop for NamespaceScope {
    fn drop(&mut self) {
        NAMESPACE_PREFIX.with(|slot| *slot.borrow_mut() = self.previous.take());
    }
}

/// A `git` command, behind the thread's namespace prefix when `in_namespace` is active.
pub(crate) fn git_command() -> Command {
    NAMESPACE_PREFIX.with(|slot| match slot.borrow().as_deref() {
        Some([program, rest @ ..]) => {
            let mut command = Command::new(program);
            command.args(rest).arg("git");
            command
        }
        _ => Command::new("git"),
    })
}

/// As `Git.run`'s `timeout` default.
const GIT_TIMEOUT: Duration = Duration::from_secs(600);

/// `path` with the usual tool folders appended, never in front, as `Git.searchPath` does: a
/// core started outside a shell gets only /usr/bin:/bin, and hooks that call git-lfs would fail.
pub(crate) fn search_path(path: Option<&str>) -> String {
    let path = path.filter(|path| !path.is_empty()).unwrap_or("/usr/bin:/bin:/usr/sbin:/sbin");
    let mut folders: Vec<&str> = path.split(':').filter(|folder| !folder.is_empty()).collect();
    for extra in ["/opt/homebrew/bin", "/usr/local/bin"] {
        if !folders.contains(&extra) {
            folders.push(extra);
        }
    }
    folders.join(":")
}

/// What `Git.run` throws: git's whole stderr, trimmed, else "git <arguments> failed.".
fn failure_message(errors: &str, arguments: &[&str]) -> String {
    let message = errors.trim();
    if message.is_empty() { format!("git {} failed.", arguments.join(" ")) } else { message.to_string() }
}

/// What a failed `git clone` says, as `LineBuffer.lastError` does: the last "fatal:" or
/// "error:" line less its "fatal: ", else "git clone failed.".
fn clone_failure(lines: &[String]) -> String {
    lines.iter().rev().find(|line| line.starts_with("fatal:") || line.starts_with("error:")).map(|line| line.replace("fatal: ", "")).unwrap_or_else(|| "git clone failed.".into())
}

/// Runs git with `arguments` (holding any `-C`), reading its output and errors at the same
/// time so a hook that writes a lot to either can't block it. `on_line` gets each stderr line
/// as it comes (git rewrites progress with carriage returns). Stops git after `timeout`.
/// Returns whether it succeeded, its stdout and its stderr.
fn run_git(arguments: &[&str], timeout: Duration, mut on_line: impl FnMut(&str)) -> Result<(bool, String, String), String> {
    let path = std::env::var("PATH").ok();
    let mut child = git_command()
        .args(arguments)
        .env("PATH", search_path(path.as_deref()))
        // Never asks for a password on a terminal nobody sees: a clone that needs one fails.
        .env("GIT_TERMINAL_PROMPT", "0")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|error| format!("git didn't run: {error}"))?;
    let (sender, receiver) = channel::<(bool, Vec<u8>)>();
    let pipes: [(bool, Option<Box<dyn Read + Send>>); 2] = [
        (false, child.stdout.take().map(|pipe| Box::new(pipe) as Box<dyn Read + Send>)),
        (true, child.stderr.take().map(|pipe| Box::new(pipe) as Box<dyn Read + Send>)),
    ];
    let mut open = 0;
    for (is_errors, pipe) in pipes {
        let Some(mut pipe) = pipe else { continue };
        open += 1;
        let sender = sender.clone();
        std::thread::spawn(move || {
            let mut chunk = [0u8; 8192];
            while let Ok(count @ 1..) = pipe.read(&mut chunk) {
                if sender.send((is_errors, chunk[..count].to_vec())).is_err() {
                    return;
                }
            }
            // An empty piece says this pipe is done.
            let _ = sender.send((is_errors, Vec::new()));
        });
    }
    drop(sender);
    let (mut output, mut errors) = (Vec::new(), Vec::new());
    let mut take = |(is_errors, chunk): (bool, Vec<u8>)| {
        if chunk.is_empty() {
            open -= 1;
        } else if is_errors {
            for line in String::from_utf8_lossy(&chunk).split(['\r', '\n']).map(str::trim).filter(|line| !line.is_empty()) {
                on_line(line);
            }
            errors.extend(chunk);
        } else {
            output.extend(chunk);
        }
        open
    };
    let deadline = Instant::now() + timeout;
    let status = loop {
        while let Ok(message) = receiver.try_recv() {
            take(message);
        }
        if let Some(status) = child.try_wait().map_err(|error| error.to_string())? {
            break status;
        }
        if Instant::now() > deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Err(crate::l10n::l("git took too long and was stopped.", &[]));
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    // A hook's leftover child may keep a pipe open; don't wait on it forever.
    let give_up = Instant::now() + Duration::from_secs(10);
    while take_open(&mut take, &receiver, give_up) {}
    Ok((status.success(), String::from_utf8_lossy(&output).into_owned(), String::from_utf8_lossy(&errors).into_owned()))
}

/// Takes one more piece within the wait; false when every pipe is done or the wait is over.
fn take_open(take: &mut impl FnMut((bool, Vec<u8>)) -> usize, receiver: &Receiver<(bool, Vec<u8>)>, give_up: Instant) -> bool {
    match receiver.recv_timeout(give_up.saturating_duration_since(Instant::now())) {
        Ok(message) => take(message) > 0,
        Err(_) => false,
    }
}

/// Clones `url` into `destination`, telling `progress` each of git's progress lines, as `Git.clone` does.
/// The clone is made in a sibling `<destination>.partial-<random>` folder and renamed into place
/// only when git succeeds, so a failed or interrupted clone never leaves a folder behind that the
/// next attempt trips over.
pub(crate) fn clone_repository(url: &str, destination: &Path, progress: &dyn Fn(&str)) -> Result<(), String> {
    let name = destination.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    let partial = destination.with_file_name(format!("{name}.partial-{}", &runtime::Uuid::new().to_string()[..8]));
    let mut lines = Vec::new();
    let cloned = run_git(&["clone", "--progress", "--", url, &partial.to_string_lossy()], GIT_TIMEOUT, |line| {
        lines.push(line.to_string());
        progress(line);
    });
    let result = match cloned {
        Ok((true, _, _)) => std::fs::rename(&partial, destination).map_err(|error| format!("Couldn't move the clone to {}: {error}", destination.display())),
        Ok(_) => Err(clone_failure(&lines)),
        Err(error) => Err(error),
    };
    if result.is_err() {
        let _ = std::fs::remove_dir_all(&partial);
    }
    result
}

/// Whether `folder` is what a failed clone leaves, and so can be cloned into again: empty, or
/// holding only a `.git` that has no commit to stand on.
pub(crate) fn is_failed_clone(folder: &Path) -> bool {
    let Ok(entries) = std::fs::read_dir(folder) else { return false };
    let names: Vec<_> = entries.flatten().map(|entry| entry.file_name()).collect();
    match names.as_slice() {
        [] => true,
        [only] if only == ".git" => git(Some(folder), &["rev-parse", "--verify", "--quiet", "HEAD^{commit}"]).is_err(),
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn path_gets_the_tool_folders_last_and_once() {
        assert_eq!(search_path(Some("/usr/bin:/bin")), "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");
        assert_eq!(search_path(Some("/usr/local/bin:/usr/bin")), "/usr/local/bin:/usr/bin:/opt/homebrew/bin");
        assert_eq!(search_path(None), "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin");
        assert_eq!(search_path(Some("")), search_path(None));
    }

    #[test]
    fn git_runs_behind_the_namespace_prefix_only_while_the_scope_lives() {
        let program = |command: &Command| command.get_program().to_string_lossy().into_owned();
        let arguments = |command: &Command| command.get_args().map(|argument| argument.to_string_lossy().into_owned()).collect::<Vec<_>>();
        assert_eq!(program(&git_command()), "git");
        {
            let _outer = in_namespace(vec!["nsenter".into(), "-t".into(), "7".into(), "--".into()]);
            let command = git_command();
            assert_eq!(program(&command), "nsenter");
            assert_eq!(arguments(&command), ["-t", "7", "--", "git"]);
            {
                let _inner = in_namespace(vec!["env".into()]);
                assert_eq!(program(&git_command()), "env");
            }
            assert_eq!(program(&git_command()), "nsenter");
        }
        assert_eq!(program(&git_command()), "git");
        // Other threads are never behind it.
        let _scope = in_namespace(vec!["env".into()]);
        assert_eq!(std::thread::spawn(move || git_command().get_program().to_string_lossy().into_owned()).join().unwrap(), "git");
    }

    #[test]
    fn a_prefix_that_runs_the_program_still_gets_git_run() {
        // `env` stands in for nsenter: it runs what follows.
        let _scope = in_namespace(vec!["env".into(), "FROM_SCOPE=1".into()]);
        assert!(git(None, &["--version"]).unwrap().starts_with("git version"));
    }

    #[test]
    fn failures_keep_all_of_stderr_or_name_the_command() {
        assert_eq!(failure_message("  warning: x\nfatal: y\n", &["status"]), "warning: x\nfatal: y");
        assert_eq!(failure_message(" \n", &["-C", "/r", "gc"]), "git -C /r gc failed.");
    }

    #[test]
    fn clone_failures_keep_the_last_fatal_or_error_line() {
        let lines = |text: &[&str]| text.iter().map(|line| line.to_string()).collect::<Vec<_>>();
        assert_eq!(clone_failure(&lines(&["Cloning into 'x'...", "fatal: repository 'u' not found"])), "repository 'u' not found");
        assert_eq!(clone_failure(&lines(&["error: first", "error: second", "hint: h"])), "error: second");
        assert_eq!(clone_failure(&lines(&["Receiving objects: 5%"])), "git clone failed.");
    }
}
