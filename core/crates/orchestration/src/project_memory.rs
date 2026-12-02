//! What agents memorize about a project, shared by every worktree of it on every machine: one
//! folder per project and organization, `<data folder>/organizations/<id>/memory/<slug>`, named
//! after the project's key (its `origin` normalized, else its first commit), which every clone
//! of the project has. The Mac's `ProjectMemory` does the same; the keys must agree, so both
//! are tested on the same cases. An agent that keeps a memory (`AgentProvider::keeps_memory`)
//! is pointed at it when it starts; what it kept per folder before is merged in once. A board
//! syncs a host's folders with its own through `agentboard memory export|import` (see
//! "Project memory" in docs/hosts.md).

use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use runtime::{data_folder, organization_home, Data, Uuid};
use serde::{Deserialize, Serialize};

/// A file larger than this isn't a memory note: it never travels.
pub const FILE_LIMIT: usize = 1024 * 1024;

/// One memory file, as it travels between machines: `modified` in milliseconds since 1970.
#[derive(Serialize, Deserialize, Debug)]
pub struct File {
    pub name: String,
    pub modified: i64,
    pub data: Data,
}

#[derive(Serialize, Deserialize)]
struct Export {
    slug: String,
    files: Vec<File>,
}

#[derive(Deserialize)]
struct Import {
    files: Vec<File>,
}

/// An `origin` URL in one form for every way of writing it: no scheme, who signs in or port,
/// the host in lowercase, no `.git`. A folder stays as it is. (The Mac's `Git.normalized`.)
pub fn normalized(url: &str) -> String {
    let text = url.trim();
    let text = if let Some((_, rest)) = text.split_once("://") {
        rest.to_string()
    } else if let Some(colon) = text.find(':').filter(|colon| !text[..*colon].contains('/')) {
        // scp-style: host:path.
        format!("{}/{}", &text[..colon], &text[colon + 1..])
    } else {
        return text.strip_suffix('/').unwrap_or(text).to_string();
    };
    let mut parts: Vec<String> = text.split('/').filter(|part| !part.is_empty()).map(String::from).collect();
    let Some(host) = parts.first_mut() else { return text };
    let without_user = host.rsplit('@').next().unwrap_or(host);
    *host = without_user.split(':').next().unwrap_or(without_user).to_lowercase();
    let joined = parts.join("/");
    joined.strip_suffix(".git").map(String::from).unwrap_or(joined)
}

/// The project's key, from its `origin` URL (any form of it) or, when it has none or it is a
/// folder on this machine, its first commit. None when it has neither.
pub fn key(origin: Option<&str>, first_commit: Option<&str>) -> Option<String> {
    let from_origin = origin.filter(|origin| !origin.starts_with("file:")).map(|origin| normalized(origin).to_lowercase());
    from_origin.filter(|key| !key.is_empty() && !key.starts_with(['/', '.', '~'])).or_else(|| first_commit.map(|commit| format!("commit/{commit}")))
}

/// Git's output in `worktree`, trimmed; none when it fails or says nothing. In the worktree's
/// sandbox: what its programs left in its git settings runs with no more reach than they had.
fn git(worktree: &str, arguments: &[&str], data: &Path) -> Option<String> {
    let arguments = ["-C", worktree].iter().chain(arguments).map(|part| part.to_string()).collect();
    let (executable, arguments) = crate::sandbox::wrap_command(worktree, "git".into(), arguments, None, data);
    let output = std::process::Command::new(executable).args(arguments).env("GIT_TERMINAL_PROMPT", "0").stdin(std::process::Stdio::null()).output().ok()?;
    let text = String::from_utf8_lossy(&output.stdout).trim().to_string();
    (output.status.success() && !text.is_empty()).then_some(text)
}

/// The worktree's project key, asking its git.
pub fn key_of(worktree: &str, data: &Path) -> Option<String> {
    // A project with several roots (merged histories) takes the smallest, as every clone does.
    let first = git(worktree, &["rev-list", "--max-parents=0", "HEAD"], data).and_then(|roots| roots.lines().min().map(String::from));
    key(git(worktree, &["remote", "get-url", "origin"], data).as_deref(), first.as_deref())
}

/// The key as a folder name: `/` is `+`, anything else not a letter, digit, `.`, `_` or `-` is `-`.
pub fn slug(key: &str) -> String {
    key.chars().map(|character| if character == '/' { '+' } else if is_slug_character(character) { character } else { '-' }).collect()
}

pub fn is_slug(text: &str) -> bool {
    !text.is_empty() && !text.starts_with('.') && text.chars().all(|character| character == '+' || is_slug_character(character))
}

fn is_slug_character(character: char) -> bool {
    character.is_ascii_alphanumeric() || "._-".contains(character)
}

/// The project's memory folder for the organization, made if needed. Refused when any folder
/// on the way from the data folder is a link: programs in a sandbox can write `organizations`,
/// and what they put there must not send the core's writes elsewhere.
// shortcut: checked, then written by path: a program could swap a folder for a link in between; open by descriptor if that matters.
fn folder(slug: &str, organization: Option<Uuid>, data: &Path) -> Result<PathBuf, String> {
    if !is_slug(slug) {
        return Err(format!("not a project memory folder: {slug:?}"));
    }
    let id = organization.unwrap_or(organization_home::DEFAULT_ID).lowercased();
    let mut at = data.to_path_buf();
    for part in ["organizations", &id, "memory", slug] {
        at.push(part);
        match std::fs::symlink_metadata(&at) {
            Ok(meta) if meta.is_dir() => {}
            Ok(_) => return Err(format!("{} isn't a folder", at.display())),
            Err(_) => std::fs::create_dir(&at).map_err(|error| format!("{}: {error}", at.display()))?,
        }
    }
    Ok(at)
}

/// The worktree's project memory folder, made if needed, with what Claude Code kept for the
/// worktree (and for its repository's main folder) under `claude_directory` (`~/.claude` when
/// none) merged in the first time. None when the worktree has no project key.
pub fn prepare(worktree: &str, organization: Option<Uuid>, claude_directory: Option<&Path>, data: &Path) -> Option<PathBuf> {
    let folder = folder(&slug(&key_of(worktree, data)?), organization, data).ok()?;
    let projects = claude_directory.map(Path::to_path_buf).unwrap_or_else(|| data_folder::home_directory().join(".claude")).join("projects");
    let mut roots = vec![worktree.to_string()];
    // Claude Code keeps a linked worktree's memory under its repository's main folder.
    if let Some(main) = git(worktree, &["rev-parse", "--path-format=absolute", "--git-common-dir"], data).and_then(|common| common.strip_suffix("/.git").map(String::from)) {
        roots.push(main);
    }
    roots.sort();
    roots.dedup();
    migrate(&roots.iter().map(|root| projects.join(escaped(root)).join("memory")).collect::<Vec<_>>(), &folder);
    Some(folder)
}

/// The name Claude Code gives a folder under its `projects`: every character that isn't an
/// ASCII letter or digit is `-` (per UTF-16 unit, as it counts them).
// shortcut: a path whose name passes 200 characters gets a hash in Claude Code; its memory isn't merged in.
fn escaped(path: &str) -> String {
    path.encode_utf16().map(|unit| if unit < 128 && (unit as u8).is_ascii_alphanumeric() { unit as u8 as char } else { '-' }).collect()
}

/// Merges each of `sources` into `folder` once: a source merged before (named in the memory
/// folder's `.merged`) is left alone, so a note an agent deleted since doesn't come back. The
/// sources stay as they were.
fn migrate(sources: &[PathBuf], folder: &Path) {
    let (Some(parent), Some(slug)) = (folder.parent(), folder.file_name()) else { return };
    let record = parent.join(".merged");
    let line = |source: &Path| format!("{} {}", slug.to_string_lossy(), source.display());
    let text = std::fs::read_to_string(&record).unwrap_or_default();
    let mut merged: Vec<String> = text.lines().map(String::from).collect();
    let fresh: Vec<&PathBuf> = sources.iter().filter(|source| !merged.contains(&line(source)) && source.is_dir()).collect();
    if fresh.is_empty() {
        return;
    }
    for source in &fresh {
        merge(&files(source), folder);
    }
    merged.extend(fresh.iter().map(|source| line(source)));
    let _ = std::fs::write(&record, merged.join("\n") + "\n");
}

fn milliseconds(time: SystemTime) -> i64 {
    time.duration_since(UNIX_EPOCH).map_or(0, |since| since.as_millis() as i64)
}

/// A name in the folder itself, not hidden (where this keeps its own files).
fn is_file_name(name: &str) -> bool {
    !name.is_empty() && !name.starts_with('.') && !name.contains(['/', '\0'])
}

/// The memory files in `folder`: its regular files (not links), not hidden ones, not larger
/// than `FILE_LIMIT`.
// shortcut: flat, as Claude Code keeps its memory; a subfolder neither travels nor merges.
pub fn files(folder: &Path) -> Vec<File> {
    let Ok(entries) = std::fs::read_dir(folder) else { return Vec::new() };
    let mut found: Vec<File> = entries.flatten().filter_map(|entry| {
        let name = entry.file_name().into_string().ok().filter(|name| is_file_name(name))?;
        let meta = entry.metadata().ok().filter(|meta| meta.file_type().is_file() && meta.len() as usize <= FILE_LIMIT)?;
        Some(File { name, modified: milliseconds(meta.modified().ok()?), data: Data(std::fs::read(entry.path()).ok()?) })
    }).collect();
    found.sort_by(|a, b| a.name.cmp(&b.name));
    found
}

/// Writes each of `files` into `folder` that it lacks or has older (last writer wins, by
/// modification time), keeping the file's time. Never deletes; a newer note stays. Returns how
/// many it wrote.
pub fn merge(files: &[File], folder: &Path) -> usize {
    let _ = std::fs::create_dir_all(folder);
    files.iter().filter(|file| is_file_name(&file.name) && file.data.0.len() <= FILE_LIMIT).filter(|file| {
        let target = folder.join(&file.name);
        let mine = std::fs::symlink_metadata(&target).ok().and_then(|meta| meta.modified().ok()).map(milliseconds);
        if mine.is_some_and(|mine| mine >= file.modified) {
            return false;
        }
        let temporary = folder.join(format!(".{}.{}", file.name, Uuid::new().lowercased()));
        let time = UNIX_EPOCH + Duration::from_millis(file.modified.max(0) as u64);
        // New, never through a link; renamed over the target, which replaces a link there.
        let written = std::fs::OpenOptions::new().write(true).create_new(true).open(&temporary).and_then(|mut handle| {
            handle.write_all(&file.data.0)?;
            handle.set_modified(time)
        });
        let done = written.and_then(|()| std::fs::rename(&temporary, &target)).is_ok();
        if !done {
            let _ = std::fs::remove_file(&temporary);
        }
        done
    }).count()
}

/// `agentboard memory export <organization> <worktree>`: the worktree's project folder name and
/// its memory files, as JSON.
pub fn export(organization: &str, worktree: &str) -> Result<String, String> {
    let organization = Uuid::parse(organization).ok_or("not an organization id")?;
    let data = data_folder::url();
    let slug = slug(&key_of(worktree, &data).ok_or("this worktree's project has no origin and no commit yet")?);
    let files = files(&folder(&slug, Some(organization), &data)?);
    serde_json::to_string(&Export { slug, files }).map_err(|error| error.to_string())
}

/// `agentboard memory import <organization> <slug>`, with `{"files":[…]}` as input: merges them
/// into that project's memory folder (and nowhere else), last writer wins.
pub fn import(organization: &str, slug: &str, input: &[u8]) -> Result<String, String> {
    let organization = Uuid::parse(organization).ok_or("not an organization id")?;
    let import: Import = serde_json::from_slice(input).map_err(|error| format!("not a memory import: {error}"))?;
    let written = merge(&import.files, &folder(slug, Some(organization), &data_folder::url())?);
    Ok(serde_json::json!({ "written": written }).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_way_of_writing_an_origin_is_one_key() {
        let key = |origin: &str| key(Some(origin), None).unwrap();
        assert_eq!(key("git@github.com:a/b.git"), "github.com/a/b");
        assert_eq!(key("https://github.com/a/b"), "github.com/a/b");
        assert_eq!(key("https://user:token@GitHub.com/A/B.git/"), "github.com/a/b");
        assert_eq!(key("ssh://git@github.com:22/a/b.git"), "github.com/a/b");
        // A folder on this machine isn't the project's: its first commit is.
        assert_eq!(super::key(Some("/Users/me/b"), Some("abc")).unwrap(), "commit/abc");
        assert_eq!(super::key(Some("file:///Users/me/b"), Some("abc")).unwrap(), "commit/abc");
        assert_eq!(super::key(None, None), None);
        assert_eq!(slug("github.com/a/b"), "github.com+a+b");
        assert!(is_slug("github.com+a+b") && !is_slug("..") && !is_slug("a/b") && !is_slug(""));
        assert_eq!(escaped("/Users/me/.x/b_c"), "-Users-me--x-b-c");
    }

    #[test]
    fn merging_keeps_the_newer_note() {
        let folder = std::env::temp_dir().join(format!("abmemory-{}", Uuid::new()));
        std::fs::create_dir_all(&folder).unwrap();
        let note = |name: &str, modified: i64, text: &str| File { name: name.into(), modified, data: Data(text.as_bytes().to_vec()) };
        assert_eq!(merge(&[note("MEMORY.md", 2_000_000, "newer"), note("topic.md", 1_000_000, "topic")], &folder), 2);
        assert_eq!(merge(&[note("MEMORY.md", 1_000_000, "older"), note("../escape.md", 3_000_000, "no"), note(".hidden", 3_000_000, "no")], &folder), 0);
        assert_eq!(std::fs::read_to_string(folder.join("MEMORY.md")).unwrap(), "newer");
        assert_eq!(merge(&[note("topic.md", 1_500_000, "topic, later")], &folder), 1);
        let found = files(&folder);
        assert_eq!(found.iter().map(|file| (file.name.as_str(), file.modified)).collect::<Vec<_>>(), [("MEMORY.md", 2_000_000), ("topic.md", 1_500_000)]);
        assert!(!folder.parent().unwrap().join("escape.md").exists());
        std::fs::remove_dir_all(&folder).unwrap();
    }
}
