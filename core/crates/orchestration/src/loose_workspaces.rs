//! Loose workspaces: plain folders of no project and no git, where agent cards run. Each core
//! keeps the ones on its own machine in the board's SQLite file (`loose_workspaces`), so the
//! Mac and the phone only ask (`workspace.*`, docs/bus.md).

use std::path::Path;

use rusqlite::{params, Connection, OptionalExtension};
use runtime::Uuid;

use crate::board_protocol::{IntentError, IntentWorkspace};

fn invalid(message: &str) -> IntentError {
    IntentError { code: "invalid".into(), message: message.into() }
}

fn failed(error: rusqlite::Error) -> IntentError {
    IntentError { code: "failed".into(), message: error.to_string() }
}

/// The board's database file, with the table ready.
pub fn open(data_folder: &Path) -> rusqlite::Result<Connection> {
    let _ = std::fs::create_dir_all(data_folder);
    let db = Connection::open(data_folder.join("agentboard.sqlite"))?;
    // The board has the same file open.
    db.busy_timeout(std::time::Duration::from_millis(3000))?;
    ensure(&db)?;
    Ok(db)
}

/// Makes the table, and adds `title` to one the board made without it (filled once from the
/// board's `worktree_aliases`, where titles lived before).
fn ensure(db: &Connection) -> rusqlite::Result<()> {
    db.execute_batch("CREATE TABLE IF NOT EXISTS loose_workspaces (path TEXT PRIMARY KEY, organization TEXT NOT NULL)")?;
    let has_title = db.prepare("SELECT 1 FROM pragma_table_info('loose_workspaces') WHERE name = 'title'")?.exists([])?;
    if has_title {
        return Ok(());
    }
    match db.execute("ALTER TABLE loose_workspaces ADD COLUMN title TEXT", []) {
        Ok(_) => {}
        // Another process (the board) added it first: it filled it too.
        Err(error) if error.to_string().contains("duplicate column name") => return Ok(()),
        Err(error) => return Err(error),
    }
    let aliases = db.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'worktree_aliases'")?.exists([])?;
    if aliases {
        db.execute(
            "UPDATE loose_workspaces SET title = (SELECT alias FROM worktree_aliases a WHERE a.path = loose_workspaces.path) WHERE title IS NULL",
            [],
        )?;
    }
    Ok(())
}

fn organization_of(text: &str) -> Result<String, IntentError> {
    Uuid::parse(text).map(|id| id.to_string()).ok_or_else(|| invalid("organization is not a UUID"))
}

/// Makes the folder `<home>/agentboard/workspaces/<UUID>` (a place the host sandbox lets a card use) and records it.
pub fn create(db: &Connection, home: &Path, organization: &str, title: Option<&str>) -> Result<IntentWorkspace, IntentError> {
    let organization = organization_of(organization)?;
    let folder = home.join("agentboard").join("workspaces").join(Uuid::new().to_string().to_uppercase());
    std::fs::create_dir_all(&folder).map_err(|error| IntentError { code: "failed".into(), message: error.to_string() })?;
    let path = folder.to_string_lossy().into_owned();
    let title = title.filter(|title| !title.is_empty()).map(str::to_owned);
    db.execute("INSERT INTO loose_workspaces (path, organization, title) VALUES (?1, ?2, ?3)", params![path, organization, title]).map_err(failed)?;
    Ok(IntentWorkspace { path, organization, title })
}

/// Every workspace, oldest first; those of `organization` when given. Missing folders stay (a volume may be unmounted).
pub fn list(db: &Connection, organization: Option<&str>) -> Result<Vec<IntentWorkspace>, IntentError> {
    let organization = organization.map(organization_of).transpose()?;
    let mut query = db.prepare("SELECT path, organization, title FROM loose_workspaces WHERE ?1 IS NULL OR organization = ?1 ORDER BY rowid").map_err(failed)?;
    let rows = query
        .query_map([organization], |row| Ok(IntentWorkspace { path: row.get(0)?, organization: row.get(1)?, title: row.get(2)? }))
        .map_err(failed)?;
    rows.collect::<rusqlite::Result<_>>().map_err(failed)
}

/// Forgets the workspace; its folder stays, so nothing an agent made is lost.
pub fn remove(db: &Connection, path: &str) -> rusqlite::Result<()> {
    db.execute("DELETE FROM loose_workspaces WHERE path = ?1", [path]).map(|_| ())
}

/// Sets the title; an empty one clears it.
pub fn rename(db: &Connection, path: &str, title: &str) -> Result<(), IntentError> {
    let known = db.query_row("SELECT 1 FROM loose_workspaces WHERE path = ?1", [path], |_| Ok(())).optional().map_err(failed)?;
    if known.is_none() {
        return Err(invalid("no such workspace"));
    }
    db.execute("UPDATE loose_workspaces SET title = ?2 WHERE path = ?1", params![path, Some(title).filter(|title| !title.is_empty())]).map_err(failed)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const A: &str = "00000000-0000-0000-0000-00000000000A";
    const B: &str = "00000000-0000-0000-0000-00000000000B";

    fn folder() -> std::path::PathBuf {
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
        let folder = std::env::temp_dir().join(format!("loose-{}-{nanos}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        folder
    }

    #[test]
    fn creates_lists_renames_and_removes_keeping_the_folder() {
        let home = folder();
        let db = open(&home.join("data")).unwrap();
        let one = create(&db, &home, A, Some("Notes")).unwrap();
        let two = create(&db, &home, B, None).unwrap();
        assert!(Path::new(&one.path).is_dir() && one.path.starts_with(home.join("agentboard/workspaces").to_str().unwrap()));
        assert_eq!(list(&db, None).unwrap(), vec![one.clone(), two.clone()]);
        assert_eq!(list(&db, Some(B)).unwrap(), vec![two.clone()]);
        assert_eq!(list(&db, Some("nope")).unwrap_err().code, "invalid");
        assert_eq!(create(&db, &home, "nope", None).unwrap_err().code, "invalid");

        rename(&db, &two.path, "Scratch").unwrap();
        assert_eq!(list(&db, Some(B)).unwrap()[0].title.as_deref(), Some("Scratch"));
        rename(&db, &two.path, "").unwrap();
        assert_eq!(list(&db, Some(B)).unwrap()[0].title, None);
        assert_eq!(rename(&db, "/nowhere", "x").unwrap_err().code, "invalid");

        remove(&db, &one.path).unwrap();
        remove(&db, "/nowhere").unwrap();
        assert_eq!(list(&db, None).unwrap(), vec![two]);
        assert!(Path::new(&one.path).is_dir());
    }

    #[test]
    fn a_table_the_board_made_gets_a_title_filled_from_its_aliases_once() {
        let data = folder();
        let board = Connection::open(data.join("agentboard.sqlite")).unwrap();
        board.execute_batch(&format!(
            "CREATE TABLE loose_workspaces (path TEXT PRIMARY KEY, organization TEXT NOT NULL, host TEXT);
             CREATE TABLE worktree_aliases (path TEXT PRIMARY KEY, alias TEXT NOT NULL);
             INSERT INTO loose_workspaces (path, organization) VALUES ('/w/1', '{A}'), ('/w/2', '{A}');
             INSERT INTO worktree_aliases VALUES ('/w/1', 'Old title');"
        )).unwrap();
        let db = open(&data).unwrap();
        let listed = list(&db, Some(A)).unwrap();
        assert_eq!(listed.iter().map(|w| w.title.as_deref()).collect::<Vec<_>>(), vec![Some("Old title"), None]);
        // A second open doesn't fill again: a title cleared since stays cleared.
        rename(&db, "/w/1", "").unwrap();
        let db = open(&data).unwrap();
        assert_eq!(list(&db, None).unwrap()[0].title, None);
        assert_eq!(create(&db, &data, A, Some("New")).unwrap().title.as_deref(), Some("New"));
    }
}
