//! What a core does for an intent (docs/bus.md, "Intents"), on its own machine: a port of
//! `Sources/Orchestration/Intents.swift`, answer for answer. Blocking: run it on a thread of its own.

use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

use runtime::Data;

use crate::board_protocol::{IntentArgs, IntentEntry, IntentError, IntentProgress, IntentResult, IntentWorktree};
use crate::image_card::ImageFiles;
use crate::projects::{git, make_worktree, LOCK_REASON, refs, start, worktree_location, Start};

/// The most `fs.read` answers with at once, until `bulk` streams it (docs/bus.md, step 3).
pub const READ_LIMIT: i64 = 16 * 1024 * 1024;

/// Does `intent`; `home` is where clones of other machines' projects go (`<home>/agentboard/projects`).
pub fn perform(intent: &str, args: &IntentArgs, home: &Path, data_folder: &Path) -> Result<IntentResult, IntentError> {
    perform_with(intent, args, home, data_folder, &|_| {})
}

/// `perform`, telling `progress` the long steps (`worktree.create`'s clone and fetch) as they start.
pub fn perform_with(intent: &str, args: &IntentArgs, home: &Path, data_folder: &Path, progress: &dyn Fn(IntentProgress)) -> Result<IntentResult, IntentError> {
    if intent.starts_with("network.") {
        return crate::network_intents::perform(&crate::network_intents::Live, intent, args, home, data_folder);
    }
    if intent.starts_with("workspace.") {
        return workspace(intent, args, home, data_folder);
    }
    // The project's network the intent carries is recorded first; git that reaches a remote runs
    // in the project's namespace until `_namespace` drops (a core that can't says why: `invalid`).
    let _namespace = crate::network_intents::prepare(&crate::network_intents::Live, intent, args, home, data_folder, progress)?;
    match intent {
        "worktree.list" => {
            let Some(repository) = repository(args, home, false)? else {
                return Ok(IntentResult { worktrees: Some(vec![]), ..Default::default() });
            };
            let listed = worktrees(&repository).ok_or_else(|| failed(format!("{} isn't a git repository.", repository.display())))?;
            Ok(IntentResult { path: Some(text(&repository)), worktrees: Some(listed), ..Default::default() })
        }
        "worktree.check" => {
            let name = required(&args.name, "name")?;
            match repository(args, home, false)? {
                Some(repository) => Ok(check(name, args.branch.as_deref(), &repository)),
                None => {
                    // No clone yet: what `worktree.create` will make, judged by the name alone.
                    let branch = args.branch.clone().unwrap_or_else(|| slug(name));
                    let branch = if branch.is_empty() { "worktree".to_string() } else { branch };
                    let folder = usual_clone(required(&args.project, "project")?, home);
                    Ok(IntentResult { folder: Some(text(&worktree_location(&folder, &branch))), branch: Some(branch), start: Some("new".into()), ..Default::default() })
                }
            }
        }
        "worktree.create" => {
            let branch = required(&args.branch, "branch")?;
            if branch.starts_with('-') || !valid_branch(branch) {
                return Err(invalid(format!("“{branch}” isn't a valid branch name.")));
            }
            let repository = find(args, home, true, progress)?.ok_or_else(|| invalid("The project isn't on this machine."))?;
            crate::network_intents::note_clone(&crate::network_intents::Live, args, &repository);
            let is_clone = args.project.as_deref() != Some(&*text(&repository));
            if is_clone {
                progress(IntentProgress { step: "fetching".into(), share: None, line: None });
                git(Some(&repository), &["fetch", "origin"]).map_err(failed)?;
            }
            let (path, warning) = make_worktree(&repository, branch, args.base.as_deref(), is_clone).map_err(failed)?;
            Ok(IntentResult { path: Some(text(&path)), branch: Some(branch.clone()), warning, ..Default::default() })
        }
        "worktree.remove" => {
            let worktree = required(&args.worktree, "worktree")?;
            let repository = repository(args, home, false)?.ok_or_else(|| invalid("The project isn't on this machine."))?;
            // Worktrees are made locked; unlock first, lock again when it can't be removed.
            let unlocked = git(Some(&repository), &["worktree", "unlock", "--", worktree]).is_ok();
            let mut remove = vec!["worktree", "remove"];
            if args.force == Some(true) {
                remove.push("--force");
            }
            remove.extend(["--", worktree.as_str()]);
            if let Err(error) = git(Some(&repository), &remove) {
                if unlocked {
                    let _ = git(Some(&repository), &["worktree", "lock", "--reason", LOCK_REASON, "--", worktree]);
                }
                return Err(failed(error));
            }
            Ok(IntentResult::default())
        }
        "worktree.pendingWork" => {
            let worktree = PathBuf::from(required(&args.worktree, "worktree")?);
            let changed = git(Some(&worktree), &["--no-optional-locks", "status", "--porcelain"]).map(|out| out.lines().count() as i64).unwrap_or(0);
            let unpushed = git(Some(&worktree), &["rev-list", "--count", "HEAD", "--not", "--remotes"]).ok().and_then(|out| out.parse().ok()).unwrap_or(0);
            Ok(IntentResult { changed_files: Some(changed), unpushed_commits: Some(unpushed), ..Default::default() })
        }
        "git.status" => {
            let worktree = Path::new(required(&args.worktree, "worktree")?);
            let mut result = status(worktree);
            if args.files == Some(true) {
                result.files = Some(file_states(worktree));
            }
            Ok(result)
        }
        "git.pull" => {
            let worktree = PathBuf::from(required(&args.worktree, "worktree")?);
            let result = git(Some(&worktree), &["pull", "--ff-only"]).map_err(failed)?;
            Ok(IntentResult { result: Some(result), ..Default::default() })
        }
        "git.commitAndPush" => {
            let worktree = PathBuf::from(required(&args.worktree, "worktree")?);
            let message = required(&args.message, "message")?;
            if !git(Some(&worktree), &["status", "--porcelain"]).map_err(failed)?.is_empty() {
                git(Some(&worktree), &["add", "-A"]).map_err(failed)?;
                git(Some(&worktree), &["commit", "-m", message]).map_err(failed)?;
            }
            git(Some(&worktree), &["push", "-u", "origin", "HEAD"]).map_err(failed)?;
            Ok(IntentResult { result: Some("pushed".into()), ..Default::default() })
        }
        "fs.list" => {
            // shortcut: one level whatever `depth` says; the file tree asks folder by folder.
            let path = required(&args.path, "path")?;
            let read = std::fs::read_dir(path).map_err(|_| failed(format!("Couldn't read {path}.")))?;
            let mut names: Vec<String> = read.filter_map(|entry| entry.ok()).map(|entry| entry.file_name().to_string_lossy().into_owned()).collect();
            names.sort();
            let entries = names.into_iter().map(|name| entry(&Path::new(path).join(&name), name)).collect();
            Ok(IntentResult { entries: Some(entries), ..Default::default() })
        }
        "fs.stat" => {
            let entries = required(&args.paths, "paths")?.iter().map(|path| entry(Path::new(path), path.clone())).collect();
            Ok(IntentResult { entries: Some(entries), ..Default::default() })
        }
        "fs.read" => {
            let path = required(&args.path, "path")?;
            let mut file = std::fs::File::open(path).map_err(|_| failed(format!("Couldn't read {path}.")))?;
            let offset = args.range.as_ref().map(|range| range.offset.max(0)).unwrap_or(0);
            let length = args.range.as_ref().map(|range| range.length).unwrap_or(READ_LIMIT).clamp(0, READ_LIMIT);
            file.seek(SeekFrom::Start(offset as u64)).map_err(|error| failed(error.to_string()))?;
            let mut data = Vec::new();
            file.take(length as u64).read_to_end(&mut data).map_err(|error| failed(error.to_string()))?;
            Ok(IntentResult { data: Some(Data(data)), ..Default::default() })
        }
        "fs.index" => {
            let path = Path::new(required(&args.path, "path")?);
            let listed = git(Some(path), &["ls-files", "-co", "--exclude-standard"]).map_err(failed)?;
            Ok(IntentResult { paths: Some(listed.lines().filter(|line| !line.is_empty()).map(String::from).collect()), ..Default::default() })
        }
        "fs.write" => {
            let path = Path::new(required(&args.path, "path")?);
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent).map_err(|error| failed(error.to_string()))?;
            }
            if let Some(offset) = args.offset {
                let data = args.data.as_ref().map(|data| data.0.as_slice()).unwrap_or_default();
                return write_piece(data, offset, args.size, path);
            }
            // Whole or not at all: written beside it, then renamed over it.
            // A name of its own per write, so two writes to one file never share a temp file.
            static WRITES: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
            let number = WRITES.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let name = path.file_name().map(|name| name.to_string_lossy()).unwrap_or_default();
            let part = path.with_file_name(format!(".{name}.{}-{number}.part", std::process::id()));
            let written = std::fs::write(&part, args.data.as_ref().map(|data| data.0.as_slice()).unwrap_or_default()).and_then(|_| std::fs::rename(&part, path));
            if let Err(error) = written {
                let _ = std::fs::remove_file(&part);
                return Err(failed(error.to_string()));
            }
            Ok(IntentResult::default())
        }
        "media.get" => {
            let file = required(&args.hash, "hash")?;
            // A plain name inside the pictures folder, never a path out of it.
            if !ImageFiles::is_plain_name(file) {
                return Err(invalid("No such picture."));
            }
            let path = ImageFiles::url(file, data_folder);
            let size = std::fs::metadata(&path).map_err(|_| failed("No such picture."))?.len();
            if size > ImageFiles::MAXIMUM_BYTES {
                return Err(IntentError { code: "tooLarge".into(), message: format!("Larger than {} MB.", ImageFiles::MAXIMUM_BYTES / 1024 / 1024) });
            }
            let data = std::fs::read(&path).map_err(|error| failed(error.to_string()))?;
            Ok(IntentResult { data: Some(Data(data)), local_path: Some(text(&path)), ..Default::default() })
        }
        "build.run" => crate::mac_build::run(args, data_folder, progress),
        "build.cancel" => crate::mac_build::cancel(args),
        "build.sign" => crate::build_sign::perform(args, data_folder, progress),
        "release.upload" | "release.submit" => crate::release::perform(intent, args, data_folder),
        _ => Err(IntentError { code: "unknown".into(), message: format!("This core can't do “{intent}”.") }),
    }
}

/// The project on this machine: its own folder when no `origin` is given (the board's own
/// machine); else this machine's clone of `origin` (made when `making`; none when missing).
pub fn repository(args: &IntentArgs, home: &Path, making: bool) -> Result<Option<PathBuf>, IntentError> {
    find(args, home, making, &|_| {})
}

fn find(args: &IntentArgs, home: &Path, making: bool, progress: &dyn Fn(IntentProgress)) -> Result<Option<PathBuf>, IntentError> {
    let project = required(&args.project, "project")?;
    let here = Path::new(project);
    let is_here = here.join(".git").exists();
    let Some(origin) = &args.origin else {
        return Ok(is_here.then(|| here.to_path_buf()));
    };
    let wanted = normalized(origin);
    let same = |folder: &Path| origin_url(folder).map(|url| normalized(&url)) == Some(wanted.clone());
    let usual = usual_clone(project, home);
    let other = PathBuf::from(format!("{}-{}", text(&usual), short_hash(&wanted)));
    for folder in [&usual, &other] {
        if folder.exists() && same(folder) {
            return Ok(Some(folder.clone()));
        }
    }
    if !making {
        return Ok(None);
    }
    // A folder a failed clone left (empty, or only a `.git` with no commit) is cleared; anything else is left alone.
    for folder in [&usual, &other] {
        if folder.exists() && crate::projects::is_failed_clone(folder) {
            let _ = std::fs::remove_dir_all(folder);
        }
    }
    let clone = if usual.exists() { other } else { usual };
    if let Some(parent) = clone.parent() {
        std::fs::create_dir_all(parent).map_err(|error| failed(error.to_string()))?;
    }
    progress(IntentProgress { step: "cloning".into(), share: None, line: None });
    // git's own progress lines ride on the step, so a board can show them as Swift's clone does.
    crate::projects::clone_repository(origin, &clone, &|line| progress(IntentProgress { step: "cloning".into(), share: None, line: Some(line.to_string()) })).map_err(failed)?;
    Ok(Some(clone))
}

fn usual_clone(project: &str, home: &Path) -> PathBuf {
    let name = Path::new(project).file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    home.join("agentboard/projects").join(name)
}

/// The URL origin was set to, before any `url.*.insteadOf` rewrite: the one the board sends.
pub(crate) fn origin_url(repository: &Path) -> Option<String> {
    git(Some(repository), &["config", "--get", "remote.origin.url"]).ok().filter(|url| !url.is_empty())
}

/// A repository URL as one text for every way of writing it, as `Git.normalized` does.
pub fn normalized(url: &str) -> String {
    let mut text = url.trim().to_string();
    if let Some(index) = text.find("://") {
        text = text[index + 3..].to_string();
    } else if let Some(colon) = text.find(':').filter(|&colon| !text[..colon].contains('/')) {
        // scp-style: host:path.
        text.replace_range(colon..=colon, "/");
    } else {
        // A folder: only the same path is the same repository.
        return text.strip_suffix('/').map(str::to_string).unwrap_or(text);
    }
    let mut parts: Vec<String> = text.split('/').filter(|part| !part.is_empty()).map(str::to_string).collect();
    if parts.is_empty() {
        return text;
    }
    // The host without who signs in or the port, in one case.
    let host = parts[0].rsplit('@').next().unwrap_or(&parts[0]).to_string();
    parts[0] = host.split(':').next().unwrap_or(&host).to_lowercase();
    let joined = parts.join("/");
    joined.strip_suffix(".git").map(str::to_string).unwrap_or(joined)
}

/// Eight hex digits that stay the same for the same text, as `Git.shortHash` does.
pub fn short_hash(text: &str) -> String {
    Sha256::digest(text.as_bytes())[..4].iter().map(|byte| format!("{byte:02x}")).collect()
}

fn worktrees(repository: &Path) -> Option<Vec<IntentWorktree>> {
    let output = git(Some(repository), &["worktree", "list", "--porcelain"]).ok()?;
    let mut listed = Vec::new();
    for block in output.split("\n\n") {
        let mut path = None;
        let mut branch = None;
        let mut workspace = false;
        for line in block.lines() {
            if let Some(rest) = line.strip_prefix("worktree ") {
                path = Some(rest.to_string());
            } else if let Some(rest) = line.strip_prefix("branch ") {
                branch = Some(rest.trim_start_matches("refs/heads/").to_string());
            } else if line.strip_prefix("locked ") == Some(LOCK_REASON) {
                workspace = true;
            }
        }
        if let Some(path) = path {
            listed.push(IntentWorktree { path, branch, workspace });
        }
    }
    Some(listed)
}

fn valid_branch(name: &str) -> bool {
    // `--branch` expands "@{-1}" to the last branch of whatever repository git runs in.
    !name.is_empty() && !name.contains("@{") && git(None, &["check-ref-format", "--branch", name]).is_ok()
}

/// The branch new worktrees start from, as `Git.defaultBranch` says.
fn default_branch(repository: &Path) -> Option<String> {
    let output = |arguments: &[&str]| git(Some(repository), arguments).ok().filter(|out| !out.is_empty());
    if let Some(remote) = output(&["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"]) {
        if let Some(branch) = remote.strip_prefix("origin/") {
            return Some(branch.to_string());
        }
    }
    if let Some(local) = ["main", "master"].into_iter().find(|name| !refs(repository, &format!("refs/heads/{name}")).is_empty()) {
        return Some(local.to_string());
    }
    output(&["symbolic-ref", "--quiet", "--short", "HEAD"])
}

/// `worktree.check`, as `Intents.check` does: `problem` is a code the board words (`open`,
/// with the other worktree in `path`; `exists`; `noCommits`; `tooMany`).
pub fn check(name: &str, given: Option<&str>, repository: &Path) -> IntentResult {
    let locals: Vec<String> = refs(repository, "refs/heads/").into_iter().map(|name| name.trim_start_matches("refs/heads/").to_string()).collect();
    let open = worktrees(repository).unwrap_or_default();
    let same = |a: &str, b: &str| a.to_lowercase() == b.to_lowercase();
    let answer = |branch: &str, start: Start, problem: Option<&str>, path: Option<String>| {
        let (start, result) = match start {
            Start::Existing => ("existing", None),
            Start::Remote(remote) => ("remote", Some(remote)),
            Start::New => ("new", default_branch(repository)),
        };
        IntentResult {
            path,
            branch: Some(branch.to_string()),
            folder: Some(text(&worktree_location(repository, branch))),
            start: Some(start.into()),
            result,
            problem: problem.map(str::to_string),
            ..Default::default()
        }
    };
    if valid_branch(name) {
        let found = start(repository, name);
        if found != Start::New {
            if let Some(other) = open.iter().find(|worktree| worktree.branch.as_deref().is_some_and(|branch| same(branch, name))) {
                return answer(name, found, Some("open"), Some(other.path.clone()));
            }
            if worktree_location(repository, name).exists() {
                return answer(name, found, Some("exists"), None);
            }
            return answer(name, found, None, None);
        }
    }
    let base = given.map(str::to_string).unwrap_or_else(|| slug(name));
    let base = if base.is_empty() { "worktree".to_string() } else { base };
    if git(Some(repository), &["rev-parse", "--verify", "--quiet", "HEAD^{commit}"]).is_err() {
        return answer(&base, Start::New, Some("noCommits"), None);
    }
    for number in 1..=99 {
        let branch = if number == 1 { base.clone() } else { format!("{base}-{number}") };
        let lower = branch.to_lowercase();
        // Taken: a folder there, or a branch with this name, inside it ("x/y"), or holding it ("x" for "x/y").
        let clashes = locals.iter().any(|local| {
            let local = local.to_lowercase();
            local == lower || local.starts_with(&format!("{lower}/")) || lower.starts_with(&format!("{local}/"))
        });
        if clashes || worktree_location(repository, &branch).exists() || !valid_branch(&branch) {
            continue;
        }
        if start(repository, &branch) != Start::New {
            continue;
        }
        return answer(&branch, Start::New, None, None);
    }
    answer(&base, Start::New, Some("tooMany"), None)
}

/// `name` as ASCII; symbols and emoji are dropped (deunicode would spell them out, ICU leaves them to the slug's filter).
fn ascii_of(name: &str) -> String {
    name.chars().map(|c| if c.is_alphanumeric() { deunicode::deunicode_char(c).unwrap_or(" ") } else { " " }).collect()
}

/// A slug of `name` for a core without the board's: lower-case ASCII letters and digits, words
/// joined by dashes, up to 60 characters. Accents and other scripts are transliterated first
/// (Swift: ICU `Any-Latin; Latin-ASCII`).
pub fn slug(name: &str) -> String {
    let mut slug = String::new();
    for word in ascii_of(name).to_lowercase().split(|c: char| !c.is_ascii_alphanumeric()).filter(|word| !word.is_empty()) {
        let next = if slug.is_empty() { word.to_string() } else { format!("{slug}-{word}") };
        if next.len() > 60 {
            return if slug.is_empty() { word.chars().take(60).collect() } else { slug };
        }
        slug = next;
    }
    slug
}

/// `git.status`: the branch (none when detached), how far it is from its upstream, and how many
/// files changed.
/// `--no-optional-locks`: a background poll must not refresh the index, or its `index.lock` races `git worktree remove`.
pub fn status(worktree: &Path) -> IntentResult {
    let branch = git(Some(worktree), &["symbolic-ref", "--quiet", "--short", "HEAD"]).ok().filter(|branch| !branch.is_empty());
    let counts: Vec<i64> = git(Some(worktree), &["rev-list", "--left-right", "--count", "HEAD...@{upstream}"])
        .map(|out| out.split_whitespace().filter_map(|count| count.parse().ok()).collect())
        .unwrap_or_default();
    let changed = git(Some(worktree), &["--no-optional-locks", "status", "--porcelain"]).map(|out| out.lines().count() as i64).unwrap_or(0);
    IntentResult {
        branch,
        ahead: Some(counts.first().copied().unwrap_or(0)),
        behind: Some(counts.get(1).copied().unwrap_or(0)),
        changed: Some(changed),
        ..Default::default()
    }
}

/// `git.status`'s `files`: each changed file by its state (see `IntentResult::files`).
pub fn file_states(worktree: &Path) -> std::collections::BTreeMap<String, String> {
    // Not `git()`: it trims, and the first line's leading space is part of its state.
    let ran = crate::projects::git_command().arg("-C").arg(worktree).args(["--no-optional-locks", "status", "--porcelain", "-uall"]).stdin(std::process::Stdio::null()).output();
    let output = ran.ok().filter(|ran| ran.status.success()).map(|ran| String::from_utf8_lossy(&ran.stdout).into_owned()).unwrap_or_default();
    let mut states = std::collections::BTreeMap::new();
    for line in output.lines().filter(|line| line.chars().count() > 3) {
        let code: String = line.chars().take(2).collect();
        let mut path: String = line.chars().skip(3).collect();
        if let Some(at) = path.find(" -> ") {
            path = path[at + 4..].to_string();
        }
        if path.len() > 1 && path.starts_with('"') && path.ends_with('"') {
            path = path[1..path.len() - 1].to_string();
        }
        let state = if code == "??" { "U" } else if code.contains('D') { "D" } else if code.contains('A') { "A" } else { "M" };
        states.insert(path, state.to_string());
    }
    states
}

/// `fs.write` in pieces: into `.<name>.part` beside `path`, in order (a piece at 0 starts it
/// over), renamed to `path` once `size` bytes are in.
fn write_piece(data: &[u8], offset: i64, size: Option<i64>, path: &Path) -> Result<IntentResult, IntentError> {
    use std::io::Write;
    let name = path.file_name().map(|name| name.to_string_lossy()).unwrap_or_default();
    let part = path.with_file_name(format!(".{name}.part"));
    let mut file = std::fs::OpenOptions::new().create(true).append(true).truncate(false).open(&part).map_err(|error| failed(error.to_string()))?;
    if offset == 0 {
        file.set_len(0).map_err(|error| failed(error.to_string()))?;
    }
    let end = file.metadata().map_err(|error| failed(error.to_string()))?.len() as i64;
    if end != offset.max(0) {
        return Err(invalid(format!("A piece out of order: {end} bytes in, this one at {offset}.")));
    }
    file.write_all(data).map_err(|error| failed(error.to_string()))?;
    let written = offset + data.len() as i64;
    if size.is_some_and(|size| written >= size) {
        std::fs::rename(&part, path).map_err(|error| failed(error.to_string()))?;
    }
    Ok(IntentResult { size: Some(written), ..Default::default() })
}

fn entry(path: &Path, name: String) -> IntentEntry {
    match std::fs::metadata(path) {
        Ok(meta) if meta.is_dir() => IntentEntry { name, kind: "folder".into(), size: None },
        Ok(meta) => IntentEntry { name, kind: "file".into(), size: Some(meta.len() as i64) },
        Err(_) => IntentEntry { name, kind: "missing".into(), size: None },
    }
}

fn required<'a, T>(value: &'a Option<T>, name: &str) -> Result<&'a T, IntentError> {
    value.as_ref().ok_or_else(|| invalid(format!("Missing “{name}”.")))
}

fn text(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

/// `workspace.*`: the loose workspaces of this machine, in the board's database file.
fn workspace(intent: &str, args: &IntentArgs, home: &Path, data_folder: &Path) -> Result<IntentResult, IntentError> {
    let db = crate::loose_workspaces::open(data_folder).map_err(|error| failed(error.to_string()))?;
    let path = || args.path.as_deref().ok_or_else(|| invalid("path is required"));
    let done = |error: rusqlite::Error| failed(error.to_string());
    match intent {
        "workspace.create" => {
            let organization = args.organization.as_deref().ok_or_else(|| invalid("organization is required"))?;
            let made = crate::loose_workspaces::create(&db, home, organization, args.name.as_deref())?;
            Ok(IntentResult { path: Some(made.path.clone()), workspaces: Some(vec![made]), ..Default::default() })
        }
        "workspace.list" => Ok(IntentResult { workspaces: Some(crate::loose_workspaces::list(&db, args.organization.as_deref())?), ..Default::default() }),
        "workspace.remove" => crate::loose_workspaces::remove(&db, path()?).map(|_| IntentResult::default()).map_err(done),
        "workspace.rename" => crate::loose_workspaces::rename(&db, path()?, args.name.as_deref().unwrap_or("")).map(|_| IntentResult::default()),
        other => Err(IntentError { code: "unknown".into(), message: format!("no such intent: {other}") }),
    }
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

    fn repository() -> (PathBuf, PathBuf) {
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
        let root = std::env::temp_dir().join(format!("intents-{}-{nanos}", std::process::id()));
        let repository = root.join("shop");
        std::fs::create_dir_all(&repository).unwrap();
        git(Some(&repository), &["init", "-q", "-b", "main"]).unwrap();
        git(Some(&repository), &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "first"]).unwrap();
        (root, repository)
    }

    fn args(repository: &Path) -> IntentArgs {
        IntentArgs { project: Some(text(repository)), ..Default::default() }
    }

    #[test]
    fn workspace_intents_answer_over_the_data_folders_database() {
        let (root, _) = repository();
        let org = "00000000-0000-0000-0000-00000000000A".to_string();
        let made = perform("workspace.create", &IntentArgs { organization: Some(org.clone()), name: Some("Notes".into()), ..Default::default() }, &root, &root).unwrap();
        let path = made.path.clone().unwrap();
        assert_eq!(made.workspaces.unwrap()[0].title.as_deref(), Some("Notes"));
        let listed = perform("workspace.list", &IntentArgs { organization: Some(org), ..Default::default() }, &root, &root).unwrap().workspaces.unwrap();
        assert_eq!(listed.len(), 1);
        perform("workspace.rename", &IntentArgs { path: Some(path.clone()), name: Some(String::new()), ..Default::default() }, &root, &root).unwrap();
        perform("workspace.remove", &IntentArgs { path: Some(path), ..Default::default() }, &root, &root).unwrap();
        assert!(perform("workspace.list", &IntentArgs::default(), &root, &root).unwrap().workspaces.unwrap().is_empty());
        assert_eq!(perform("workspace.create", &IntentArgs::default(), &root, &root).unwrap_err().code, "invalid");
    }

    #[test]
    fn creates_lists_checks_and_removes_a_worktree() {
        let (root, repository) = repository();
        let data = root.join("data");
        let made = perform("worktree.create", &IntentArgs { branch: Some("fix-login".into()), ..args(&repository) }, &root, &data).unwrap();
        let path = made.path.unwrap();
        assert!(Path::new(&path).join(".git").exists());
        let listed = perform("worktree.list", &args(&repository), &root, &data).unwrap().worktrees.unwrap();
        assert_eq!(listed.iter().map(|each| each.branch.clone().unwrap_or_default()).collect::<Vec<_>>(), ["main", "fix-login"]);
        // The app's worktree is a workspace; the checkout and an agent's plain `git worktree add` aren't.
        git(Some(&repository), &["worktree", "add", "-b", "agent-own", "--", &text(&root.join("agent-own")), "main"]).unwrap();
        let listed = perform("worktree.list", &args(&repository), &root, &data).unwrap().worktrees.unwrap();
        let workspaces: Vec<_> = listed.iter().filter(|each| each.workspace).filter_map(|each| each.branch.as_deref()).collect();
        assert_eq!((listed.len(), workspaces), (3, vec!["fix-login"]));
        // The branch is open in the worktree just made.
        let checked = perform("worktree.check", &IntentArgs { name: Some("fix-login".into()), ..args(&repository) }, &root, &data).unwrap();
        assert_eq!((checked.problem.as_deref(), checked.start.as_deref()), (Some("open"), Some("existing")));
        assert!(checked.path.as_deref().is_some_and(|other| other.ends_with("fix-login")));
        // A new name gets the next free slug.
        let fresh = perform("worktree.check", &IntentArgs { name: Some("Fix Login!".into()), ..args(&repository) }, &root, &data).unwrap();
        assert_eq!((fresh.branch.as_deref(), fresh.start.as_deref(), fresh.problem), (Some("fix-login-2"), Some("new"), None));
        perform("worktree.remove", &IntentArgs { worktree: Some(path.clone()), ..args(&repository) }, &root, &data).unwrap();
        assert!(!Path::new(&path).exists());
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn reads_writes_and_refuses_what_it_should() {
        let (root, _) = repository();
        let file = text(&root.join("a.txt"));
        perform("fs.write", &IntentArgs { path: Some(file.clone()), data: Some(Data(b"hello world".to_vec())), ..Default::default() }, &root, &root).unwrap();
        let range = crate::IntentRange { offset: 6, length: 5 };
        let read = perform("fs.read", &IntentArgs { path: Some(file.clone()), range: Some(range), ..Default::default() }, &root, &root).unwrap();
        assert_eq!(read.data.unwrap().0, b"world");
        let stat = perform("fs.stat", &IntentArgs { paths: Some(vec![file, text(&root.join("gone"))]), ..Default::default() }, &root, &root).unwrap();
        assert_eq!(stat.entries.unwrap().iter().map(|entry| (entry.kind.as_str(), entry.size)).collect::<Vec<_>>(), [("file", Some(11)), ("missing", None)]);
        assert_eq!(perform("media.get", &IntentArgs { hash: Some("../a.txt".into()), ..Default::default() }, &root, &root).unwrap_err().code, "invalid");
        assert_eq!(perform("nope", &IntentArgs::default(), &root, &root).unwrap_err().code, "unknown");
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn says_each_changed_file_state() {
        let (root, repository) = repository();
        std::fs::create_dir_all(repository.join("src")).unwrap();
        std::fs::write(repository.join("src/new.txt"), "x").unwrap();
        let status = perform("git.status", &IntentArgs { worktree: Some(text(&repository)), files: Some(true), ..Default::default() }, &root, &root).unwrap();
        assert_eq!(status.files, Some([("src/new.txt".to_string(), "U".to_string())].into()));
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn indexes_the_files_git_knows_or_would_add() {
        let (root, repository) = repository();
        std::fs::write(repository.join(".gitignore"), "skip\n").unwrap();
        std::fs::write(repository.join("skip"), "x").unwrap();
        std::fs::write(repository.join("a.txt"), "x").unwrap();
        let index = perform("fs.index", &IntentArgs { path: Some(text(&repository)), ..Default::default() }, &root, &root).unwrap();
        assert_eq!(index.paths, Some(vec![".gitignore".to_string(), "a.txt".into()]));
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn writes_a_file_in_pieces_shown_once_whole() {
        let (root, _) = repository();
        let file = text(&root.join("deep/a.txt"));
        let piece = |offset: i64, data: &[u8]| perform("fs.write", &IntentArgs { path: Some(file.clone()), data: Some(Data(data.to_vec())), offset: Some(offset), size: Some(11), ..Default::default() }, &root, &root);
        assert_eq!(piece(0, b"hello ").unwrap().size, Some(6));
        assert!(!Path::new(&file).exists());
        assert_eq!(piece(3, b"x").unwrap_err().code, "invalid");
        assert_eq!(piece(6, b"world").unwrap().size, Some(11));
        assert_eq!(std::fs::read(&file).unwrap(), b"hello world");
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn keeps_a_worktree_a_hook_failed_in_and_says_so() {
        use std::os::unix::fs::PermissionsExt;
        let (root, repository) = repository();
        let hook = repository.join(".git/hooks/post-checkout");
        std::fs::create_dir_all(hook.parent().unwrap()).unwrap();
        std::fs::write(&hook, "#!/bin/sh\necho hook broke >&2\nexit 1\n").unwrap();
        std::fs::set_permissions(&hook, std::fs::Permissions::from_mode(0o755)).unwrap();
        let made = perform("worktree.create", &IntentArgs { branch: Some("hooked".into()), ..args(&repository) }, &root, &root).unwrap();
        assert!(Path::new(&made.path.unwrap()).join(".git").exists());
        assert!(made.warning.is_some_and(|warning| warning.contains("hook broke")));
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn says_when_it_clones_and_fetches() {
        let (root, repository) = repository();
        let home = root.join("home");
        let origin = text(&repository);
        let other = IntentArgs { project: Some("/elsewhere/shop".into()), origin: Some(origin), ..Default::default() };
        let steps = std::cell::RefCell::new(vec![]);
        // A step once in the order taken: cloning repeats with each of git's lines.
        let heard = |progress: IntentProgress| {
            let mut steps = steps.borrow_mut();
            if steps.last() != Some(&progress.step) {
                steps.push(progress.step);
            }
        };
        perform_with("worktree.create", &IntentArgs { branch: Some("one".into()), ..other.clone() }, &home, &root, &heard).unwrap();
        assert_eq!(*steps.borrow(), ["cloning", "fetching"]);
        steps.borrow_mut().clear();
        perform_with("worktree.create", &IntentArgs { branch: Some("two".into()), ..other }, &home, &root, &heard).unwrap();
        assert_eq!(*steps.borrow(), ["fetching"], "the clone is there already");
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn a_folder_a_failed_clone_left_is_cleared_and_other_folders_are_kept() {
        let (root, repository) = repository();
        let home = root.join("home");
        let usual = home.join("agentboard/projects/shop");
        let args = |branch: &str| IntentArgs { project: Some("/elsewhere/shop".into()), origin: Some(text(&repository)), branch: Some(branch.into()), ..Default::default() };
        // Empty, and only a `.git` with no commit: both are what a failed clone leaves.
        std::fs::create_dir_all(&usual).unwrap();
        perform("worktree.create", &args("one"), &home, &root).unwrap();
        assert!(usual.join(".git").exists());
        std::fs::remove_dir_all(&usual).unwrap();
        std::fs::create_dir_all(&usual).unwrap();
        git(Some(&usual), &["init", "-q"]).unwrap();
        perform("worktree.create", &args("two"), &home, &root).unwrap();
        assert!(origin_url(&usual).is_some(), "cloned into the usual folder");
        // Somebody's files in the way: left alone, and the clone goes to the hashed folder.
        let mine = home.join("agentboard/projects/other");
        std::fs::create_dir_all(&mine).unwrap();
        std::fs::write(mine.join("notes"), "mine").unwrap();
        let elsewhere = IntentArgs { project: Some("/elsewhere/other".into()), ..args("three") };
        perform("worktree.create", &elsewhere, &home, &root).unwrap();
        assert_eq!(std::fs::read_to_string(mine.join("notes")).unwrap(), "mine");
        assert!(home.join(format!("agentboard/projects/other-{}", short_hash(&normalized(&text(&repository))))).join(".git").exists());
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn a_failed_clone_leaves_no_folder_behind() {
        let (root, _) = repository();
        let home = root.join("home");
        let args = IntentArgs { project: Some("/elsewhere/shop".into()), origin: Some(text(&root.join("no-such-origin"))), branch: Some("one".into()), ..Default::default() };
        assert!(perform("worktree.create", &args, &home, &root).is_err());
        let left: Vec<_> = std::fs::read_dir(home.join("agentboard/projects")).unwrap().flatten().map(|entry| entry.file_name()).collect();
        assert!(left.is_empty(), "{left:?}");
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn finds_its_clone_when_an_insteadof_rewrites_origin() {
        let (root, repository) = repository();
        let home = root.join("home");
        let other = IntentArgs { project: Some("/elsewhere/shop".into()), origin: Some(text(&repository)), ..Default::default() };
        let clone = repository_of(&other, &home, true);
        git(Some(&clone), &["config", &format!("url.{}.insteadOf", text(&root.join("mirror.git"))), &text(&repository)]).unwrap();
        assert_eq!(repository_of(&other, &home, false), clone);
        let _ = std::fs::remove_dir_all(root);
    }

    fn repository_of(args: &IntentArgs, home: &Path, making: bool) -> PathBuf {
        super::repository(args, home, making).unwrap().unwrap()
    }

    #[test]
    fn checks_a_name_with_nothing_to_slug_before_the_clone() {
        let root = std::env::temp_dir();
        let args = IntentArgs { project: Some("/nowhere/shop".into()), origin: Some("https://example.com/me/shop.git".into()), name: Some("🎉".into()), ..Default::default() };
        let checked = perform("worktree.check", &args, &root, &root).unwrap();
        assert_eq!(checked.branch.as_deref(), Some("worktree"));
        assert!(checked.folder.is_some_and(|folder| folder.ends_with("/worktree")));
    }

    #[test]
    fn a_write_that_fails_leaves_no_temp_file() {
        let (root, _) = repository();
        // A folder in the way: the rename over it fails.
        let target = root.join("taken");
        std::fs::create_dir_all(target.join("inside")).unwrap();
        assert!(perform("fs.write", &IntentArgs { path: Some(text(&target)), data: Some(Data(b"x".to_vec())), ..Default::default() }, &root, &root).is_err());
        let left: Vec<_> = std::fs::read_dir(&root).unwrap().filter_map(|entry| entry.ok()).map(|entry| entry.file_name().to_string_lossy().into_owned()).filter(|name| name.ends_with(".part")).collect();
        assert!(left.is_empty(), "{left:?}");
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn writes_urls_and_names_as_swift_does() {
        assert_eq!(normalized("git@GitHub.com:me/shop.git"), "github.com/me/shop");
        assert_eq!(normalized("https://user@github.com:443/me/shop/"), "github.com/me/shop");
        // `printf github.com/me/shop | shasum -a 256`, first eight digits.
        assert_eq!(short_hash("github.com/me/shop"), "117a7de5");
        assert_eq!(slug("Fix the Login, now!"), "fix-the-login-now");
        assert_eq!(slug("Corrigir ação"), "corrigir-acao");
        assert_eq!(slug("Maçã São João"), "maca-sao-joao");
        assert_eq!(slug("El niño"), "el-nino");
        assert_eq!(slug("fix 🚀 login"), "fix-login");
        assert_eq!(slug("日本語"), "ri-ben-yu");
        assert_eq!(slug("!!!"), "");
    }
}
