//! Waiting for a process that isn't this one's child (`waitid` can't): the program a Swift core
//! handed over (see `core_takeover`), whose parent is gone and whose exit status is lost with it.

use std::time::{Duration, Instant};

/// Blocks until `pid` has exited (a zombie counts), or `timeout` passes (none: for as long as it
/// takes); whether it did. A pid that is already gone has exited.
pub fn wait_exit(pid: i32, timeout: Option<Duration>) -> bool {
    let deadline = timeout.map(|timeout| Instant::now() + timeout);
    if let Some(exited) = notified(pid, deadline) {
        return exited;
    }
    // shortcut: no pidfd or kqueue here (an old kernel): polls, a wake-up each 100 ms.
    while alive(pid) {
        if deadline.is_some_and(|deadline| Instant::now() >= deadline) {
            return false;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    true
}

/// Whether `pid` runs: a zombie (exited, not reaped by whoever started it) doesn't.
pub fn alive(pid: i32) -> bool {
    // SAFETY: signal 0 only checks that the process exists.
    if unsafe { libc::kill(pid, 0) } != 0 && std::io::Error::last_os_error().raw_os_error() != Some(libc::EPERM) {
        return false;
    }
    // Field 3 of /proc/<pid>/stat, after the command's closing parenthesis (Linux only).
    std::fs::read_to_string(format!("/proc/{pid}/stat")).ok().and_then(|stat| stat.rsplit_once(')').map(|(_, rest)| rest.trim_start().starts_with('Z'))) != Some(true)
}

fn remaining(deadline: Option<Instant>) -> Option<Duration> {
    deadline.map(|deadline| deadline.saturating_duration_since(Instant::now()))
}

/// Linux: a pidfd turns readable when the process exits. None when the kernel has none.
#[cfg(target_os = "linux")]
fn notified(pid: i32, deadline: Option<Instant>) -> Option<bool> {
    // SAFETY: pidfd_open takes a pid and flags and returns a new descriptor, closed below.
    let fd = unsafe { libc::syscall(libc::SYS_pidfd_open, pid, 0) } as i32;
    if fd < 0 {
        return (std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)).then_some(true);
    }
    let timeout = remaining(deadline).map_or(-1, |left| left.as_millis().min(i32::MAX as u128) as i32);
    let mut fds = [libc::pollfd { fd, events: libc::POLLIN, revents: 0 }];
    // SAFETY: `fds` is a live array of one pollfd; `fd` is closed once.
    let ready = unsafe {
        let ready = libc::poll(fds.as_mut_ptr(), 1, timeout);
        libc::close(fd);
        ready
    };
    Some(ready > 0)
}

/// macOS: a kqueue's `EVFILT_PROC` with `NOTE_EXIT`, as the Swift core watches adopted programs.
#[cfg(target_vendor = "apple")]
fn notified(pid: i32, deadline: Option<Instant>) -> Option<bool> {
    // SAFETY: a kqueue owned here and closed once; the kevent structs outlive their calls.
    unsafe {
        let queue = libc::kqueue();
        if queue < 0 {
            return None;
        }
        let change = libc::kevent { ident: pid as usize, filter: libc::EVFILT_PROC, flags: libc::EV_ADD | libc::EV_ONESHOT, fflags: libc::NOTE_EXIT, data: 0, udata: std::ptr::null_mut() };
        let mut event: libc::kevent = std::mem::zeroed();
        let wait = remaining(deadline).map(|left| libc::timespec { tv_sec: left.as_secs() as libc::time_t, tv_nsec: left.subsec_nanos() as _ });
        let got = libc::kevent(queue, &change, 1, &mut event, 1, wait.as_ref().map_or(std::ptr::null(), |wait| wait));
        let error = std::io::Error::last_os_error().raw_os_error();
        libc::close(queue);
        // Registering a pid that is gone fails with ESRCH, as an error on the call or as an event.
        let gone = (got < 0 && error == Some(libc::ESRCH)) || (got > 0 && event.flags & libc::EV_ERROR != 0 && event.data == libc::ESRCH as isize);
        if gone {
            Some(true)
        } else if got < 0 {
            None
        } else {
            Some(got > 0)
        }
    }
}

#[cfg(not(any(target_os = "linux", target_vendor = "apple")))]
fn notified(_pid: i32, _deadline: Option<Instant>) -> Option<bool> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::{Command, Stdio};

    /// A process that isn't this one's child: started by a shell that has already left.
    fn orphan() -> i32 {
        let output = Command::new("sh").arg("-c").arg("sleep 30 >/dev/null 2>&1 </dev/null & echo $!").stdout(Stdio::piped()).output().unwrap();
        String::from_utf8_lossy(&output.stdout).trim().parse().unwrap()
    }

    #[test]
    fn an_orphans_exit_is_noticed_and_a_running_one_times_out() {
        let pid = orphan();
        assert!(alive(pid));
        assert!(!wait_exit(pid, Some(Duration::from_millis(200))));
        // SAFETY: a signal to the process this test started.
        unsafe { libc::kill(pid, libc::SIGKILL) };
        assert!(wait_exit(pid, Some(Duration::from_secs(5))));
        // A pid nobody has: gone already.
        assert!(wait_exit(i32::MAX - 1, Some(Duration::from_millis(10))));
    }
}
