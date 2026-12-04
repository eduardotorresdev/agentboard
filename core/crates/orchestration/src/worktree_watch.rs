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

/// A board listed `args.project`'s worktrees: from now on they are watched.
pub(crate) fn watch(args: &IntentArgs, listed: &[IntentWorktree], handle: &CoreHandle<Orchestrator>, home: &Path, data_folder: &Path) {
    let Some(key) = key(args) else { return };
    let mut watching = state().lock().unwrap();
    watching.projects.insert(key.clone(), args.clone());
    watching.lists.insert(key, listed.to_vec());
    static STARTED: OnceLock<()> = OnceLock::new();
    let (handle, home, data_folder) = (handle.clone(), home.to_path_buf(), data_folder.to_path_buf());
    STARTED.get_or_init(|| {
        std::thread::spawn(move || loop {
            std::thread::sleep(Duration::from_secs(1));
            for event in look(&home, &data_folder) {

                handle.post(move |orchestrator: &mut Orchestrator, server| orchestrator.turn(server).broadcast(&event, None));
            }
        });
    });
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
        let stamp = repository_stamp(Path::new(&project));
        let moved = state().lock().unwrap().stamps.insert(key.clone(), stamp.clone()).is_some_and(|before| before != stamp);
        if moved {
            if let Some(listed) = crate::intents::perform("worktree.list", &args, home, data_folder).ok().and_then(|result| result.worktrees) {
                if listed != list {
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
