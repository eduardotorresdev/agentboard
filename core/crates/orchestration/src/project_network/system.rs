//! What the engine asks of the machine: finding programs, reading `/proc`, ending processes.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// Where the tools live when the service's `PATH` is short (systemd units often are).
const USUAL_DIRECTORIES: [&str; 6] = ["/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin"];

/// The path of program `name`: on `PATH`, else in the usual system folders.
pub(super) fn find_tool(name: &str) -> Option<PathBuf> {
    let path = std::env::var_os("PATH").unwrap_or_default();
    std::env::split_paths(&path)
        .chain(USUAL_DIRECTORIES.iter().map(PathBuf::from))
        .map(|directory| directory.join(name))
        .find(|candidate| is_executable(candidate))
}

/// `find_tool`, or the bare name for the system to look up (it then fails with its own message).
pub(super) fn tool_or_name(name: &str) -> String {
    find_tool(name).map(|path| path.to_string_lossy().into_owned()).unwrap_or_else(|| name.to_string())
}

fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path).is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
}

pub(super) fn now() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|elapsed| elapsed.as_secs() as i64).unwrap_or(0)
}

/// The process state `/proc/<pid>/stat` gives (`R`, `S`, `Z`, ...), when the process exists.
fn process_state(pid: u32) -> Option<char> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    // `pid (comm) S ...`: the name may hold spaces and parentheses, so count from the last one.
    stat.rsplit_once(')')?.1.trim_start().chars().next()
}

/// Whether `pid` is a live process (a zombie is not).
pub(super) fn is_running(pid: u32) -> bool {
    process_state(pid).is_some_and(|state| state != 'Z' && state != 'X')
}

pub(super) fn command_line(pid: u32) -> Vec<String> {
    std::fs::read(format!("/proc/{pid}/cmdline"))
        .map(|bytes| bytes.split(|&byte| byte == 0).filter(|part| !part.is_empty()).map(|part| String::from_utf8_lossy(part).into_owned()).collect())
        .unwrap_or_default()
}

/// Whether `pid`'s environment has `name=value` (readable for our own processes only).
pub(super) fn has_environment(pid: u32, name: &str, value: &str) -> bool {
    let wanted = format!("{name}={value}");
    std::fs::read(format!("/proc/{pid}/environ")).is_ok_and(|bytes| bytes.split(|&byte| byte == 0).any(|entry| entry == wanted.as_bytes()))
}

/// The program name of `command_line`'s first word (`/usr/bin/sleep` -> `sleep`).
fn program_name(arguments: &[String]) -> &str {
    arguments.first().map(|first| first.rsplit('/').next().unwrap_or(first)).unwrap_or("")
}

/// Whether `pid` is the holder `sleep infinity` (under `bwrap`) of the namespace in `folder`.
pub(super) fn is_holder(pid: u32, folder: &Path) -> bool {
    let line = command_line(pid);
    is_running(pid) && program_name(&line) == "sleep" && line.get(1).map(String::as_str) == Some("infinity") && has_environment(pid, super::FOLDER_VARIABLE, &folder.to_string_lossy())
}

/// Whether `pid` is a process named `name` (`pasta`, `openconnect`; pasta may add its CPU variant, `pasta.avx2`).
pub(super) fn is_named(pid: u32, name: &str) -> bool {
    is_running(pid) && std::fs::read_to_string(format!("/proc/{pid}/comm")).is_ok_and(|comm| comm.trim() == name || comm.trim().strip_prefix(name).is_some_and(|rest| rest.starts_with('.')))
}

pub(super) fn read_pid(file: &Path) -> Option<u32> {
    std::fs::read_to_string(file).ok()?.trim().parse().ok()
}

/// Ends `pid`: asks, waits a little, insists. Reaps it when it is our child.
pub(super) fn terminate(pid: u32) {
    // SAFETY: kill and waitpid only signal and reap the pid they are given.
    unsafe { libc::kill(pid as i32, libc::SIGTERM) };
    let deadline = Instant::now() + Duration::from_secs(2);
    while Instant::now() < deadline {
        reap(pid);
        if !is_running(pid) {
            return;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    // SAFETY: as above.
    unsafe { libc::kill(pid as i32, libc::SIGKILL) };
    std::thread::sleep(Duration::from_millis(50));
    reap(pid);
}

fn reap(pid: u32) {
    let mut status = 0;
    // SAFETY: WNOHANG on a pid that may not be our child just fails with ECHILD.
    unsafe { libc::waitpid(pid as i32, &mut status, libc::WNOHANG) };
}

/// The pids that live in the network namespace of `holder`, besides it: its descendants and
/// every process (of this user) whose `/proc/<pid>/ns/net` is the holder's. A server left
/// listening inside keeps the namespace alive after the holder is gone, so these end with it.
pub(super) fn namespace_members(holder: u32) -> Vec<u32> {
    use std::os::unix::fs::MetadataExt;
    let Some(ours) = namespace_id("self", "net") else { return Vec::new() };
    let Some(theirs) = namespace_id(&holder.to_string(), "net").filter(|id| *id != ours) else { return Vec::new() };
    // SAFETY: getuid only reads.
    let uid = unsafe { libc::getuid() };
    let me = std::process::id();
    let mut parents: std::collections::HashMap<u32, u32> = std::collections::HashMap::new();
    let mut members: Vec<u32> = Vec::new();
    let Ok(entries) = std::fs::read_dir("/proc") else { return Vec::new() };
    for pid in entries.flatten().filter_map(|entry| entry.file_name().to_str()?.parse::<u32>().ok()) {
        if let Some(parent) = parent_of(pid) {
            parents.insert(pid, parent);
        }
        if pid != holder && pid != me && std::fs::metadata(format!("/proc/{pid}")).is_ok_and(|meta| meta.uid() == uid) && namespace_id(&pid.to_string(), "net").as_deref() == Some(theirs.as_str()) {
            members.push(pid);
        }
    }
    // Descendants of the holder (they may have left the namespace, but were started by it).
    let mut frontier = vec![holder];
    while let Some(parent) = frontier.pop() {
        for (&pid, _) in parents.iter().filter(|(_, &up)| up == parent) {
            if pid != me && !members.contains(&pid) {
                members.push(pid);
                frontier.push(pid);
            }
        }
    }
    members
}

/// The processes whose parent is `pid`.
pub(super) fn children_of(pid: u32) -> Vec<u32> {
    let Ok(entries) = std::fs::read_dir("/proc") else { return Vec::new() };
    entries.flatten().filter_map(|entry| entry.file_name().to_str()?.parse::<u32>().ok()).filter(|&child| parent_of(child) == Some(pid)).collect()
}

pub(super) fn parent_of(pid: u32) -> Option<u32> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    stat.rsplit_once(')')?.1.split_whitespace().nth(1)?.parse().ok()
}

/// Ends all of `pids` together: asks, waits a little for the lot, insists on what is left.
pub(super) fn terminate_all(pids: &[u32]) {
    if pids.is_empty() {
        return;
    }
    for &pid in pids {
        // SAFETY: kill only signals the pid it is given.
        unsafe { libc::kill(pid as i32, libc::SIGTERM) };
    }
    let deadline = Instant::now() + Duration::from_secs(2);
    while Instant::now() < deadline {
        pids.iter().for_each(|&pid| reap(pid));
        if !pids.iter().any(|&pid| is_running(pid)) {
            return;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    for &pid in pids.iter().filter(|&&pid| is_running(pid)) {
        // SAFETY: as above.
        unsafe { libc::kill(pid as i32, libc::SIGKILL) };
    }
    std::thread::sleep(Duration::from_millis(50));
    pids.iter().for_each(|&pid| reap(pid));
}

/// The program the namespace runs for its helpers (`network-script`, `network-connect`,
/// `network-wait`): this one, or the one `AGENTBOARD_EXE` names (a test binary isn't it).
pub(super) fn helper_executable() -> Result<PathBuf, String> {
    if let Some(path) = std::env::var_os("AGENTBOARD_EXE").filter(|path| !path.is_empty()) {
        return Ok(PathBuf::from(path));
    }
    std::env::current_exe().map_err(|error| format!("Couldn't find the agentboard program: {error}"))
}

/// The link of a process's namespace (`net:[4026531840]`), to tell whether two share one.
pub(super) fn namespace_id(pid: &str, kind: &str) -> Option<String> {
    std::fs::read_link(format!("/proc/{pid}/ns/{kind}")).ok().map(|link| link.to_string_lossy().into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    // `/proc` is Linux's: project networks run nowhere else.
    #[cfg(target_os = "linux")]
    #[test]
    fn our_own_process_is_running_and_named() {
        let me = std::process::id();
        assert!(is_running(me));
        assert!(!command_line(me).is_empty());
        assert!(!is_holder(me, Path::new("/nowhere")));
        assert!(!is_running(u32::MAX - 1));
    }

    #[test]
    fn program_names_come_from_the_last_path_part() {
        assert_eq!(program_name(&["/usr/bin/sleep".to_string(), "infinity".to_string()]), "sleep");
        assert_eq!(program_name(&[]), "");
    }

    #[test]
    fn finding_a_tool_checks_the_usual_folders() {
        assert!(find_tool("sh").is_some());
        assert!(find_tool("no-such-tool-here").is_none());
    }
}
