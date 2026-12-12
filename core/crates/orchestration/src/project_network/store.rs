//! What a host keeps about project networks: `<data folder>/networks.db` (profiles and which
//! project uses what) and, apart, one 0600 file per profile's secret.

use std::path::{Path, PathBuf};

use rusqlite::{params, Connection, OptionalExtension};
use serde::de::DeserializeOwned;
use serde::Serialize;

use super::{NetworkMode, ProjectNetwork, VpnProfile, VpnSecret};

/// Schema steps; `PRAGMA user_version` says how many have run. Only ever append.
pub(super) const MIGRATIONS: &[&str] = &[
    "CREATE TABLE vpn_profiles(
        id TEXT PRIMARY KEY, name TEXT NOT NULL, server TEXT NOT NULL, protocol TEXT NOT NULL,
        username TEXT, auth TEXT NOT NULL, updated INTEGER NOT NULL);
     CREATE TABLE project_networks(
        key TEXT PRIMARY KEY, repository TEXT, mode TEXT NOT NULL, profile TEXT, updated INTEGER NOT NULL);",
];

pub(super) fn migrate(connection: &Connection) -> rusqlite::Result<()> {
    let version: i64 = connection.query_row("PRAGMA user_version", [], |row| row.get(0))?;
    for (index, step) in MIGRATIONS.iter().enumerate().skip(version.max(0) as usize) {
        let transaction = connection.unchecked_transaction()?;
        transaction.execute_batch(step)?;
        transaction.execute_batch(&format!("PRAGMA user_version = {}", index + 1))?;
        transaction.commit()?;
    }
    Ok(())
}

/// A profile id becomes a file name: letters, digits, `.`, `_` and `-`, not starting with a dot.
pub(super) fn valid_profile_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && !id.starts_with('.') && id.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
}

pub(super) const PROTOCOLS: [&str; 8] = ["anyconnect", "gp", "pulse", "nc", "fortinet", "array", "f5", "openvpn"];

pub(super) fn validate_profile(profile: &VpnProfile) -> Result<(), String> {
    if !valid_profile_id(&profile.id) {
        return Err(format!("\"{}\" can't be a VPN profile id: use letters, digits, dots, dashes and underscores.", profile.id));
    }
    let server = profile.server.trim();
    // For `openvpn` the server is only a label: the remotes are in the imported config.
    if profile.protocol == "openvpn" {
        if server.is_empty() || server.chars().count() > 255 || server.chars().any(char::is_control) {
            return Err("The VPN server name is empty, too long or has control characters.".to_string());
        }
    } else if server.is_empty() || server.starts_with('-') || server.chars().any(char::is_whitespace) {
        return Err("The VPN server is not a valid address.".to_string());
    }
    if !PROTOCOLS.contains(&profile.protocol.as_str()) {
        return Err(format!("The VPN protocol \"{}\" isn't supported (use one of {}).", profile.protocol, PROTOCOLS.join(", ")));
    }
    Ok(())
}

fn word<T: Serialize>(value: &T) -> String {
    serde_json::to_value(value).ok().and_then(|value| value.as_str().map(String::from)).unwrap_or_default()
}

fn from_word<T: DeserializeOwned>(text: &str) -> Option<T> {
    serde_json::from_value(serde_json::Value::String(text.to_string())).ok()
}

/// One row of `project_networks`.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Row {
    pub key: String,
    pub repository: Option<String>,
    pub network: ProjectNetwork,
}

pub(super) struct Store {
    folder: PathBuf,
}

impl Store {
    pub fn new(data_folder: &Path) -> Store {
        Store { folder: data_folder.to_path_buf() }
    }

    fn database(&self) -> PathBuf {
        self.folder.join("networks.db")
    }

    /// The database, made and migrated when `create`; `None` when it isn't there and shouldn't be.
    fn open(&self, create: bool) -> Result<Option<Connection>, String> {
        let file = self.database();
        if !create && !file.exists() {
            return Ok(None);
        }
        if create {
            std::fs::create_dir_all(&self.folder).map_err(|error| format!("Couldn't create the data folder: {error}"))?;
        }
        let connection = Connection::open(&file).map_err(|error| format!("Couldn't open the network database: {error}"))?;
        connection.busy_timeout(std::time::Duration::from_secs(5)).map_err(|error| error.to_string())?;
        migrate(&connection).map_err(|error| format!("Couldn't prepare the network database: {error}"))?;
        Ok(Some(connection))
    }

    pub fn profile(&self, id: &str) -> Result<Option<VpnProfile>, String> {
        let Some(connection) = self.open(false)? else { return Ok(None) };
        connection
            .query_row("SELECT id, name, server, protocol, username, auth FROM vpn_profiles WHERE id = ?1", [id], |row| {
                let auth: String = row.get(5)?;
                Ok(from_word(&auth).map(|auth| VpnProfile { id: row.get(0).unwrap_or_default(), name: row.get(1).unwrap_or_default(), server: row.get(2).unwrap_or_default(), protocol: row.get(3).unwrap_or_default(), username: row.get(4).unwrap_or_default(), auth }))
            })
            .optional()
            .map(Option::flatten)
            .map_err(|error| error.to_string())
    }

    pub fn put_profile(&self, profile: &VpnProfile) -> Result<(), String> {
        let connection = self.open(true)?.ok_or("no database")?;
        connection
            .execute(
                "INSERT INTO vpn_profiles(id, name, server, protocol, username, auth, updated) VALUES(?1,?2,?3,?4,?5,?6,?7)
                 ON CONFLICT(id) DO UPDATE SET name=?2, server=?3, protocol=?4, username=?5, auth=?6, updated=?7",
                params![profile.id, profile.name, profile.server.trim(), profile.protocol, profile.username, word(&profile.auth), super::system::now()],
            )
            .map(|_| ())
            .map_err(|error| error.to_string())
    }

    /// Removes the profile; the keys of the projects that used it.
    pub fn delete_profile(&self, id: &str) -> Result<Vec<String>, String> {
        let Some(connection) = self.open(false)? else { return Ok(Vec::new()) };
        connection.execute("DELETE FROM vpn_profiles WHERE id = ?1", [id]).map_err(|error| error.to_string())?;
        Ok(self.rows()?.into_iter().filter(|row| row.network.profile.as_deref() == Some(id)).map(|row| row.key).collect())
    }

    pub fn rows(&self) -> Result<Vec<Row>, String> {
        let Some(connection) = self.open(false)? else { return Ok(Vec::new()) };
        let mut statement = connection.prepare("SELECT key, repository, mode, profile FROM project_networks ORDER BY key").map_err(|error| error.to_string())?;
        let rows = statement
            .query_map([], |row| {
                let mode: String = row.get(2)?;
                Ok((row.get::<_, String>(0)?, row.get::<_, Option<String>>(1)?, mode, row.get::<_, Option<String>>(3)?))
            })
            .map_err(|error| error.to_string())?;
        Ok(rows.flatten().filter_map(|(key, repository, mode, profile)| Some(Row { key, repository, network: ProjectNetwork { mode: from_word::<NetworkMode>(&mode)?, profile } })).collect())
    }

    pub fn row(&self, key: &str) -> Result<Option<Row>, String> {
        Ok(self.rows()?.into_iter().find(|row| row.key == key))
    }

    /// Records the project's network; the clone's folder stays what it was when none is given.
    pub fn put_project(&self, key: &str, repository: Option<&Path>, network: &ProjectNetwork) -> Result<(), String> {
        let connection = self.open(true)?.ok_or("no database")?;
        let repository = repository.map(|path| path.to_string_lossy().into_owned());
        connection
            .execute(
                "INSERT INTO project_networks(key, repository, mode, profile, updated) VALUES(?1,?2,?3,?4,?5)
                 ON CONFLICT(key) DO UPDATE SET repository=COALESCE(?2, repository), mode=?3, profile=?4, updated=?5",
                params![key, repository, word(&network.mode), network.profile, super::system::now()],
            )
            .map(|_| ())
            .map_err(|error| error.to_string())
    }

    fn secrets(&self) -> PathBuf {
        self.folder.join("networks").join("secrets")
    }

    fn secret_file(&self, id: &str) -> Result<PathBuf, String> {
        if !valid_profile_id(id) {
            return Err(format!("\"{id}\" is not a valid VPN profile id."));
        }
        Ok(self.secrets().join(format!("{id}.json")))
    }

    pub fn secret(&self, id: &str) -> Result<Option<VpnSecret>, String> {
        let file = self.secret_file(id)?;
        match std::fs::read(&file) {
            Ok(bytes) => serde_json::from_slice(&bytes).map(Some).map_err(|error| format!("The secret of VPN profile {id} is unreadable: {error}")),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(format!("Couldn't read the secret of VPN profile {id}: {error}")),
        }
    }

    /// Writes the secret as a 0600 file in 0700 folders, replacing the old one whole.
    pub fn put_secret(&self, id: &str, secret: &VpnSecret) -> Result<(), String> {
        use std::io::Write;
        use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
        let file = self.secret_file(id)?;
        let folder = self.secrets();
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&folder).map_err(|error| format!("Couldn't create the secrets folder: {error}"))?;
        for directory in [folder.parent().unwrap_or(&folder), &folder] {
            let _ = std::fs::set_permissions(directory, std::fs::Permissions::from_mode(0o700));
        }
        let temporary = folder.join(format!(".{id}.{}.tmp", std::process::id()));
        let bytes = serde_json::to_vec(secret).map_err(|error| error.to_string())?;
        let written = std::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&temporary).and_then(|mut handle| handle.write_all(&bytes));
        if let Err(error) = written.and_then(|_| std::fs::set_permissions(&temporary, std::fs::Permissions::from_mode(0o600))).and_then(|_| std::fs::rename(&temporary, &file)) {
            let _ = std::fs::remove_file(&temporary);
            return Err(format!("Couldn't save the secret of VPN profile {id}: {error}"));
        }
        Ok(())
    }

    pub fn delete_secret(&self, id: &str) -> Result<(), String> {
        match std::fs::remove_file(self.secret_file(id)?) {
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => Err(error.to_string()),
            _ => Ok(()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::project_network::VpnAuth;
    use std::os::unix::fs::PermissionsExt;

    fn scratch(name: &str) -> PathBuf {
        let folder = std::env::temp_dir().join(format!("pn-store-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        folder
    }

    fn profile(id: &str) -> VpnProfile {
        VpnProfile { id: id.into(), name: "Office".into(), server: "vpn.example.com".into(), protocol: "anyconnect".into(), username: Some("me".into()), auth: VpnAuth::Totp }
    }

    #[test]
    fn migrations_run_once_and_record_the_version() {
        let connection = Connection::open_in_memory().unwrap();
        migrate(&connection).unwrap();
        migrate(&connection).unwrap();
        let version: i64 = connection.query_row("PRAGMA user_version", [], |row| row.get(0)).unwrap();
        assert_eq!(version as usize, MIGRATIONS.len());
        connection.execute("INSERT INTO project_networks(key, mode, updated) VALUES('k','host',0)", []).unwrap();
        // A database from the future's version is left alone.
        connection.execute_batch(&format!("PRAGMA user_version = {}", MIGRATIONS.len() + 3)).unwrap();
        migrate(&connection).unwrap();
    }

    #[test]
    fn profile_ids_are_safe_file_names() {
        for good in ["office", "Office-2", "a.b_c"] {
            assert!(valid_profile_id(good), "{good}");
        }
        for bad in ["", ".hidden", "..", "a/b", "a b", "../x", "é", &"x".repeat(65)] {
            assert!(!valid_profile_id(bad), "{bad}");
        }
        let mut hostile = profile("ok");
        hostile.server = "--script=evil".into();
        assert!(validate_profile(&hostile).is_err());
        hostile.server = "vpn.example.com".into();
        hostile.protocol = "telnet".into();
        assert!(validate_profile(&hostile).is_err());
        assert!(validate_profile(&profile("ok")).is_ok());
    }

    #[test]
    fn an_openvpn_server_is_just_a_label() {
        let mut label = profile("ovpn");
        label.protocol = "openvpn".into();
        label.server = "Office VPN (work).ovpn".into();
        assert!(validate_profile(&label).is_ok());
        label.server = "bad\u{7}name".into();
        assert!(validate_profile(&label).is_err());
        label.server = "x".repeat(256);
        assert!(validate_profile(&label).is_err());
        label.server = "  ".into();
        assert!(validate_profile(&label).is_err());
        label.protocol = "anyconnect".into();
        label.server = "Office VPN".into();
        assert!(validate_profile(&label).is_err(), "openconnect keeps the strict rule");
    }

    #[test]
    fn profiles_and_projects_round_trip() {
        let folder = scratch("rows");
        let store = Store::new(&folder);
        assert_eq!(store.profile("office").unwrap(), None);
        assert!(!folder.join("networks.db").exists(), "reading doesn't create the database");
        store.put_profile(&profile("office")).unwrap();
        assert_eq!(store.profile("office").unwrap(), Some(profile("office")));
        let vpn = ProjectNetwork { mode: NetworkMode::Vpn, profile: Some("office".into()) };
        store.put_project("github.com/a/b", Some(Path::new("/h/agentboard/projects/b")), &vpn).unwrap();
        store.put_project("github.com/a/b", None, &vpn).unwrap();
        let row = store.row("github.com/a/b").unwrap().unwrap();
        assert_eq!(row.repository.as_deref(), Some("/h/agentboard/projects/b"));
        assert_eq!(row.network, vpn);
        assert_eq!(store.delete_profile("office").unwrap(), vec!["github.com/a/b".to_string()]);
        assert_eq!(store.profile("office").unwrap(), None);
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn secrets_are_private_files() {
        let folder = scratch("secrets");
        let store = Store::new(&folder);
        let secret = VpnSecret { secret: Some("hunter2".into()), totp: Some("JBSWY3DPEHPK3PXP".into()), config: None };
        store.put_secret("office", &secret).unwrap();
        store.put_secret("office", &secret).unwrap();
        let mode = |path: &Path| std::fs::metadata(path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode(&folder.join("networks/secrets/office.json")), 0o600);
        assert_eq!(mode(&folder.join("networks/secrets")), 0o700);
        assert_eq!(mode(&folder.join("networks")), 0o700);
        assert_eq!(store.secret("office").unwrap(), Some(secret));
        assert!(store.put_secret("../escape", &VpnSecret::default()).is_err());
        store.delete_secret("office").unwrap();
        store.delete_secret("office").unwrap();
        assert_eq!(store.secret("office").unwrap(), None);
        let _ = std::fs::remove_dir_all(folder);
    }
}
