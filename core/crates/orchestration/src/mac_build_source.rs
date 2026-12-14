//! The source part of a Mac build request, built by the host core from the caller's worktree so
//! the agent can't lie about it (docs/mac-build.md, "What the host core puts in a source request").

use std::path::Path;
use std::process::Command;

use sha2::{Digest, Sha256};

/// Above this the patch doesn't travel; the call fails.
pub(crate) const PATCH_CAP: usize = 50 * 1024 * 1024;

#[derive(Debug)]
pub(crate) struct Source {
    pub remote: String,
    pub base: String,
    pub patch: String,
    pub state: String,
}

fn git(worktree: &Path, arguments: &[&str], index: Option<&Path>) -> Result<Vec<u8>, String> {
    let mut command = Command::new("git");
    command.arg("-C").arg(worktree).args(arguments);
    if let Some(index) = index {
        command.env("GIT_INDEX_FILE", index);
    }
    let output = command.output().map_err(|error| format!("git: {error}"))?;
    if !output.status.success() {
        return Err(String::from_utf8_lossy(&output.stderr).trim().to_string());
    }
    Ok(output.stdout)
}

fn line(worktree: &Path, arguments: &[&str]) -> Option<String> {
    git(worktree, arguments, None).ok().map(|out| String::from_utf8_lossy(&out).trim().to_string()).filter(|out| !out.is_empty())
}

pub(crate) fn source(worktree: &Path) -> Result<Source, String> {
    source_capped(worktree, PATCH_CAP)
}

/// With no upstream: the newest ancestor of `HEAD` that a branch of origin contains, `HEAD`
/// itself when pushed, so a branch never pushed builds from where it left origin.
fn pushed(worktree: &Path) -> Option<String> {
    let walk = git(worktree, &["rev-list", "--boundary", "HEAD", "--not", "--remotes=origin"], None).ok()?;
    let walk = String::from_utf8_lossy(&walk);
    if walk.trim().is_empty() {
        return line(worktree, &["rev-parse", "HEAD"]);
    }
    // The boundary (`-<sha>`) is where the unpushed commits leave origin; none means nothing of HEAD is on it.
    let edges: Vec<&str> = walk.lines().filter_map(|commit| commit.strip_prefix('-')).collect();
    if edges.is_empty() {
        return None;
    }
    line(worktree, &[&["rev-list", "-n1", "--no-walk"], edges.as_slice()].concat())
}

fn source_capped(worktree: &Path, cap: usize) -> Result<Source, String> {
    let remote = line(worktree, &["remote", "get-url", "origin"]).ok_or("The worktree has no origin remote.")?;
    let base = line(worktree, &["merge-base", "HEAD", "@{upstream}"]).or_else(|| pushed(worktree)).ok_or("Push the branch first.")?;
    // Untracked files join the diff through `add -N` on a copy of the index; the real one is never touched.
    let real_index = line(worktree, &["rev-parse", "--path-format=absolute", "--git-path", "index"]).ok_or("Not a git worktree.")?;
    let temp = std::env::temp_dir().join(format!("mac-build-index-{}-{:?}", std::process::id(), std::thread::current().id()));
    let _ = std::fs::remove_file(&temp);
    if Path::new(&real_index).exists() {
        std::fs::copy(&real_index, &temp).map_err(|error| format!("Couldn't copy the index: {error}"))?;
        // The copy keeps the index's mtime: git trusts a file's stat only when it is older than
        // the index, so a newer copy would hide an edit of the same size made in that second.
        if let Ok(modified) = std::fs::metadata(&real_index).and_then(|meta| meta.modified()) {
            let _ = std::fs::File::options().write(true).open(&temp).and_then(|file| file.set_modified(modified));
        }
    }
    let patch = git(worktree, &["add", "-N", "--", ".", ":!.build-mac"], Some(&temp)).and_then(|_| git(worktree, &["diff", "--binary", &base, "--", ".", ":!.build-mac"], Some(&temp)));
    let _ = std::fs::remove_file(&temp);
    let patch = patch?;
    if patch.len() > cap {
        return Err(format!("The uncommitted changes are {} MB; the limit is {} MB. Commit and push them first.", patch.len() / (1024 * 1024), cap / (1024 * 1024)));
    }
    let patch = String::from_utf8(patch).map_err(|_| "The diff isn't text.".to_string())?;
    let state = format!("{:x}", Sha256::new().chain_update(&base).chain_update(&patch).finalize());
    Ok(Source { remote, base, patch, state })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    /// Git with none of the machine's own config that could change a test (signing, hooks).
    fn run(directory: &Path, arguments: &[&str]) {
        run_at(directory, arguments, "2026-01-01T00:00:00Z");
    }

    /// `run` with the commits it makes dated `date`.
    fn run_at(directory: &Path, arguments: &[&str], date: &str) {
        let status = Command::new("git").arg("-C").arg(directory).args(["-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"]).args(arguments).env("GIT_AUTHOR_NAME", "t").env("GIT_AUTHOR_EMAIL", "t@t").env("GIT_COMMITTER_NAME", "t").env("GIT_COMMITTER_EMAIL", "t@t").env("GIT_AUTHOR_DATE", date).env("GIT_COMMITTER_DATE", date).output().unwrap();
        assert!(status.status.success(), "{arguments:?}: {}", String::from_utf8_lossy(&status.stderr));
    }

    /// A bare origin and a clone with one pushed commit on `main`.
    fn repo(name: &str) -> (PathBuf, PathBuf) {
        let root = std::env::temp_dir().join(format!("mac_build_source-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let (origin, work) = (root.join("origin.git"), root.join("work"));
        std::fs::create_dir_all(&work).unwrap();
        run(&root, &["init", "--bare", "-b", "main", origin.to_str().unwrap()]);
        run(&work, &["init", "-b", "main"]);
        run(&work, &["remote", "add", "origin", origin.to_str().unwrap()]);
        std::fs::write(work.join("a.txt"), "one\n").unwrap();
        run(&work, &["add", "."]);
        run(&work, &["commit", "-m", "one"]);
        run(&work, &["push", "-u", "origin", "main"]);
        (root, work)
    }

    #[test]
    fn mac_build_source_pushed_branch_with_changes() {
        let (root, work) = repo("pushed");
        let head = line(&work, &["rev-parse", "HEAD"]).unwrap();
        let clean = source(&work).unwrap();
        assert_eq!(clean.base, head);
        assert!(clean.patch.is_empty());
        assert!(clean.remote.ends_with("origin.git"));

        std::fs::write(work.join("a.txt"), "two\n").unwrap();
        std::fs::write(work.join("new.txt"), "fresh\n").unwrap();
        std::fs::create_dir_all(work.join(".build-mac/s1")).unwrap();
        std::fs::write(work.join(".build-mac/s1/App.ipa"), "fetched").unwrap();
        let index_before = std::fs::read(work.join(".git/index")).unwrap();
        let changed = source(&work).unwrap();
        assert!(changed.patch.contains("+two") && changed.patch.contains("new.txt") && changed.patch.contains("+fresh"));
        assert!(!changed.patch.contains(".build-mac"), "artifacts fetched from the Mac never travel back");
        assert_ne!(changed.state, clean.state);
        assert_eq!(std::fs::read(work.join(".git/index")).unwrap(), index_before, "the real index is untouched");
        assert_eq!(line(&work, &["status", "--porcelain"]).unwrap(), "M a.txt\n?? .build-mac/\n?? new.txt".to_string());
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn mac_build_source_unpushed_branch_builds_from_where_it_left_origin() {
        let (root, work) = repo("unpushed");
        let pushed = line(&work, &["rev-parse", "HEAD"]).unwrap();
        run(&work, &["checkout", "-b", "local", "--no-track"]);
        assert_eq!(source(&work).unwrap().base, pushed);
        std::fs::write(work.join("a.txt"), "local\n").unwrap();
        run(&work, &["commit", "-am", "local"]);
        run(&work, &["commit", "--allow-empty", "-m", "again"]);
        let unpushed = source(&work).unwrap();
        assert_eq!(unpushed.base, pushed);
        assert!(unpushed.patch.contains("+local"), "the local commits travel in the patch: {}", unpushed.patch);
        // A newer origin/main merged in: two boundaries, the newest is the base.
        let other = root.join("other");
        run(&root, &["clone", "-b", "main", root.join("origin.git").to_str().unwrap(), other.to_str().unwrap()]);
        std::fs::write(other.join("b.txt"), "newer\n").unwrap();
        run(&other, &["add", "."]);
        run_at(&other, &["commit", "-m", "newer"], "2026-03-01T00:00:00Z");
        run(&other, &["push", "origin", "main"]);
        let newer = line(&other, &["rev-parse", "HEAD"]).unwrap();
        run(&work, &["fetch", "origin"]);
        run_at(&work, &["merge", "--no-edit", "origin/main"], "2026-02-01T00:00:00Z");
        assert_eq!(source(&work).unwrap().base, newer);
        // Nothing of HEAD on origin: nothing to build from.
        run(&work, &["checkout", "--orphan", "alone"]);
        run(&work, &["commit", "-m", "alone"]);
        assert_eq!(source(&work).unwrap_err(), "Push the branch first.");
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn mac_build_source_cap() {
        let (root, work) = repo("cap");
        std::fs::write(work.join("big.txt"), "x".repeat(4096)).unwrap();
        assert!(source_capped(&work, 1024).unwrap_err().contains("limit"));
        let _ = std::fs::remove_dir_all(root);
    }
}
