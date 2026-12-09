//! Updates a host's binary in place from the latest GitHub release: its `SHA256SUMS` must carry
//! a signature by the release key (`PUBLIC_KEY`; the private half is a GitHub secret, see
//! release.yml), name the release's version and hash the binary for this machine. The binary is
//! written beside the running one as `agentboard.new`, the running one kept as `agentboard.prev`,
//! and the new one renamed into place; the core then execs it (`Orchestrator::restart`).

use std::io::Read;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

const REPOSITORY: &str = "eduardotorresdev/agentboard";
/// The release key's ed25519 public half.
const PUBLIC_KEY: [u8; 32] = [0x7e, 0x03, 0x39, 0xb7, 0x1b, 0xbf, 0x46, 0xec, 0x5d, 0x15, 0x10, 0x37, 0x76, 0x08, 0xc7, 0x6b, 0x5d, 0x76, 0x8e, 0xcc, 0xf5, 0x22, 0xbf, 0x33, 0xa3, 0xe3, 0xb8, 0x3f, 0x97, 0x9f, 0xc4, 0x87];
const MAXIMUM_BINARY: u64 = 256 * 1024 * 1024;

/// The asset of this machine's binary.
fn asset() -> String {
    format!("agentboard-linux-{}", std::env::consts::ARCH)
}

/// What a verified `SHA256SUMS` says: the release's version and the hash of `asset`.
pub fn verified(sums: &[u8], signature: &[u8], key: &[u8; 32], asset: &str) -> Result<(String, String), String> {
    ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, key).verify(sums, signature).map_err(|_| "the release's SHA256SUMS isn't signed by the release key".to_string())?;
    let text = std::str::from_utf8(sums).map_err(|_| "SHA256SUMS isn't text")?;
    let version = text.lines().find_map(|line| line.strip_prefix("version ")).ok_or("SHA256SUMS names no version")?;
    let hash = text.lines().find_map(|line| line.strip_suffix(asset)?.strip_suffix("  ")).ok_or(format!("the release has no {asset}"))?;
    Ok((version.trim().to_string(), hash.to_string()))
}

/// `x.y.z` as numbers, for comparing.
fn parts(version: &str) -> Vec<u64> {
    version.trim_start_matches('v').split('.').map(|part| part.parse().unwrap_or(0)).collect()
}

/// Refuses the same version or an older one than `installed` (none when unknown).
pub fn newer(version: &str, installed: Option<&str>) -> Result<(), String> {
    match installed {
        Some(installed) if parts(version) <= parts(installed) => Err(format!("{installed} is installed, and the latest release is {version}: nothing to update")),
        _ => Ok(()),
    }
}

fn download(url: &str, limit: u64) -> Result<Vec<u8>, String> {
    let response = ureq::get(url).set("User-Agent", "agentboard").call().map_err(|error| format!("couldn't download {url}: {error}"))?;
    let mut bytes = Vec::new();
    response.into_reader().take(limit).read_to_end(&mut bytes).map_err(|error| format!("couldn't download {url}: {error}"))?;
    Ok(bytes)
}

/// Where the installed version is recorded (a binary doesn't know its release's).
fn version_file(executable: &Path) -> PathBuf {
    executable.with_file_name("agentboard.version")
}

/// The version recorded beside the running binary, when an update put it there.
pub fn installed() -> Option<String> {
    let executable = std::env::current_exe().ok()?;
    std::fs::read_to_string(version_file(&executable)).ok().map(|version| version.trim().to_string())
}

/// Downloads, verifies and installs the latest release over the running binary; returns its
/// version. The running process still runs the old one until it execs.
pub fn install_latest() -> Result<String, String> {
    if std::env::consts::OS != "linux" {
        return Err("updates are for Linux hosts".into());
    }
    let executable = std::env::current_exe().map_err(|error| format!("can't find this binary: {error}"))?;
    let base = format!("https://github.com/{REPOSITORY}/releases/latest/download");
    let sums = download(&format!("{base}/SHA256SUMS"), 64 * 1024)?;
    let signature = download(&format!("{base}/SHA256SUMS.sig"), 1024)?;
    let (version, hash) = verified(&sums, &signature, &PUBLIC_KEY, &asset())?;
    newer(&version, installed().as_deref())?;
    let binary = download(&format!("https://github.com/{REPOSITORY}/releases/download/v{version}/{}", asset()), MAXIMUM_BINARY)?;
    let actual: String = Sha256::digest(&binary).iter().map(|byte| format!("{byte:02x}")).collect();
    if actual != hash {
        return Err(format!("the downloaded {} doesn't match SHA256SUMS", asset()));
    }
    if std::fs::read(&executable).is_ok_and(|current| Sha256::digest(current).as_slice() == Sha256::digest(&binary).as_slice()) {
        let _ = std::fs::write(version_file(&executable), &version);
        return Err(format!("{version} is already installed"));
    }
    let new = executable.with_file_name("agentboard.new");
    let failed = |error: std::io::Error| format!("couldn't install beside {}: {error}", executable.display());
    std::fs::write(&new, &binary).map_err(failed)?;
    std::fs::set_permissions(&new, std::fs::Permissions::from_mode(0o755)).map_err(failed)?;
    std::fs::copy(&executable, executable.with_file_name("agentboard.prev")).map_err(failed)?;
    std::fs::rename(&new, &executable).map_err(failed)?;
    let _ = std::fs::write(version_file(&executable), &version);
    Ok(version)
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::signature::{Ed25519KeyPair, KeyPair};

    fn key() -> Ed25519KeyPair {
        let document = Ed25519KeyPair::generate_pkcs8(&ring::rand::SystemRandom::new()).unwrap();
        Ed25519KeyPair::from_pkcs8(document.as_ref()).unwrap()
    }

    #[test]
    fn only_sums_signed_by_the_release_key_are_believed() {
        let (signer, other) = (key(), key());
        let public: [u8; 32] = signer.public_key().as_ref().try_into().unwrap();
        let sums = b"version 0.3.3\nab12  agentboard-linux-x86_64\ncd34  agentboard-linux-aarch64\n";
        let signature = signer.sign(sums);
        assert_eq!(verified(sums, signature.as_ref(), &public, "agentboard-linux-aarch64"), Ok(("0.3.3".into(), "cd34".into())));
        assert!(verified(sums, other.sign(sums).as_ref(), &public, "agentboard-linux-x86_64").is_err());
        let mut tampered = sums.to_vec();
        tampered[9] = b'9';
        assert!(verified(&tampered, signature.as_ref(), &public, "agentboard-linux-x86_64").is_err());
        assert!(verified(sums, signature.as_ref(), &public, "agentboard-linux-riscv").unwrap_err().contains("no agentboard-linux-riscv"));
    }

    /// Signed as release.yml signs, with `openssl pkeyutl -sign -rawin` (a throwaway key).
    #[test]
    fn a_signature_made_by_openssl_is_believed() {
        let hex = |text: &str| (0..text.len()).step_by(2).map(|at| u8::from_str_radix(&text[at..at + 2], 16).unwrap()).collect::<Vec<u8>>();
        let public: [u8; 32] = hex("646f035a5ccbb9b03f893065df2d439ec4483ba87f659787e32e71abf2e91b5f").try_into().unwrap();
        let signature = hex("8d69e19a22b8e432d8642d69a126e060263c2a76fe70f12579eda30c3a9fee9f6b7b6cb6eff5e1f8a75bd0911626f8be0dd41bbda9e000c83ea1ea3272f1210f");
        let sums = b"version 0.3.3\nab12  agentboard-linux-x86_64\n";
        assert_eq!(verified(sums, &signature, &public, "agentboard-linux-x86_64"), Ok(("0.3.3".into(), "ab12".into())));
    }

    #[test]
    fn only_a_newer_version_is_installed() {
        assert!(newer("0.3.3", Some("0.3.2")).is_ok());
        assert!(newer("0.10.0", Some("0.9.9")).is_ok());
        assert!(newer("0.3.3", None).is_ok());
        assert!(newer("0.3.3", Some("0.3.3")).is_err());
        assert!(newer("0.3.2", Some("0.3.3")).is_err());
    }
}

/// `host_update`: an agent updates the host it runs on.
pub(crate) struct UpdateTools;

impl<'a> connections::ToolProvider<crate::orchestrator::Turn<'a>> for UpdateTools {
    fn tools(&self, _turn: &mut crate::orchestrator::Turn<'a>, _caller: connections::Uuid) -> Vec<connections::ToolDefinition> {
        vec![connections::ToolDefinition::with_schema(
            "host_update",
            "Updates this host's core to the latest release and restarts it in place: agents, runners and \
             terminals keep running. Tool calls still open when it restarts are answered with an error \
             saying to call them again.",
            serde_json::json!({"type": "object", "properties": {
                "wait": {"type": "integer", "description": "Seconds to let open tool calls finish before restarting (30 when left out)."},
            }}),
        )]
    }

    fn call(&mut self, turn: &mut crate::orchestrator::Turn<'a>, _name: &str, arguments: &serde_json::Map<String, serde_json::Value>, _caller: connections::Uuid, reply: connections::Reply) {
        let wait = std::time::Duration::from_secs(arguments.get("wait").and_then(serde_json::Value::as_u64).unwrap_or(30));
        let handle = turn.board.store.handle.clone();
        // Off the main loop: the download may take a while.
        std::thread::spawn(move || match install_latest() {
            Err(message) => reply.send(connections::ToolResult::error(message)),
            Ok(version) => {
                reply.send(connections::ToolResult::text(format!("Installed {version}. The core restarts once open tool calls finish (at most {} s); programs keep running.", wait.as_secs())));
                handle.post(move |orchestrator, _| orchestrator.restart(wait, Some(version)));
            }
        });
    }
}
