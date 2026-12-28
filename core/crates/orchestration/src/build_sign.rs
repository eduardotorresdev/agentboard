//! `build.sign` (docs/mac-build.md): exports a signed `.ipa` from an archive with the App Store
//! Connect key, which Xcode uses for cloud-managed certificates and profiles.

use std::fs;
use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;

use serde_json::Value;

pub use crate::board_protocol::AppStoreKey;
use crate::board_protocol::{BuildArtifact, IntentArgs, IntentError, IntentProgress, IntentResult};

/// On a host: where the vault puts the key, inside the data folder, which agents' sandboxes hide.
/// On the Mac the app reads it from its Keychain and sends it with `build.sign`.
pub const KEY_FILE: &str = "secrets/app-store-connect.json";
const NO_KEY: &str = "Add an App Store Connect key in Settings.";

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

/// A host's key, from `<data folder>/secrets/` (the vault puts it there).
pub fn load_key(data_folder: &Path) -> Result<AppStoreKey, IntentError> {
    parse_key(&fs::read_to_string(data_folder.join(KEY_FILE)).map_err(|_| failed(NO_KEY))?)
}

fn parse_key(text: &str) -> Result<AppStoreKey, IntentError> {
    checked_key(serde_json::from_str(text.trim()).map_err(|_| failed(NO_KEY))?)
}

fn checked_key(key: AppStoreKey) -> Result<AppStoreKey, IntentError> {
    let blank = [&key.key_id, &key.issuer_id, &key.team_id, &key.p8].iter().any(|part| part.trim().is_empty());
    if blank {
        return Err(failed(NO_KEY));
    }
    Ok(key)
}

/// A private 0700 folder under `<data>/secrets/tmp/`, removed with what's in it when dropped, so
/// the key never outlives the call, failures included, and never sits in a shared temp folder.
struct PrivateDir(PathBuf);

impl PrivateDir {
    fn create(data_folder: &Path, name: &str) -> Result<Self, IntentError> {
        let parent = data_folder.join("secrets/tmp");
        let could_not = |error: std::io::Error| failed(format!("Could not make a private folder in {}: {error}", parent.display()));
        fs::DirBuilder::new().recursive(true).mode(0o700).create(&parent).map_err(could_not)?;
        let path = parent.join(name);
        let _ = fs::remove_dir_all(&path);
        fs::DirBuilder::new().mode(0o700).create(&path).map_err(could_not)?;
        Ok(PrivateDir(path))
    }

    fn write(&self, name: &str, bytes: &[u8]) -> Result<PathBuf, IntentError> {
        let path = self.0.join(name);
        let mut file = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path).map_err(|error| failed(format!("Could not write {}: {error}", path.display())))?;
        file.write_all(bytes).map_err(|error| failed(format!("Could not write {}: {error}", path.display())))?;
        Ok(path)
    }
}

impl Drop for PrivateDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

pub fn perform(args: &IntentArgs, data_folder: &Path, progress: &dyn Fn(IntentProgress)) -> Result<IntentResult, IntentError> {
    let id = checked_id(&args.id, "id")?;
    // `mac_build` lists the archive as `<build id>/App.xcarchive`; either names it.
    let named = args.archive.as_deref().map(|archive| archive.strip_suffix("/App.xcarchive").unwrap_or(archive).to_string());
    let archive_id = checked_id(&named, "archive")?;
    let owner = crate::mac_build::owner(args)?;
    let given = args.method.as_deref().unwrap_or_default();
    let method = export_method(given).ok_or_else(|| invalid(format!("“{given}” isn't a signing method: development, ad-hoc or app-store.")))?;
    let outputs = data_folder.join("build-outputs");
    let archive = outputs.join(archive_id).join("App.xcarchive");
    if fs::symlink_metadata(&archive).is_err() {
        return Err(invalid(format!("No archive “{archive_id}” on this Mac.")));
    }
    // The build wrote its output folder, so the archive and the owner file may be links it left.
    let own = outputs.canonicalize().map(|outputs| outputs.join(archive_id)).is_ok_and(|folder| contained(&archive, &folder));
    if !own || built_for(&outputs.join(archive_id).join("owner")).as_deref() != Some(owner) {
        return Err(invalid("That archive belongs to another machine."));
    }
    // The Mac's key comes with the intent, from the app's Keychain; a host keeps its own.
    let key = match &args.app_store_key {
        Some(key) => checked_key(key.clone())?,
        None if cfg!(target_os = "macos") => return Err(failed(NO_KEY)),
        None => load_key(data_folder)?,
    };
    let export = outputs.join(id);
    fs::create_dir_all(&export).map_err(|error| failed(format!("Could not make {}: {error}", export.display())))?;

    let private = PrivateDir::create(data_folder, &format!("sign-{id}-{}", std::process::id()))?;
    let key_file = private.write("key.p8", key.p8.as_bytes())?;
    let plist = private.write("options.plist", export_options(method, &key.team_id).as_bytes())?;
    let command = command(&archive, &export, &plist, &key_file, &key);

    // shortcut: output arrives as progress after the run, not live; stream it if signing gets slow.
    let output = Command::new(&command[0]).args(&command[1..]).output().map_err(|error| failed(format!("Could not run xcodebuild: {error}")))?;
    drop(private);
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

/// `archive` is a real folder at `folder/App.xcarchive`, and no link inside it resolves outside it.
fn contained(archive: &Path, folder: &Path) -> bool {
    fn inside(path: &Path, root: &Path) -> bool {
        let Ok(meta) = fs::symlink_metadata(path) else { return false };
        if meta.file_type().is_symlink() {
            return path.canonicalize().is_ok_and(|real| real.starts_with(root));
        }
        !meta.is_dir() || fs::read_dir(path).is_ok_and(|entries| entries.into_iter().all(|entry| entry.is_ok_and(|entry| inside(&entry.path(), root))))
    }
    let root = folder.join("App.xcarchive");
    fs::symlink_metadata(archive).is_ok_and(|meta| meta.is_dir()) && archive.canonicalize().is_ok_and(|real| real == root) && inside(archive, &root)
}

/// Who an archive was built for, from the owner file `build.run` wrote: a plain file of at most
/// 64 bytes, opened without following a link and never waiting on a pipe. None means `local`:
/// built before owners, by this Mac's own agents.
fn built_for(file: &Path) -> Option<String> {
    use std::io::Read;
    let opened = match fs::OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(file) {
        Ok(opened) => opened,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Some("local".into()),
        Err(_) => return None,
    };
    let mut text = String::new();
    (opened.metadata().ok()?.is_file() && opened.take(65).read_to_string(&mut text).is_ok() && text.len() <= 64).then(|| text.trim().to_string())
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

    #[test]
    fn build_sign_key_debug_is_redacted() {
        let args = IntentArgs { app_store_key: Some(key()), ..Default::default() };
        let printed = format!("{args:?} {:?}", key());
        assert!(!printed.contains("secret") && !printed.contains("KEY123") && !printed.contains("issuer-uuid"), "{printed}");
    }

    #[test]
    fn build_sign_private_dir_is_0700_and_goes_away() {
        use std::os::unix::fs::PermissionsExt;
        let root = folder("private");
        let dir = PrivateDir::create(&root, "sign-x").unwrap();
        let file = dir.write("key.p8", b"secret").unwrap();
        assert_eq!(fs::metadata(&dir.0).unwrap().permissions().mode() & 0o777, 0o700);
        assert_eq!(fs::metadata(root.join("secrets/tmp")).unwrap().permissions().mode() & 0o777, 0o700);
        assert_eq!(fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
        let path = dir.0.clone();
        drop(dir);
        assert!(!path.exists());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn build_sign_intent_key_is_checked() {
        let root = folder("intentkey");
        let blank = AppStoreKey { p8: " ".into(), ..key() };
        let args = IntentArgs { id: Some("s1".into()), archive: Some("a1".into()), method: Some("app-store".into()), owner: Some("local".into()), app_store_key: Some(blank), ..Default::default() };
        assert_eq!(perform(&args, &root, &|_| {}).unwrap_err().message, NO_KEY);
        if cfg!(target_os = "macos") {
            let args = IntentArgs { app_store_key: None, ..args };
            assert_eq!(perform(&args, &root, &|_| {}).unwrap_err().message, NO_KEY);
        }
        let _ = fs::remove_dir_all(&root);
    }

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
        for (id, archive) in [("s1", "../a1"), ("../x", "a1"), ("s1", "a/1"), ("s1", "../a1/App.xcarchive"), ("", "a1")] {
            let args = IntentArgs { id: Some(id.into()), archive: Some(archive.into()), method: Some("app-store".into()), ..Default::default() };
            assert_eq!(perform(&args, &root, &|_| {}).unwrap_err().code, "invalid", "{id} {archive}");
        }
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn build_sign_takes_only_its_owners_archive() {
        let root = folder("owner");
        // A blank key stops the call right after the owner check, before xcodebuild.
        let sign_as = |archive: &str, owner: Option<&str>| {
            let args = IntentArgs { id: Some("s1".into()), archive: Some(archive.into()), method: Some("app-store".into()), owner: owner.map(String::from), app_store_key: Some(AppStoreKey { p8: " ".into(), ..key() }), ..Default::default() };
            perform(&args, &root, &|_| {}).unwrap_err()
        };
        let sign = |owner: Option<&str>| sign_as("a1", owner);
        // No owner file: built before owners, on this Mac.
        assert_eq!(sign(Some("local")).message, NO_KEY);
        assert_eq!(sign_as("a1/App.xcarchive", Some("local")).message, NO_KEY, "the id as mac_build lists it");
        assert_eq!(sign(Some("host-b")).message, "That archive belongs to another machine.");
        fs::write(root.join("build-outputs/a1/owner"), "host-a").unwrap();
        assert_eq!(sign(Some("host-a")).message, NO_KEY);
        assert_eq!(sign(Some("host-b")).message, "That archive belongs to another machine.");
        assert_eq!(sign(Some("local")).message, "That archive belongs to another machine.");
        for bad in [None, Some("Host-A"), Some("a/b")] {
            assert_eq!(sign(bad).code, "invalid", "{bad:?}");
        }
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn build_sign_refuses_links_and_odd_owner_files_the_build_could_leave() {
        use std::os::unix::fs::symlink;
        let root = folder("links");
        let (output, archive) = (root.join("build-outputs/a1"), root.join("build-outputs/a1/App.xcarchive"));
        let sign = |owner: &str| {
            let args = IntentArgs { id: Some("s1".into()), archive: Some("a1".into()), method: Some("app-store".into()), owner: Some(owner.into()), app_store_key: Some(AppStoreKey { p8: " ".into(), ..key() }), ..Default::default() };
            perform(&args, &root, &|_| {}).unwrap_err().message
        };
        let another = "That archive belongs to another machine.";
        // A relative link that stays inside the archive is the archive's own.
        fs::create_dir_all(archive.join("Products/Applications")).unwrap();
        fs::write(archive.join("Info.plist"), "plist").unwrap();
        symlink("../../Info.plist", archive.join("Products/Applications/info")).unwrap();
        assert_eq!(sign("local"), NO_KEY);
        // A link out of it, to a file or up to its folder.
        fs::write(root.join("secret"), "key").unwrap();
        symlink(root.join("secret"), archive.join("Products/secret")).unwrap();
        assert_eq!(sign("local"), another);
        fs::remove_file(archive.join("Products/secret")).unwrap();
        symlink("../..", archive.join("Products/up")).unwrap();
        assert_eq!(sign("local"), another);
        fs::remove_file(archive.join("Products/up")).unwrap();
        assert_eq!(sign("local"), NO_KEY);
        // The archive itself a link to another build's archive.
        fs::create_dir_all(root.join("build-outputs/b2/App.xcarchive")).unwrap();
        fs::rename(&archive, root.join("kept.xcarchive")).unwrap();
        symlink(root.join("build-outputs/b2/App.xcarchive"), &archive).unwrap();
        assert_eq!(sign("local"), another);
        fs::remove_file(&archive).unwrap();
        fs::rename(root.join("kept.xcarchive"), &archive).unwrap();
        // The owner file as a link, even one to a file that says the right owner, or to nothing.
        let owner = output.join("owner");
        fs::write(root.join("says-local"), "local").unwrap();
        symlink(root.join("says-local"), &owner).unwrap();
        assert_eq!(sign("local"), another);
        fs::remove_file(&owner).unwrap();
        symlink(root.join("nothing"), &owner).unwrap();
        assert_eq!(sign("local"), another);
        fs::remove_file(&owner).unwrap();
        // At most 64 bytes.
        let long = "a".repeat(64);
        fs::write(&owner, &long).unwrap();
        assert_eq!(sign(&long), NO_KEY);
        fs::write(&owner, format!("{long}a")).unwrap();
        assert_eq!(sign(&long), another);
        fs::remove_file(&owner).unwrap();
        // A pipe is refused at once, not waited on.
        let path = std::ffi::CString::new(owner.to_string_lossy().into_owned()).unwrap();
        assert_eq!(unsafe { libc::mkfifo(path.as_ptr(), 0o644) }, 0);
        assert_eq!(sign("local"), another);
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
