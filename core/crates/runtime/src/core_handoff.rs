//! How a core replaces its own binary without ending its programs: it stops reading every PTY,
//! writes this manifest, clears close-on-exec on the descriptors it names and execs the new
//! binary in the same process (`AGENTBOARD_RESUME` = the manifest's path). The programs stay its
//! children, so the new core waits for them as the old one did.

use std::os::fd::RawFd;

use serde::{Deserialize, Serialize};

use crate::agent_session::State;
use crate::core_protocol::Data;
use crate::Uuid;

/// Read by the new core to find the manifest.
pub const RESUME_VARIABLE: &str = "AGENTBOARD_RESUME";

#[derive(Debug, PartialEq, Serialize, Deserialize)]
pub struct Manifest {
    /// `VERSION` of the core that wrote it: a core that doesn't know it can't resume from it.
    pub version: u32,
    /// The lock file, still locked.
    pub lock: Option<RawFd>,
    /// The socket boards connect to, still listening.
    pub listener: RawFd,
    pub sessions: Vec<Session>,
    /// The core service's own state.
    pub service: serde_json::Value,
    /// The core service's own descriptors (the tool server's listener).
    #[serde(default)]
    pub service_descriptors: Vec<RawFd>,
}

#[derive(Debug, PartialEq, Serialize, Deserialize)]
pub struct Session {
    pub id: Uuid,
    pub pid: i32,
    /// Its PTY master; none for a session whose program ended (a Swift core hands those over too).
    #[serde(default)]
    pub fd: Option<RawFd>,
    pub state: State,
    /// How its program ended, when it did and it is known.
    #[serde(default)]
    pub exit_code: Option<i32>,
    pub snapshot: Data,
    /// Typed but not taken by the program yet.
    pub input: Data,
    pub cgroup: Option<String>,
}

impl Manifest {
    pub const VERSION: u32 = 1;

    /// Every descriptor the new core must inherit.
    pub fn descriptors(&self) -> Vec<RawFd> {
        self.lock.into_iter().chain([self.listener]).chain(self.sessions.iter().filter_map(|session| session.fd)).chain(self.service_descriptors.iter().copied()).collect()
    }

    pub fn read(path: &str) -> Result<Self, String> {
        let text = std::fs::read(path).map_err(|error| format!("can't read {path}: {}", crate::error_text(&error)))?;
        let manifest: Self = serde_json::from_slice(&text).map_err(|error| format!("{path} isn't a manifest: {error}"))?;
        if manifest.version != Self::VERSION {
            return Err(format!("{path} is version {}, this core reads {}", manifest.version, Self::VERSION));
        }
        Ok(manifest)
    }
}

/// Clears (or sets back) close-on-exec on `fd`.
pub(crate) fn inherit(fd: RawFd, inherited: bool) {
    // SAFETY: only reads and sets the descriptor's flags.
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFD);
        libc::fcntl(fd, libc::F_SETFD, if inherited { flags & !libc::FD_CLOEXEC } else { flags | libc::FD_CLOEXEC });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_manifest_reads_back_and_another_version_is_refused() {
        let manifest = Manifest {
            version: Manifest::VERSION,
            lock: Some(3),
            listener: 4,
            sessions: vec![Session { id: Uuid::new(), pid: 42, fd: Some(9), exit_code: None, state: State::Running, snapshot: Data(vec![1, 2, 3]), input: Data(b"ls\r".to_vec()), cgroup: Some("/sys/fs/cgroup/x/program-0".into()) }],
            service: serde_json::json!({"decisions": [1]}),
            service_descriptors: vec![11],
        };
        let path = std::env::temp_dir().join(format!("manifest-{}.json", Uuid::new()));
        let path = path.to_str().unwrap();
        std::fs::write(path, serde_json::to_vec(&manifest).unwrap()).unwrap();
        assert_eq!(Manifest::read(path).unwrap(), manifest);
        assert_eq!(manifest.descriptors(), vec![3, 4, 9, 11]);
        std::fs::write(path, serde_json::to_vec(&Manifest { version: 99, ..manifest }).unwrap()).unwrap();
        assert!(Manifest::read(path).unwrap_err().contains("version 99"));
        std::fs::remove_file(path).unwrap();
    }
}
