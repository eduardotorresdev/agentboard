//! Pushes `worktrees` and `git` when a listed project's clones change, as
//! `Orchestrator+Watching.swift` does: once a second it compares the modification times of the
//! git files that move with a worktree, branch or commit, and lists or checks again only then.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime};

use runtime::CoreHandle;

use crate::board_protocol::{BoardEvent, IntentArgs, IntentResult, IntentWorktree};
use crate::orchestrator::Orchestrator;

#[derive(Default)]
struct Watching {
    /// The listed projects' arguments, by project and origin.
    projects: HashMap<String, IntentArgs>,
    lists: HashMap<String, Vec<IntentWorktree>>,
    statuses: HashMap<String, IntentResult>,
    stamps: HashMap<String, Vec<Option<SystemTime>>>,
    ticks: u64,
}

fn state() -> &'static Mutex<Watching> {
    static STATE: OnceLock<Mutex<Watching>> = OnceLock::new();
    STATE.get_or_init(Default::default)
}

fn key(args: &IntentArgs) -> Option<String> {
    Some(format!("{}\n{}", args.project.as_deref()?, args.origin.as_deref().unwrap_or("")))
}

/// A board listed `args.project`'s worktrees: from now on they are watched (the timer starts on the main loop).
pub(crate) fn watch(args: &IntentArgs, listed: &[IntentWorktree], handle: &CoreHandle<Orchestrator>) {
    let Some(key) = key(args) else { return };
    let mut watching = state().lock().unwrap();
    watching.projects.insert(key.clone(), args.clone());
    watching.lists.insert(key, listed.to_vec());
    handle.post(|orchestrator: &mut Orchestrator, server| orchestrator.turn(server).look_at_worktrees());
}

impl crate::orchestrator::Turn<'_> {
    /// Starts the once-a-second look at the watched projects, if it isn't running. It lives on the
    /// main loop, so it ends with the core; with no board open a look is skipped, and the next
    /// waits for the last (git can take longer than a second).
    pub(crate) fn look_at_worktrees(&mut self) {
        if std::mem::replace(&mut self.worktree_timer, true) {
            return;
        }
        self.tick_worktrees();
    }

    fn tick_worktrees(&mut self) {
        let (handle, data_folder) = (self.handle.clone(), self.data_folder.clone());
        let next = handle.clone();
        let again = move || next.post_after(Duration::from_secs(1), |orchestrator: &mut Orchestrator, server| orchestrator.turn(server).tick_worktrees());
        if self.boards.is_empty() {
            return again();
        }
        let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
        std::thread::spawn(move || {
            let events = look(&home, &data_folder);
            handle.post(move |orchestrator: &mut Orchestrator, server| {
                let turn = orchestrator.turn(server);
                events.iter().for_each(|event| turn.broadcast(event, None));
            });
            again();
        });
    }
}

/// An event the core pushed on its own (after `worktree.create`, `git.pull`): not pushed again.
pub(crate) fn heard(event: &BoardEvent, args: &IntentArgs) {
    let mut watching = state().lock().unwrap();
    match event {
        BoardEvent::Worktrees { worktrees, .. } => {
            if let Some(key) = key(args) {
                watching.lists.insert(key, worktrees.clone());
            }
        }
        BoardEvent::Git { worktree, status } => {
            watching.statuses.insert(worktree.clone(), status.clone());
        }
        _ => {}
    }
}

fn modified(path: PathBuf) -> Option<SystemTime> {
    path.metadata().and_then(|metadata| metadata.modified()).ok()
}

/// What moves when a worktree is added or removed, or the main branch changes.
fn repository_stamp(repository: &Path) -> Vec<Option<SystemTime>> {
    [".git/worktrees", "worktrees", ".git/HEAD", "HEAD"].iter().map(|name| modified(repository.join(name))).collect()
}

/// What moves when a worktree's branch, commits, index or remote refs change.
fn worktree_stamp(worktree: &Path) -> Vec<Option<SystemTime>> {
    let dot = worktree.join(".git");
    let git = std::fs::read_to_string(&dot)
        .ok()
        .and_then(|text| text.strip_prefix("gitdir:").map(|path| worktree.join(path.trim())))
        .unwrap_or(dot);
    let common = std::fs::read_to_string(git.join("commondir")).ok().map_or(git.clone(), |path| git.join(path.trim()));
    let mut stamp: Vec<_> = ["HEAD", "index", "logs/HEAD"].iter().map(|name| modified(git.join(name))).collect();
    stamp.extend(["packed-refs", "FETCH_HEAD", "refs/heads", "refs/remotes"].iter().map(|name| modified(common.join(name))));
    stamp
}

fn look(home: &Path, data_folder: &Path) -> Vec<BoardEvent> {
    let (projects, lists, ticks) = {
        let mut watching = state().lock().unwrap();
        watching.ticks += 1;
        (watching.projects.clone(), watching.lists.clone(), watching.ticks)
    };
    let mut events = Vec::new();
    for (key, args) in projects {
        let Some(project) = args.project.clone() else { continue };
        let mut list = lists.get(&key).cloned().unwrap_or_default();
        // The clone on this machine, not the project's path as the board (maybe another machine) names it.
        let Ok(Some(repository)) = crate::intents::repository(&args, home, false) else { continue };
        let stamp = repository_stamp(&repository);
        // Keyed apart from the worktrees' stamps: the clone is also its main worktree, and one
        // stamp would overwrite the other on every look.
        let moved = state().lock().unwrap().stamps.insert(format!("repository\n{}", repository.to_string_lossy()), stamp.clone()).as_ref() != Some(&stamp);
        if moved {
            if let Some(listed) = crate::intents::perform("worktree.list", &args, home, data_folder).ok().and_then(|result| result.worktrees) {
                if lists.get(&key) != Some(&listed) {
                    state().lock().unwrap().lists.insert(key.clone(), listed.clone());
                    events.push(BoardEvent::Worktrees { project: project.clone(), worktrees: listed.clone() });
                }
                list = listed;
            }
        }
        for worktree in list {
            let stamp = worktree_stamp(Path::new(&worktree.path));
            let before = state().lock().unwrap().stamps.insert(worktree.path.clone(), stamp.clone());
            // shortcut: unstaged edits touch no git file, so they are only caught every 10th second; watch the files (FSEvents) if that lag matters.
            if before.as_ref() == Some(&stamp) && ticks % 10 != 0 {
                continue;
            }
            let status = crate::intents::status(Path::new(&worktree.path));
            let known = state().lock().unwrap().statuses.insert(worktree.path.clone(), status.clone());
            // The first look only learns the status.
            if known.is_some_and(|known| known != status) {
                events.push(BoardEvent::Git { worktree: worktree.path, status });
            }
        }
    }
    events
}

#[cfg(test)]
mod tests {
    use super::*;

    fn git(folder: &Path, args: &[&str]) {
        let done = std::process::Command::new("git").current_dir(folder).args(["-c", "user.name=t", "-c", "user.email=t@t"]).args(args).output().unwrap();
        assert!(done.status.success(), "{}", String::from_utf8_lossy(&done.stderr));
    }

    #[test]
    fn watches_the_hosts_clone_and_lists_on_the_first_look() {
        let nanos = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).unwrap().as_nanos();
        let root = std::env::temp_dir().join(format!("watch-{}-{nanos}", std::process::id()));
        let (origin, home) = (root.join("origin"), root.join("home"));
        std::fs::create_dir_all(&origin).unwrap();
        git(&origin, &["init", "-q", "-b", "main"]);
        git(&origin, &["commit", "-q", "--allow-empty", "-m", "first"]);
        let usual = home.join("agentboard/projects/shop");
        std::fs::create_dir_all(usual.parent().unwrap()).unwrap();
        git(&root, &["clone", "-q", "--", origin.to_str().unwrap(), usual.to_str().unwrap()]);
        // The board names the project by the Mac's path, which does not exist here.
        let args = IntentArgs { project: Some(format!("/Users/nobody-{nanos}/shop")), origin: Some(origin.to_string_lossy().into_owned()), ..Default::default() };
        state().lock().unwrap().projects.insert(key(&args).unwrap(), args);
        let data = root.join("data");
        let worktrees = |events: &[BoardEvent]| events.iter().filter(|event| matches!(event, BoardEvent::Worktrees { .. })).count();
        assert_eq!(worktrees(&look(&home, &data)), 1, "the first look lists");
        assert_eq!(worktrees(&look(&home, &data)), 0, "nothing moved");
        std::fs::remove_dir_all(&root).ok();
    }
}
