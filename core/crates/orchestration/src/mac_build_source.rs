//! The source part of a Mac build request, built by the host core from the caller's worktree so
//! the agent can't lie about it (docs/mac-build.md, "What the host core puts in a source request").

use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use sha2::{Digest, Sha256};

/// Above this the changes don't travel; the call fails.
pub(crate) const PACK_CAP: u64 = 1024 * 1024 * 1024;

/// Above this the changes travel as a git pack the board reads in pieces: one message carrying
/// them would pass the sockets' limits and drop the connection.
const INLINE_CAP: usize = 16 * 1024 * 1024;

/// What `patch` says when the changes are in a pack. A board or core that predates packs hands
/// this to `git apply`, which refuses it, rather than building without the changes.
const IN_PACK: &str = "The changes are in a pack; update the app on the Mac.\n";

/// The Mac core's error when a pack builds on objects its mirror lost; the relay answers it by
/// sending everything once.
pub(crate) const STALE: &str = "The Mac no longer has the last build's files.";

/// The last commit this worktree built from on the Mac: the next pack leaves out what it holds.
/// Under `refs/worktree/`, so each worktree has its own.
const SENT: &str = "refs/worktree/mac-build";

#[derive(Debug)]
pub(crate) struct Source {
    pub remote: String,
    pub base: String,
    pub patch: String,
    /// sha256 of base + patch, or the pack's commit.
    pub state: String,
    pub pack: Option<Pack>,
}

/// The worktree as a commit on `base`, packed; whoever asked removes the file.
#[derive(Debug)]
pub(crate) struct Pack {
    pub file: PathBuf,
    pub size: u64,
    /// It leaves out what the last build sent.
    pub partial: bool,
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

/// `sync`: a folder that travels even when git ignores it. `whole`: a pack leaves nothing out.
pub(crate) fn source(worktree: &Path, sync: Option<&str>, whole: bool) -> Result<Source, String> {
    source_capped(worktree, sync, whole, PACK_CAP, INLINE_CAP)
}

/// Notes that the Mac has `commit`, so the next pack is made against it.
pub(crate) fn sent(worktree: &Path, commit: &str) {
    let _ = git(worktree, &["update-ref", SENT, commit], None);
}

/// `sync` as given, when it is a folder really inside the worktree.
fn folder<'a>(worktree: &Path, sync: &'a str) -> Result<&'a str, String> {
    let refused = || format!("“sync” isn't a folder in the worktree: {sync}");
    let plain = !sync.is_empty() && Path::new(sync).components().all(|part| matches!(part, std::path::Component::Normal(_)));
    let (root, real) = (worktree.canonicalize().map_err(|_| refused())?, worktree.join(sync).canonicalize().map_err(|_| refused())?);
    (plain && real.is_dir() && real.starts_with(root)).then_some(sync).ok_or_else(refused)
}

/// The worktree's files (and `sync`'s, ignored or not) as a commit on `base`, in a pack of what
/// neither `base` nor, unless `whole`, the last build has. `index` is the copy, never the real one.
fn pack(worktree: &Path, index: &Path, beside: &Path, base: &str, sync: Option<&str>, whole: bool, cap: u64) -> Result<(String, Pack), String> {
    // Without LFS's filters a large file travels as itself: a pointer would have no object on the Mac.
    let add = ["-c", "filter.lfs.clean=", "-c", "filter.lfs.process=", "-c", "filter.lfs.required=false", "add", "-A"];
    git(worktree, &[&add[..], &["--", ".", ":!.build-mac"]].concat(), Some(index))?;
    if let Some(sync) = sync {
        git(worktree, &[&add[..], &["-f", "--", &format!(":(literal){sync}")]].concat(), Some(index))?;
    }
    let tree = String::from_utf8_lossy(&git(worktree, &["write-tree"], Some(index))?).trim().to_string();
    // Fixed names and dates: the same files are the same commit.
    let mut command = Command::new("git");
    command.arg("-C").arg(worktree).args(["commit-tree", &tree, "-p", base, "-m", "mac build"]);
    for who in ["AUTHOR", "COMMITTER"] {
        command.env(format!("GIT_{who}_NAME"), "mac-build").env(format!("GIT_{who}_EMAIL"), "mac-build@localhost").env(format!("GIT_{who}_DATE"), "@0 +0000");
    }
    let made = command.output().map_err(|error| format!("git: {error}"))?;
    if !made.status.success() {
        return Err(String::from_utf8_lossy(&made.stderr).trim().to_string());
    }
    let commit = String::from_utf8_lossy(&made.stdout).trim().to_string();
    let last = if whole { None } else { line(worktree, &["rev-parse", "--verify", "--quiet", &format!("{SENT}^{{commit}}")]) };
    let without: Vec<String> = [Some(base), last.as_deref()].into_iter().flatten().map(|commit| format!("^{commit}")).collect();
    // The aggressive edges leave out what the last build holds, though it is no ancestor of this commit.
    let mut list = vec!["rev-list", "--objects-edge-aggressive", commit.as_str()];
    list.extend(without.iter().map(String::as_str));
    let mut names = Command::new("git").arg("-C").arg(worktree).args(&list).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().map_err(|error| format!("git: {error}"))?;
    // Beside the index: git's own folder, on the repository's disk, never part of the changes.
    let file = beside.with_file_name(format!("mac-build-{}.pack", connections::Uuid::new()));
    let written = (|| {
        let out = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&file).map_err(|error| error.to_string())?;
        let input = names.stdout.take().ok_or("git: no output")?;
        let packed = Command::new("git").arg("-C").arg(worktree).args(["pack-objects", "--stdout", "-q"]).stdin(input).stdout(out).stderr(Stdio::piped()).output().map_err(|error| format!("git: {error}"))?;
        if !packed.status.success() {
            return Err(String::from_utf8_lossy(&packed.stderr).trim().to_string());
        }
        std::fs::metadata(&file).map(|meta| meta.len()).map_err(|error| error.to_string())
    })();
    let listed = names.wait().is_ok_and(|status| status.success());
    let size = match written {
        Ok(_) if !listed => Err("Couldn't list the changed files.".to_string()),
        Ok(size) if size > cap => Err(format!("The changes are {} MB packed; the limit is {} MB. Commit and push them first.", size / (1024 * 1024), cap / (1024 * 1024))),
        other => other,
    };
    match size {
        Ok(size) => Ok((commit, Pack { file, size, partial: last.is_some() })),
        Err(error) => {
            let _ = std::fs::remove_file(&file);
            Err(error)
        }
    }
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

fn source_capped(worktree: &Path, sync: Option<&str>, whole: bool, cap: u64, inline: usize) -> Result<Source, String> {
    let sync = sync.map(|sync| folder(worktree, sync)).transpose()?;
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
    let made = (|| {
        // A synced folder is mostly large and unchanged: straight to a pack.
        if sync.is_none() {
            git(worktree, &["add", "-N", "--", ".", ":!.build-mac"], Some(&temp))?;
            let patch = git(worktree, &["diff", "--binary", &base, "--", ".", ":!.build-mac"], Some(&temp))?;
            if patch.len() <= inline {
                if let Ok(patch) = String::from_utf8(patch) {
                    let state = format!("{:x}", Sha256::new().chain_update(&base).chain_update(&patch).finalize());
                    return Ok((patch, state, None));
                }
            }
        }
        let (commit, pack) = pack(worktree, &temp, Path::new(&real_index), &base, sync, whole, cap)?;
        Ok((IN_PACK.to_string(), commit, Some(pack)))
    })();
    let _ = std::fs::remove_file(&temp);
    made.map(|(patch, state, pack)| Source { remote, base, patch, state, pack })
}

#[cfg(test)]
mod tests {
    use super::*;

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
        let clean = source(&work, None, false).unwrap();
        assert_eq!(clean.base, head);
        assert!(clean.patch.is_empty());
        assert!(clean.remote.ends_with("origin.git"));

        std::fs::write(work.join("a.txt"), "two\n").unwrap();
        std::fs::write(work.join("new.txt"), "fresh\n").unwrap();
        std::fs::create_dir_all(work.join(".build-mac/s1")).unwrap();
        std::fs::write(work.join(".build-mac/s1/App.ipa"), "fetched").unwrap();
        let index_before = std::fs::read(work.join(".git/index")).unwrap();
        let changed = source(&work, None, false).unwrap();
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
        assert_eq!(source(&work, None, false).unwrap().base, pushed);
        std::fs::write(work.join("a.txt"), "local\n").unwrap();
        run(&work, &["commit", "-am", "local"]);
        run(&work, &["commit", "--allow-empty", "-m", "again"]);
        let unpushed = source(&work, None, false).unwrap();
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
        assert_eq!(source(&work, None, false).unwrap().base, newer);
        // Nothing of HEAD on origin: nothing to build from.
        run(&work, &["checkout", "--orphan", "alone"]);
        run(&work, &["commit", "-m", "alone"]);
        assert_eq!(source(&work, None, false).unwrap_err(), "Push the branch first.");
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn mac_build_source_cap() {
        let (root, work) = repo("cap");
        std::fs::write(work.join("big.txt"), "x".repeat(4096)).unwrap();
        assert!(source_capped(&work, None, false, 8, 1024).unwrap_err().contains("limit"));
        assert!(!std::fs::read_dir(work.join(".git")).unwrap().flatten().any(|entry| entry.file_name().to_string_lossy().ends_with(".pack")));
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn mac_build_source_large_or_not_utf8_goes_in_a_pack() {
        let (root, work) = repo("pack");
        std::fs::write(work.join("big.txt"), "x".repeat(4096)).unwrap();
        assert!(source(&work, None, false).unwrap().pack.is_none());
        let large = source_capped(&work, None, false, PACK_CAP, 1024).unwrap();
        assert_eq!(large.patch, IN_PACK);
        assert_eq!(source_capped(&work, None, false, PACK_CAP, 1024).unwrap().state, large.state, "the same files are the same commit");
        std::fs::write(work.join("latin.txt"), b"caf\xe9\n").unwrap();
        assert!(source(&work, None, false).unwrap().pack.is_some());
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn mac_build_source_syncs_an_ignored_folder_and_sends_only_what_changed() {
        let (root, work) = repo("sync");
        // Bytes that don't compress, so a pack's size says whether they are in it.
        let mut noise = Vec::new();
        for n in 0..4096u32 {
            noise.extend(Sha256::digest(n.to_be_bytes()));
        }
        std::fs::write(work.join(".gitignore"), "Builds\n").unwrap();
        std::fs::create_dir_all(work.join("Builds/ios")).unwrap();
        std::fs::write(work.join("Builds/ios/engine.a"), &noise).unwrap();
        std::fs::write(work.join("Builds/other"), "x").unwrap();
        let first = source(&work, Some("Builds/ios"), false).unwrap();
        let pack = first.pack.unwrap();
        assert!(!pack.partial && pack.size > noise.len() as u64);
        assert_eq!(line(&work, &["ls-tree", "-r", "--name-only", &first.state]).unwrap(), ".gitignore\nBuilds/ios/engine.a\na.txt");

        sent(&work, &first.state);
        std::fs::write(work.join("Builds/ios/main.m"), "edited").unwrap();
        let second = source(&work, Some("Builds/ios"), false).unwrap().pack.unwrap();
        assert!(second.partial && second.size < 4096, "{}", second.size);
        let whole = source(&work, Some("Builds/ios"), true).unwrap().pack.unwrap();
        assert!(!whole.partial && whole.size > noise.len() as u64);

        std::os::unix::fs::symlink(&root, work.join("out")).unwrap();
        for sync in ["", "..", "../work", "/tmp", "missing", "a.txt", "out"] {
            assert!(source(&work, Some(sync), false).unwrap_err().contains("sync"), "{sync}");
        }
        let _ = std::fs::remove_dir_all(root);
    }
}
