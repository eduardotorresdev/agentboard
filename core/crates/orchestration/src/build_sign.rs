//! `build.sign` (docs/mac-build.md): exports a signed `.ipa` from an archive with the App Store
//! Connect key, which Xcode uses for cloud-managed certificates and profiles.

use std::fs;
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde::Deserialize;
use serde_json::Value;

use crate::board_protocol::{BuildArtifact, IntentArgs, IntentError, IntentProgress, IntentResult};

/// On a host: where the vault puts the key, inside the data folder, which agents' sandboxes hide.
pub const KEY_FILE: &str = "secrets/app-store-connect.json";
/// On the Mac: the Keychain item the app saves the key in (a generic password).
pub const KEYCHAIN_SERVICE: &str = "AgentBoard App Store Connect";
pub const KEYCHAIN_ACCOUNT: &str = "app-store-connect";
const NO_KEY: &str = "Add an App Store Connect key in Settings.";

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppStoreKey {
    pub key_id: String,
    pub issuer_id: String,
    pub team_id: String,
    /// The `.p8` contents.
    pub p8: String,
}

fn invalid(message: impl Into<String>) -> IntentError {
    IntentError { code: "invalid".into(), message: message.into() }
}

fn failed(message: impl Into<String>) -> IntentError {
    IntentError { code: "failed".into(), message: message.into() }
}

/// Letters, digits, `-` and `_` only: an id names a folder under build-outputs, never a path.
fn checked_id<'a>(value: &'a Option<String>, name: &str) -> Result<&'a str, IntentError> {
    let id = value.as_deref().ok_or_else(|| invalid(format!("“{name}” is missing.")))?;
    let fine = !id.is_empty() && id.len() <= 128 && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_');
    fine.then_some(id).ok_or_else(|| invalid(format!("“{id}” isn't a valid {name}.")))
}

/// The plist's `method`, as Xcode 15.3 and later name them (the old names are deprecated).
pub fn export_method(method: &str) -> Option<&'static str> {
    match method {
        "development" => Some("debugging"),
        "ad-hoc" => Some("release-testing"),
        "app-store" => Some("app-store-connect"),
        _ => None,
    }
}

pub fn export_options(method: &str, team: &str) -> String {
    let escape = |text: &str| text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;");
    format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\">\n<dict>\n\t<key>method</key>\n\t<string>{}</string>\n\t<key>teamID</key>\n\t<string>{}</string>\n\t<key>signingStyle</key>\n\t<string>automatic</string>\n</dict>\n</plist>\n",
        escape(method),
        escape(team)
    )
}

pub fn command(archive: &Path, export: &Path, plist: &Path, key_path: &Path, key: &AppStoreKey) -> Vec<String> {
    let path = |path: &Path| path.to_string_lossy().into_owned();
    vec![
        "xcodebuild".into(),
        "-exportArchive".into(),
        "-archivePath".into(),
        path(archive),
        "-exportPath".into(),
        path(export),
        "-exportOptionsPlist".into(),
        path(plist),
        "-allowProvisioningUpdates".into(),
        "-authenticationKeyPath".into(),
        path(key_path),
        "-authenticationKeyID".into(),
        key.key_id.clone(),
        "-authenticationKeyIssuerID".into(),
        key.issuer_id.clone(),
    ]
}

/// The key: from the Keychain on macOS, from `<data folder>/secrets/` elsewhere.
pub fn load_key(data_folder: &Path) -> Result<AppStoreKey, IntentError> {
    let text = if cfg!(target_os = "macos") {
        let output = Command::new("security").args(["find-generic-password", "-w", "-s", KEYCHAIN_SERVICE, "-a", KEYCHAIN_ACCOUNT]).output().map_err(|_| failed(NO_KEY))?;
        output.status.success().then(|| String::from_utf8_lossy(&output.stdout).into_owned()).ok_or_else(|| failed(NO_KEY))?
    } else {
        fs::read_to_string(data_folder.join(KEY_FILE)).map_err(|_| failed(NO_KEY))?
    };
    parse_key(&text)
}

fn parse_key(text: &str) -> Result<AppStoreKey, IntentError> {
    let key: AppStoreKey = serde_json::from_str(text.trim()).map_err(|_| failed(NO_KEY))?;
    let blank = [&key.key_id, &key.issuer_id, &key.team_id, &key.p8].iter().any(|part| part.trim().is_empty());
    if blank {
        return Err(failed(NO_KEY));
    }
    Ok(key)
}

/// A file removed when dropped, so the key never outlives the call, failures included.
struct TempFile(PathBuf);

impl TempFile {
    fn create(path: PathBuf, bytes: &[u8]) -> Result<Self, IntentError> {
        let _ = fs::remove_file(&path);
        let mut file = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path).map_err(|error| failed(format!("Could not write {}: {error}", path.display())))?;
        let guard = TempFile(path);
        file.write_all(bytes).map_err(|error| failed(format!("Could not write {}: {error}", guard.0.display())))?;
        Ok(guard)
    }
}

impl Drop for TempFile {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

pub fn perform(args: &IntentArgs, data_folder: &Path, progress: &dyn Fn(IntentProgress)) -> Result<IntentResult, IntentError> {
    let id = checked_id(&args.id, "id")?;
    let archive_id = checked_id(&args.archive, "archive")?;
    let given = args.method.as_deref().unwrap_or_default();
    let method = export_method(given).ok_or_else(|| invalid(format!("“{given}” isn't a signing method: development, ad-hoc or app-store.")))?;
    let outputs = data_folder.join("build-outputs");
    let archive = outputs.join(archive_id).join("App.xcarchive");
    if !archive.is_dir() {
        return Err(invalid(format!("No archive “{archive_id}” on this Mac.")));
    }
    let key = load_key(data_folder)?;
    let export = outputs.join(id);
    fs::create_dir_all(&export).map_err(|error| failed(format!("Could not make {}: {error}", export.display())))?;

    let unique = format!("agentboard-sign-{id}-{}", std::process::id());
    let temp = std::env::temp_dir();
    let key_file = TempFile::create(temp.join(format!("{unique}.p8")), key.p8.as_bytes())?;
    let plist = TempFile::create(temp.join(format!("{unique}.plist")), export_options(method, &key.team_id).as_bytes())?;
    let command = command(&archive, &export, &plist.0, &key_file.0, &key);

    // shortcut: output arrives as progress after the run, not live; stream it if signing gets slow.
    let output = Command::new(&command[0]).args(&command[1..]).output().map_err(|error| failed(format!("Could not run xcodebuild: {error}")))?;
    drop((key_file, plist));
    let log = format!("{}{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
    log.lines().for_each(|line| progress(IntentProgress { step: "sign".into(), share: None, line: Some(line.into()) }));

    let artifacts: Vec<BuildArtifact> = fs::read_dir(&export)
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "ipa"))
        .map(|path| BuildArtifact { id: id.into(), kind: "ipa".into(), size: fs::metadata(&path).map(|meta| meta.len() as i64).unwrap_or(0), path: path.to_string_lossy().into_owned() })
        .collect();
    let (identity, profiles) = summary(&export.join("DistributionSummary.plist"), &log);
    Ok(IntentResult {
        id: Some(id.into()),
        exit: Some(output.status.code().unwrap_or(-1) as i64),
        artifacts: Some(artifacts),
        command: Some(command),
        identity,
        profiles: Some(profiles),
        ..Default::default()
    })
}

/// The identity and profiles used, from the export's summary, else from xcodebuild's log.
fn summary(plist: &Path, log: &str) -> (Option<String>, Vec<String>) {
    let json = Command::new("plutil").args(["-convert", "json", "-o", "-"]).arg(plist).output().ok().and_then(|out| serde_json::from_slice::<Value>(&out.stdout).ok());
    let (mut identity, mut profiles) = (None, Vec::new());
    if let Some(json) = json {
        walk(&json, &mut identity, &mut profiles);
    }
    if identity.is_none() {
        identity = log.lines().find_map(|line| line.trim().strip_prefix("Signing Identity:").map(|rest| rest.trim().trim_matches('"').to_string()));
    }
    (identity, profiles)
}

fn walk(value: &Value, identity: &mut Option<String>, profiles: &mut Vec<String>) {
    match value {
        Value::Object(map) => {
            if identity.is_none() {
                *identity = map.get("certificate").and_then(|cert| cert.get("type")).and_then(Value::as_str).map(String::from);
            }
            if let Some(name) = map.get("profile").and_then(|profile| profile.get("name")).and_then(Value::as_str) {
                if !profiles.iter().any(|known| known == name) {
                    profiles.push(name.into());
                }
            }
            map.values().for_each(|inner| walk(inner, identity, profiles));
        }
        Value::Array(items) => items.iter().for_each(|inner| walk(inner, identity, profiles)),
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key() -> AppStoreKey {
        AppStoreKey { key_id: "KEY123".into(), issuer_id: "issuer-uuid".into(), team_id: "TEAM42".into(), p8: "-----BEGIN PRIVATE KEY-----\nsecret".into() }
    }

    #[test]
    fn build_sign_plist_per_method() {
        for (given, expected) in [("development", "debugging"), ("ad-hoc", "release-testing"), ("app-store", "app-store-connect")] {
            let plist = export_options(export_method(given).unwrap(), "TEAM42");
            assert!(plist.contains(&format!("<key>method</key>\n\t<string>{expected}</string>")), "{plist}");
            assert!(plist.contains("<key>teamID</key>\n\t<string>TEAM42</string>"));
            assert!(plist.contains("<key>signingStyle</key>\n\t<string>automatic</string>"));
        }
        assert_eq!(export_method("enterprise"), None);
    }

    #[test]
    fn build_sign_argument_list_names_the_key_file_not_its_contents() {
        let args = command(Path::new("/d/build-outputs/a1/App.xcarchive"), Path::new("/d/build-outputs/s1"), Path::new("/t/o.plist"), Path::new("/t/k.p8"), &key());
        assert_eq!(
            args,
            [
                "xcodebuild", "-exportArchive", "-archivePath", "/d/build-outputs/a1/App.xcarchive", "-exportPath", "/d/build-outputs/s1", "-exportOptionsPlist", "/t/o.plist",
                "-allowProvisioningUpdates", "-authenticationKeyPath", "/t/k.p8", "-authenticationKeyID", "KEY123", "-authenticationKeyIssuerID", "issuer-uuid",
            ]
        );
        assert!(!args.iter().any(|arg| arg.contains("secret")));
    }

    fn folder(name: &str) -> PathBuf {
        let path = std::env::temp_dir().join(format!("build-sign-test-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(path.join("build-outputs/a1/App.xcarchive")).unwrap();
        path
    }

    #[test]
    fn build_sign_missing_or_blank_key_asks_for_one() {
        assert_eq!(parse_key("").err().unwrap().message, NO_KEY);
        assert_eq!(parse_key(r#"{"keyId":"","issuerId":"i","teamId":"t","p8":"p"}"#).err().unwrap().message, NO_KEY);
        assert_eq!(parse_key("{\"keyId\":\"k\",\"issuerId\":\"i\",\"teamId\":\"t\",\"p8\":\"p\"}\n").unwrap().key_id, "k");
    }

    #[test]
    fn build_sign_key_lives_outside_agent_reach() {
        assert_eq!(KEY_FILE, "secrets/app-store-connect.json");
        assert!(!KEY_FILE.contains(".claude"));
    }

    #[cfg(not(target_os = "macos"))]
    #[test]
    fn build_sign_host_reads_the_key_from_the_data_folder() {
        let root = folder("hostkey");
        assert_eq!(load_key(&root).err().unwrap().message, NO_KEY);
        fs::create_dir_all(root.join("secrets")).unwrap();
        fs::write(root.join(KEY_FILE), r#"{"keyId":"k","issuerId":"i","teamId":"t","p8":"p"}"#).unwrap();
        assert_eq!(load_key(&root).unwrap().key_id, "k");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn build_sign_rejects_traversal_ids() {
        let root = folder("ids");
        for (id, archive) in [("s1", "../a1"), ("../x", "a1"), ("s1", "a/1"), ("", "a1")] {
            let args = IntentArgs { id: Some(id.into()), archive: Some(archive.into()), method: Some("app-store".into()), ..Default::default() };
            assert_eq!(perform(&args, &root, &|_| {}).unwrap_err().code, "invalid", "{id} {archive}");
        }
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn build_sign_summary_walks_nested_binaries() {
        let json: Value = serde_json::json!({"App.ipa": [{"certificate": {"type": "Apple Distribution"}, "profile": {"name": "iOS Team Store Provisioning Profile: com.x"},
            "embeddedBinaries": [{"profile": {"name": "Widget profile"}}]}]});
        let (mut identity, mut profiles) = (None, vec![]);
        walk(&json, &mut identity, &mut profiles);
        assert_eq!(identity.as_deref(), Some("Apple Distribution"));
        assert_eq!(profiles, ["iOS Team Store Provisioning Profile: com.x", "Widget profile"]);
    }
}
