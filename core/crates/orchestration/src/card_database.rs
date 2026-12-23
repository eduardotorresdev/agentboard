use std::collections::HashSet;
use std::path::Path;

use rusqlite::types::ValueRef;
use rusqlite::{params, Connection as Sqlite, Row};
use serde::Deserialize;

use connections::{Connection, Rect, Side, Size, Uuid};

use crate::cards::{AgentRecord, RunnerSpec};
use crate::event_source::EventSourceRecord;
use crate::image_card::ImageRecord;
use crate::chat::{ChatMessage, ChatRecord};
use crate::file_tree::FileTreeRecord;
use crate::post_it::PostItRecord;
use crate::sketch::SketchItem;

pub type Result<T> = rusqlite::Result<T>;

/// The cards and the lines between elements, in the board's SQLite file. Only the core writes
/// these tables; the board keeps the rest of the file (projects, browsers…). The same file,
/// schema and column encodings as the Swift core's, so a data folder serves either.
pub struct CardDatabase {
    db: Sqlite,
}

/// Text as `sqlite3_column_text` gives it: none for NULL, and a number as its text.
fn text(row: &Row, column: usize) -> Option<String> {
    match row.get_ref(column).ok()? {
        ValueRef::Null => None,
        ValueRef::Text(text) | ValueRef::Blob(text) => Some(String::from_utf8_lossy(text).into_owned()),
        ValueRef::Integer(number) => Some(number.to_string()),
        ValueRef::Real(number) => Some(number.to_string()),
    }
}

/// A number as `sqlite3_column_double` gives it; none for NULL.
fn real(row: &Row, column: usize) -> Option<f64> {
    match row.get_ref(column).ok()? {
        ValueRef::Real(number) => Some(number),
        ValueRef::Integer(number) => Some(number as f64),
        ValueRef::Text(text) => Some(std::str::from_utf8(text).ok().and_then(|text| text.parse().ok()).unwrap_or(0.0)),
        _ => None,
    }
}

fn uuid(row: &Row, column: usize) -> Option<Uuid> {
    text(row, column).as_deref().and_then(Uuid::parse)
}

/// The frame in columns `first` to `first + 3`: x, y, width, height.
fn frame(row: &Row, first: usize) -> Rect {
    let value = |offset| real(row, first + offset).unwrap_or(0.0);
    Rect::new(value(0), value(1), value(2), value(3))
}

impl CardDatabase {
    pub fn open(path: &Path) -> Result<Self> {
        if let Some(folder) = path.parent() {
            let _ = std::fs::create_dir_all(folder);
        }
        let database = Self { db: Sqlite::open(path)? };
        // The board has the same file open.
        database.db.busy_timeout(std::time::Duration::from_millis(3000))?;
        database.db.execute_batch(
            "CREATE TABLE IF NOT EXISTS agents (
                id TEXT PRIMARY KEY,
                worktree TEXT NOT NULL,
                kind TEXT NOT NULL,
                x REAL NOT NULL, y REAL NOT NULL,
                width REAL NOT NULL, height REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS connections (
                id TEXT PRIMARY KEY,
                a TEXT NOT NULL,
                b TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS postits (
                id TEXT PRIMARY KEY,
                worktree TEXT NOT NULL,
                name TEXT NOT NULL,
                x REAL NOT NULL, y REAL NOT NULL,
                width REAL NOT NULL, height REAL NOT NULL,
                text TEXT NOT NULL,
                editor TEXT,
                editor_name TEXT NOT NULL,
                edited REAL
            );
            CREATE TABLE IF NOT EXISTS images (
                id TEXT PRIMARY KEY,
                worktree TEXT NOT NULL,
                name TEXT NOT NULL,
                x REAL NOT NULL, y REAL NOT NULL,
                width REAL NOT NULL, height REAL NOT NULL,
                file TEXT NOT NULL,
                pixel_width REAL NOT NULL, pixel_height REAL NOT NULL,
                organization TEXT
            );
            CREATE TABLE IF NOT EXISTS filetrees (
                id TEXT PRIMARY KEY,
                worktree TEXT NOT NULL,
                name TEXT NOT NULL,
                x REAL NOT NULL, y REAL NOT NULL,
                width REAL NOT NULL, height REAL NOT NULL,
                organization TEXT
            );
            CREATE TABLE IF NOT EXISTS chatcards (
                id TEXT PRIMARY KEY,
                data BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS chatmessages (
                id TEXT PRIMARY KEY,
                chat TEXT NOT NULL,
                agent TEXT NOT NULL,
                time REAL NOT NULL,
                data BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS eventsources (
                id TEXT PRIMARY KEY,
                data BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS sketches (
                id TEXT PRIMARY KEY,
                worktree TEXT NOT NULL,
                kind TEXT NOT NULL,
                points TEXT NOT NULL,
                color TEXT NOT NULL,
                width REAL NOT NULL,
                text TEXT NOT NULL,
                z REAL NOT NULL,
                organization TEXT,
                rotation REAL,
                fill TEXT,
                dash TEXT,
                start_id TEXT,
                end_id TEXT,
                group_id TEXT,
                locked INTEGER
            )",
        )?;
        // Before migrating notes blocks, which saves post-its with it.
        database.add_columns("postits", "organization", "ALTER TABLE postits ADD COLUMN organization TEXT")?;
        database.migrate_notes_blocks()?;
        // Videos share the images table; a picture has no duration.
        database.add_columns("images", "duration", "ALTER TABLE images ADD COLUMN duration REAL")?;
        // A gallery's pictures under the top one, as JSON.
        database.add_columns("images", "stack", "ALTER TABLE images ADD COLUMN stack TEXT")?;
        database.add_columns("agents", "name", "ALTER TABLE agents ADD COLUMN name TEXT")?;
        // Runner cards: what they run, where, and the agent that started them.
        database.add_columns("agents", "command", "ALTER TABLE agents ADD COLUMN command TEXT; ALTER TABLE agents ADD COLUMN directory TEXT; ALTER TABLE agents ADD COLUMN owner TEXT")?;
        database.add_columns("agents", "organization", "ALTER TABLE agents ADD COLUMN organization TEXT")?;
        database.add_columns("agents", "orchestrates", "ALTER TABLE agents ADD COLUMN orchestrates INTEGER")?;
        database.add_columns("agents", "conversation", "ALTER TABLE agents ADD COLUMN conversation TEXT")?;
        database.add_columns("connections", "a_side", "ALTER TABLE connections ADD COLUMN a_side INTEGER; ALTER TABLE connections ADD COLUMN b_side INTEGER")?;
        // The cable ties a line passes through, as JSON.
        database.add_columns("connections", "ties", "ALTER TABLE connections ADD COLUMN ties TEXT")?;
        Ok(database)
    }

    /// Runs `sql` when `table` has no `column` yet.
    fn add_columns(&self, table: &str, column: &str, sql: &str) -> Result<()> {
        if self.columns(table)?.contains(column) {
            return Ok(());
        }
        match self.db.execute_batch(sql) {
            // Another process (the board, another core) may add it between the check and here; that is success too.
            Err(error) if error.to_string().contains("duplicate column") => Ok(()),
            done => done,
        }
    }

    fn columns(&self, table: &str) -> Result<HashSet<String>> {
        let mut statement = self.db.prepare(&format!("PRAGMA table_info({table})"))?;
        let names = statement.query_map([], |row| row.get::<_, String>(1))?;
        names.collect()
    }

    /// Every row of `sql` that `read` makes a record of; one it can't read is left out.
    fn rows<T>(&self, sql: &str, read: impl Fn(&Row) -> Option<T>) -> Result<Vec<T>> {
        let mut statement = self.db.prepare(sql)?;
        let mut rows = statement.query([])?;
        let mut result = Vec::new();
        while let Some(row) = rows.next()? {
            result.extend(read(row));
        }
        Ok(result)
    }

    pub fn agents(&self) -> Result<Vec<AgentRecord>> {
        self.rows("SELECT id, worktree, kind, x, y, width, height, name, command, directory, owner, organization, orchestrates, conversation FROM agents ORDER BY rowid", |row| {
            let worktree = text(row, 1)?;
            let runner = text(row, 8).map(|command| RunnerSpec { command, directory: text(row, 9).unwrap_or_else(|| worktree.clone()), owner: uuid(row, 10) });
            Some(AgentRecord {
                id: uuid(row, 0)?,
                provider_id: text(row, 2)?,
                name: text(row, 7).unwrap_or_default(),
                frame: frame(row, 3),
                runner,
                organization: uuid(row, 11),
                orchestrates: real(row, 12).map(|flag| flag != 0.0),
                conversation: uuid(row, 13),
                worktree,
            })
        })
    }

    pub fn save_agent(&self, agent: &AgentRecord) -> Result<()> {
        let runner = agent.runner.as_ref();
        self.db.execute(
            "INSERT OR REPLACE INTO agents (id, worktree, kind, x, y, width, height, name, command, directory, owner, organization, orchestrates, conversation)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            params![
                agent.id.to_string(),
                agent.worktree,
                agent.provider_id,
                agent.frame.min_x(),
                agent.frame.min_y(),
                agent.frame.width(),
                agent.frame.height(),
                agent.name,
                runner.map(|runner| &runner.command),
                runner.map(|runner| &runner.directory),
                runner.and_then(|runner| runner.owner).map(|owner| owner.to_string()),
                agent.organization.map(|organization| organization.to_string()),
                agent.orchestrates.map(i32::from),
                agent.conversation.map(|conversation| conversation.to_string()),
            ],
        )?;
        Ok(())
    }

    pub fn delete_agent(&self, id: Uuid) -> Result<()> {
        self.db.execute("DELETE FROM agents WHERE id = ?", [id.to_string()]).map(|_| ())
    }

    /// Post-its, in the order they were added.
    pub fn post_its(&self) -> Result<Vec<PostItRecord>> {
        self.rows("SELECT id, worktree, name, x, y, width, height, text, editor, editor_name, edited, organization FROM postits ORDER BY rowid", |row| {
            Some(PostItRecord {
                id: uuid(row, 0)?,
                worktree: text(row, 1)?,
                name: text(row, 2)?,
                frame: frame(row, 3),
                text: text(row, 7)?,
                editor: uuid(row, 8),
                editor_name: text(row, 9)?,
                edited: real(row, 10),
                organization: uuid(row, 11),
            })
        })
    }

    pub fn save_post_it(&self, post_it: &PostItRecord) -> Result<()> {
        self.db.execute(
            "INSERT OR REPLACE INTO postits (id, worktree, name, x, y, width, height, text, editor, editor_name, edited, organization)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            params![
                post_it.id.to_string(),
                post_it.worktree,
                post_it.name,
                post_it.frame.min_x(),
                post_it.frame.min_y(),
                post_it.frame.width(),
                post_it.frame.height(),
                post_it.text,
                post_it.editor.map(|editor| editor.to_string()),
                post_it.editor_name,
                post_it.edited,
                post_it.organization.map(|organization| organization.to_string()),
            ],
        )?;
        Ok(())
    }

    pub fn delete_post_it(&self, id: Uuid) -> Result<()> {
        self.db.execute("DELETE FROM postits WHERE id = ?", [id.to_string()]).map(|_| ())
    }

    /// Sketch items, in the order they were drawn. `points` is JSON: `[[x, y], …]`.
    pub fn sketches(&self) -> Result<Vec<SketchItem>> {
        self.rows("SELECT id, worktree, kind, points, color, width, text, z, organization, rotation, fill, dash, start_id, end_id, group_id, locked FROM sketches ORDER BY rowid", |row| {
            Some(SketchItem {
                id: uuid(row, 0)?,
                worktree: text(row, 1)?,
                kind: serde_json::from_value(serde_json::Value::String(text(row, 2)?)).ok()?,
                points: serde_json::from_str(&text(row, 3)?).ok()?,
                color: text(row, 4)?,
                width: real(row, 5)?,
                text: text(row, 6)?,
                z: real(row, 7)?,
                organization: uuid(row, 8),
                rotation: real(row, 9),
                fill: text(row, 10),
                dash: text(row, 11),
                start: uuid(row, 12),
                end: uuid(row, 13),
                group: uuid(row, 14),
                locked: real(row, 15).map(|locked| locked != 0.0),
            })
        })
    }

    pub fn save_sketch(&self, item: &SketchItem) -> Result<()> {
        let points = serde_json::to_string(&item.points).unwrap_or_else(|_| "[]".to_string());
        self.db.execute(
            "INSERT OR REPLACE INTO sketches (id, worktree, kind, points, color, width, text, z, organization, rotation, fill, dash, start_id, end_id, group_id, locked)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            params![
                item.id.to_string(),
                item.worktree,
                item.kind.name(),
                points,
                item.color,
                item.width,
                item.text,
                item.z,
                item.organization.map(|id| id.to_string()),
                item.rotation,
                item.fill,
                item.dash,
                item.start.map(|id| id.to_string()),
                item.end.map(|id| id.to_string()),
                item.group.map(|id| id.to_string()),
                item.locked.map(i64::from),
            ],
        )?;
        Ok(())
    }

    pub fn delete_sketch(&self, id: Uuid) -> Result<()> {
        self.db.execute("DELETE FROM sketches WHERE id = ?", [id.to_string()]).map(|_| ())
    }

    /// File tree cards, in the order they were added.
    pub fn file_trees(&self) -> Result<Vec<FileTreeRecord>> {
        self.rows("SELECT id, worktree, name, x, y, width, height, organization FROM filetrees ORDER BY rowid", |row| {
            Some(FileTreeRecord { id: uuid(row, 0)?, worktree: text(row, 1)?, name: text(row, 2)?, frame: frame(row, 3), organization: uuid(row, 7) })
        })
    }

    pub fn save_file_tree(&self, tree: &FileTreeRecord) -> Result<()> {
        self.db
            .execute(
                "INSERT OR REPLACE INTO filetrees (id, worktree, name, x, y, width, height, organization) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                params![
                    tree.id.to_string(),
                    tree.worktree,
                    tree.name,
                    tree.frame.min_x(),
                    tree.frame.min_y(),
                    tree.frame.width(),
                    tree.frame.height(),
                    tree.organization.map(|organization| organization.to_string()),
                ],
            )
            .map(|_| ())
    }

    pub fn delete_file_tree(&self, id: Uuid) -> Result<()> {
        self.db.execute("DELETE FROM filetrees WHERE id = ?", [id.to_string()]).map(|_| ())
    }

    /// Chat cards, in the order they were added; each is its JSON.
    pub fn chats(&self) -> Result<Vec<ChatRecord>> {
        self.rows("SELECT data FROM chatcards ORDER BY rowid", |row| serde_json::from_str(&text(row, 0)?).ok())
    }

    pub fn save_chat(&self, chat: &ChatRecord) -> Result<()> {
        let data = serde_json::to_vec(chat).unwrap_or_default();
        self.db.execute("INSERT OR REPLACE INTO chatcards (id, data) VALUES (?, ?)", params![chat.id.to_string(), data]).map(|_| ())
    }

    /// Forgets the chat and its messages.
    pub fn delete_chat(&self, id: Uuid) -> Result<()> {
        self.db.execute("DELETE FROM chatmessages WHERE chat = ?", [id.to_string()])?;
        self.db.execute("DELETE FROM chatcards WHERE id = ?", [id.to_string()]).map(|_| ())
    }

    /// Every chat's messages, oldest first; each is its JSON.
    pub fn chat_messages(&self) -> Result<Vec<ChatMessage>> {
        self.rows("SELECT data FROM chatmessages ORDER BY time, rowid", |row| serde_json::from_str(&text(row, 0)?).ok())
    }

    /// Keeps a message; one with an id already kept stays as it was.
    pub fn save_chat_message(&self, message: &ChatMessage) -> Result<()> {
        let data = serde_json::to_vec(message).unwrap_or_default();
        self.db
            .execute(
                "INSERT OR IGNORE INTO chatmessages (id, chat, agent, time, data) VALUES (?, ?, ?, ?, ?)",
                params![message.id.to_string(), message.chat.to_string(), message.agent.to_string(), message.time, data],
            )
            .map(|_| ())
    }

    pub fn clear_chat_messages(&self, chat: Uuid, agent: Uuid) -> Result<()> {
        self.db.execute("DELETE FROM chatmessages WHERE chat = ? AND agent = ?", [chat.to_string(), agent.to_string()]).map(|_| ())
    }

    /// Event sources, deleted ones included, in the order they were added; each is its JSON.
    pub fn event_sources(&self) -> Result<Vec<EventSourceRecord>> {
        self.rows("SELECT data FROM eventsources ORDER BY rowid", |row| serde_json::from_str(&text(row, 0)?).ok())
    }

    pub fn save_event_source(&self, source: &EventSourceRecord) -> Result<()> {
        let data = serde_json::to_vec(source).unwrap_or_default();
        self.db.execute("INSERT OR REPLACE INTO eventsources (id, data) VALUES (?, ?)", params![source.id.to_string(), data]).map(|_| ())
    }

    /// Images, in the order they were added.
    pub fn images(&self) -> Result<Vec<ImageRecord>> {
        self.rows("SELECT id, worktree, name, x, y, width, height, file, pixel_width, pixel_height, organization, duration, stack FROM images ORDER BY rowid", |row| {
            Some(ImageRecord {
                id: uuid(row, 0)?,
                worktree: text(row, 1)?,
                name: text(row, 2)?,
                frame: frame(row, 3),
                file: text(row, 7)?,
                pixel_size: Size::new(real(row, 8).unwrap_or(0.0), real(row, 9).unwrap_or(0.0)),
                organization: uuid(row, 10),
                duration: real(row, 11),
                stack: text(row, 12).and_then(|stack| serde_json::from_str(&stack).ok()).unwrap_or_default(),
            })
        })
    }

    pub fn save_image(&self, image: &ImageRecord) -> Result<()> {
        self.db.execute(
            "INSERT OR REPLACE INTO images (id, worktree, name, x, y, width, height, file, pixel_width, pixel_height, organization, duration, stack)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            params![
                image.id.to_string(),
                image.worktree,
                image.name,
                image.frame.min_x(),
                image.frame.min_y(),
                image.frame.width(),
                image.frame.height(),
                image.file,
                image.pixel_size.width,
                image.pixel_size.height,
                image.organization.map(|organization| organization.to_string()),
                image.duration,
                (!image.stack.is_empty()).then(|| serde_json::to_string(&image.stack).unwrap_or_default()),
            ],
        )?;
        Ok(())
    }

    pub fn delete_image(&self, id: Uuid) -> Result<()> {
        self.db.execute("DELETE FROM images WHERE id = ?", [id.to_string()]).map(|_| ())
    }

    /// The notes blocks of the build before become post-its with the same ids (so their lines
    /// hold), their notes as a markdown list; their statuses are dropped.
    fn migrate_notes_blocks(&self) -> Result<()> {
        if self.columns("notes")?.is_empty() {
            return Ok(());
        }
        #[derive(Deserialize)]
        struct Entry {
            kind: String,
            text: String,
        }
        let blocks = self.rows("SELECT id, worktree, name, x, y, width, height, entries FROM notes ORDER BY rowid", |row| {
            let entries: Vec<Entry> = serde_json::from_str(&text(row, 7).unwrap_or_default()).unwrap_or_default();
            let notes: Vec<String> = entries.iter().filter(|entry| entry.kind == "note").map(|entry| format!("- {}", entry.text.replace('\n', "\n  "))).collect();
            Some(PostItRecord { text: notes.join("\n"), ..PostItRecord::new(uuid(row, 0)?, text(row, 1)?, text(row, 2)?, frame(row, 3)) })
        })?;
        for block in &blocks {
            self.save_post_it(block)?;
        }
        self.db.execute_batch("DROP TABLE notes")
    }

    /// Ids of the elements the board stored (browsers, simulators, file trees, chats), so lines to them survive
    /// loading before any board has said which elements it has.
    /// Fails when a table that exists can't be read; one the app hasn't created yet is empty.
    pub fn browser_ids(&self) -> Result<HashSet<Uuid>> {
        let mut result = HashSet::new();
        for table in ["browsers", "simulators", "file_trees", "chats"] {
            if !self.db.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?")?.exists([table])? {
                continue;
            }
            result.extend(self.rows(&format!("SELECT id FROM {table}"), |row| uuid(row, 0))?);
        }
        Ok(result)
    }

    /// Lines between cards, in the order they were drawn.
    pub fn connections(&self) -> Result<Vec<Connection>> {
        let side = |row: &Row, column| real(row, column).and_then(|side| Side::try_from(side as u8).ok().filter(|_| (0.0..4.0).contains(&side)));
        let ties = |row: &Row| text(row, 5).and_then(|ties| serde_json::from_str(&ties).ok()).unwrap_or_default();
        self.rows("SELECT id, a, b, a_side, b_side, ties FROM connections ORDER BY rowid", |row| {
            Some(Connection { id: uuid(row, 0)?, a: uuid(row, 1)?, b: uuid(row, 2)?, a_side: side(row, 3), b_side: side(row, 4), ties: ties(row) })
        })
    }

    /// Replaces the stored lines with `connections`, keeping their order.
    pub fn save_connections(&mut self, connections: &[Connection]) -> Result<()> {
        let transaction = self.db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        transaction.execute("DELETE FROM connections", [])?;
        {
            let mut insert = transaction.prepare("INSERT INTO connections (id, a, b, a_side, b_side, ties) VALUES (?, ?, ?, ?, ?, ?)")?;
            for connection in connections {
                let ties = (!connection.ties.is_empty()).then(|| serde_json::to_string(&connection.ties).unwrap_or_default());
                insert.execute(params![connection.id.to_string(), connection.a.to_string(), connection.b.to_string(), connection.a_side.map(|side| side as u8), connection.b_side.map(|side| side as u8), ties])?;
            }
        }
        // Dropped without this (an insert failed), it rolls back.
        transaction.commit()
    }
}
