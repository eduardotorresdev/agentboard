import AgentRuntime
import Connections
import Foundation
import SQLite3

enum CardDatabaseError: Error {
    case sqlite(String)
}

/// The cards and the lines between elements, in the board's SQLite file. Only the core writes
/// these tables; the board keeps the rest of the file (projects, browsers…).
final class CardDatabase {
    private var db: OpaquePointer?

    /// `agentboard.sqlite` in the data folder.
    static var defaultURL: URL { DataFolder.url.appendingPathComponent("agentboard.sqlite") }

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw error() }
        // The board has the same file open.
        sqlite3_busy_timeout(db, 3000)
        try execute("""
            CREATE TABLE IF NOT EXISTS agents (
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
            )
            """)
        // Before migrating notes blocks, which saves post-its with it.
        if try !columns(of: "postits").contains("organization") {
            try execute("ALTER TABLE postits ADD COLUMN organization TEXT")
        }
        try migrateNotesBlocks()
        // Videos share the images table; a picture has no duration.
        if try !columns(of: "images").contains("duration") {
            // Another process may add it between the check and here; that is success too.
            do { try execute("ALTER TABLE images ADD COLUMN duration REAL") } catch CardDatabaseError.sqlite(let message) where message.contains("duplicate column") {}
        }
        if try !columns(of: "agents").contains("name") {
            try execute("ALTER TABLE agents ADD COLUMN name TEXT")
        }
        if try !columns(of: "agents").contains("command") {
            // Runner cards: what they run, where, and the agent that started them.
            try execute("ALTER TABLE agents ADD COLUMN command TEXT; ALTER TABLE agents ADD COLUMN directory TEXT; ALTER TABLE agents ADD COLUMN owner TEXT")
        }
        if try !columns(of: "agents").contains("organization") {
            try execute("ALTER TABLE agents ADD COLUMN organization TEXT")
        }
        if try !columns(of: "agents").contains("orchestrates") {
            try execute("ALTER TABLE agents ADD COLUMN orchestrates INTEGER")
        }
        if try !columns(of: "agents").contains("conversation") {
            try execute("ALTER TABLE agents ADD COLUMN conversation TEXT")
        }
        if try !columns(of: "connections").contains("a_side") {
            try execute("ALTER TABLE connections ADD COLUMN a_side INTEGER; ALTER TABLE connections ADD COLUMN b_side INTEGER")
        }
        if try !columns(of: "connections").contains("ties") {
            try execute("ALTER TABLE connections ADD COLUMN ties TEXT")
        }
    }

    deinit { sqlite3_close(db) }

    private func columns(of table: String) throws -> Set<String> {
        let stmt = try prepare("PRAGMA table_info(\(table))")
        defer { sqlite3_finalize(stmt) }
        var result = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW { result.insert(String(cString: sqlite3_column_text(stmt, 1))) }
        return result
    }

    func agents() throws -> [AgentRecord] {
        let stmt = try prepare("SELECT id, worktree, kind, x, y, width, height, name, command, directory, owner, organization, orchestrates, conversation FROM agents ORDER BY rowid")
        defer { sqlite3_finalize(stmt) }
        var result: [AgentRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 0))),
                  let providerID = sqlite3_column_text(stmt, 2).map({ String(cString: $0) }) else { continue }
            let worktree = String(cString: sqlite3_column_text(stmt, 1))
            let runner = sqlite3_column_text(stmt, 8).map { command in
                RunnerSpec(command: String(cString: command),
                           directory: sqlite3_column_text(stmt, 9).map { String(cString: $0) } ?? worktree,
                           owner: sqlite3_column_text(stmt, 10).flatMap { UUID(uuidString: String(cString: $0)) })
            }
            result.append(AgentRecord(
                id: id,
                worktree: worktree,
                providerID: providerID,
                name: sqlite3_column_text(stmt, 7).map { String(cString: $0) } ?? "",
                frame: CGRect(x: sqlite3_column_double(stmt, 3), y: sqlite3_column_double(stmt, 4),
                              width: sqlite3_column_double(stmt, 5), height: sqlite3_column_double(stmt, 6)),
                runner: runner,
                organization: sqlite3_column_text(stmt, 11).flatMap { UUID(uuidString: String(cString: $0)) },
                orchestrates: sqlite3_column_type(stmt, 12) == SQLITE_NULL ? nil : sqlite3_column_int(stmt, 12) != 0,
                conversation: sqlite3_column_text(stmt, 13).flatMap { UUID(uuidString: String(cString: $0)) }))
        }
        return result
    }

    func saveAgent(_ agent: AgentRecord) throws {
        let stmt = try prepare("""
            INSERT OR REPLACE INTO agents (id, worktree, kind, x, y, width, height, name, command, directory, owner, organization, orchestrates, conversation)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, agent.id.uuidString)
        bind(stmt, 2, agent.worktree)
        bind(stmt, 3, agent.providerID)
        for (index, value) in [agent.frame.minX, agent.frame.minY, agent.frame.width, agent.frame.height].enumerated() {
            sqlite3_bind_double(stmt, Int32(index + 4), value)
        }
        bind(stmt, 8, agent.name)
        for (column, value) in [(Int32(9), agent.runner?.command), (10, agent.runner?.directory), (11, agent.runner?.owner?.uuidString), (12, agent.organization?.uuidString)] {
            if let value { bind(stmt, column, value) } else { sqlite3_bind_null(stmt, column) }
        }
        if let orchestrates = agent.orchestrates { sqlite3_bind_int(stmt, 13, orchestrates ? 1 : 0) } else { sqlite3_bind_null(stmt, 13) }
        if let conversation = agent.conversation { bind(stmt, 14, conversation.uuidString) } else { sqlite3_bind_null(stmt, 14) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    func deleteAgent(id: UUID) throws {
        let stmt = try prepare("DELETE FROM agents WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    /// Post-its, in the order they were added.
    func postIts() throws -> [PostItRecord] {
        let stmt = try prepare("SELECT id, worktree, name, x, y, width, height, text, editor, editor_name, edited, organization FROM postits ORDER BY rowid")
        defer { sqlite3_finalize(stmt) }
        var result: [PostItRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 0))) else { continue }
            result.append(PostItRecord(
                id: id,
                worktree: String(cString: sqlite3_column_text(stmt, 1)),
                name: String(cString: sqlite3_column_text(stmt, 2)),
                frame: CGRect(x: sqlite3_column_double(stmt, 3), y: sqlite3_column_double(stmt, 4),
                              width: sqlite3_column_double(stmt, 5), height: sqlite3_column_double(stmt, 6)),
                text: String(cString: sqlite3_column_text(stmt, 7)),
                editor: sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : UUID(uuidString: String(cString: sqlite3_column_text(stmt, 8))),
                editorName: String(cString: sqlite3_column_text(stmt, 9)),
                edited: sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 10)),
                organization: sqlite3_column_text(stmt, 11).flatMap { UUID(uuidString: String(cString: $0)) }))
        }
        return result
    }

    func savePostIt(_ postIt: PostItRecord) throws {
        let stmt = try prepare("""
            INSERT OR REPLACE INTO postits (id, worktree, name, x, y, width, height, text, editor, editor_name, edited, organization)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, postIt.id.uuidString)
        bind(stmt, 2, postIt.worktree)
        bind(stmt, 3, postIt.name)
        for (index, value) in [postIt.frame.minX, postIt.frame.minY, postIt.frame.width, postIt.frame.height].enumerated() {
            sqlite3_bind_double(stmt, Int32(index + 4), value)
        }
        bind(stmt, 8, postIt.text)
        if let editor = postIt.editor { bind(stmt, 9, editor.uuidString) } else { sqlite3_bind_null(stmt, 9) }
        bind(stmt, 10, postIt.editorName)
        if let edited = postIt.edited { sqlite3_bind_double(stmt, 11, edited.timeIntervalSinceReferenceDate) } else { sqlite3_bind_null(stmt, 11) }
        if let organization = postIt.organization { bind(stmt, 12, organization.uuidString) } else { sqlite3_bind_null(stmt, 12) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    func deletePostIt(id: UUID) throws {
        let stmt = try prepare("DELETE FROM postits WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    /// Sketch items, in the order they were drawn. `points` is JSON: `[[x, y], …]`.
    func sketches() throws -> [SketchItem] {
        let stmt = try prepare("""
            SELECT id, worktree, kind, points, color, width, text, z, organization, rotation, fill, dash, start_id, end_id, group_id, locked
            FROM sketches ORDER BY rowid
            """)
        defer { sqlite3_finalize(stmt) }
        func string(_ column: Int32) -> String? { sqlite3_column_text(stmt, column).map { String(cString: $0) } }
        func uuid(_ column: Int32) -> UUID? { string(column).flatMap(UUID.init(uuidString:)) }
        var result: [SketchItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 0))),
                  let kind = SketchItem.Kind(rawValue: String(cString: sqlite3_column_text(stmt, 2))),
                  let points = try? JSONDecoder().decode([CGPoint].self, from: Data(String(cString: sqlite3_column_text(stmt, 3)).utf8)) else { continue }
            result.append(SketchItem(
                id: id,
                worktree: String(cString: sqlite3_column_text(stmt, 1)),
                kind: kind,
                points: points,
                color: String(cString: sqlite3_column_text(stmt, 4)),
                width: sqlite3_column_double(stmt, 5),
                text: String(cString: sqlite3_column_text(stmt, 6)),
                z: sqlite3_column_double(stmt, 7),
                organization: uuid(8),
                rotation: sqlite3_column_type(stmt, 9) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 9),
                fill: string(10), dash: string(11), start: uuid(12), end: uuid(13), group: uuid(14),
                locked: sqlite3_column_type(stmt, 15) == SQLITE_NULL ? nil : sqlite3_column_int(stmt, 15) != 0))
        }
        return result
    }

    func saveSketch(_ item: SketchItem) throws {
        let stmt = try prepare("""
            INSERT OR REPLACE INTO sketches (id, worktree, kind, points, color, width, text, z, organization,
                                             rotation, fill, dash, start_id, end_id, group_id, locked)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, item.id.uuidString)
        bind(stmt, 2, item.worktree)
        bind(stmt, 3, item.kind.rawValue)
        bind(stmt, 4, String(decoding: try JSONEncoder().encode(item.points), as: UTF8.self))
        bind(stmt, 5, item.color)
        sqlite3_bind_double(stmt, 6, item.width)
        bind(stmt, 7, item.text)
        sqlite3_bind_double(stmt, 8, item.z)
        for (column, text) in [(Int32(9), item.organization?.uuidString), (11, item.fill), (12, item.dash), (13, item.start?.uuidString),
                               (14, item.end?.uuidString), (15, item.group?.uuidString)] {
            if let text { bind(stmt, column, text) } else { sqlite3_bind_null(stmt, column) }
        }
        if let rotation = item.rotation { sqlite3_bind_double(stmt, 10, rotation) } else { sqlite3_bind_null(stmt, 10) }
        if let locked = item.locked { sqlite3_bind_int(stmt, 16, locked ? 1 : 0) } else { sqlite3_bind_null(stmt, 16) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    func deleteSketch(id: UUID) throws {
        let stmt = try prepare("DELETE FROM sketches WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    /// File tree cards, in the order they were added.
    func fileTrees() throws -> [FileTreeRecord] {
        let stmt = try prepare("SELECT id, worktree, name, x, y, width, height, organization FROM filetrees ORDER BY rowid")
        defer { sqlite3_finalize(stmt) }
        var result: [FileTreeRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 0))) else { continue }
            result.append(FileTreeRecord(
                id: id,
                worktree: String(cString: sqlite3_column_text(stmt, 1)),
                name: String(cString: sqlite3_column_text(stmt, 2)),
                frame: CGRect(x: sqlite3_column_double(stmt, 3), y: sqlite3_column_double(stmt, 4),
                              width: sqlite3_column_double(stmt, 5), height: sqlite3_column_double(stmt, 6)),
                organization: sqlite3_column_text(stmt, 7).flatMap { UUID(uuidString: String(cString: $0)) }))
        }
        return result
    }

    func saveFileTree(_ tree: FileTreeRecord) throws {
        let stmt = try prepare("INSERT OR REPLACE INTO filetrees (id, worktree, name, x, y, width, height, organization) VALUES (?, ?, ?, ?, ?, ?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, tree.id.uuidString)
        bind(stmt, 2, tree.worktree)
        bind(stmt, 3, tree.name)
        for (index, value) in [tree.frame.minX, tree.frame.minY, tree.frame.width, tree.frame.height].enumerated() {
            sqlite3_bind_double(stmt, Int32(index + 4), value)
        }
        if let organization = tree.organization { bind(stmt, 8, organization.uuidString) } else { sqlite3_bind_null(stmt, 8) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    func deleteFileTree(id: UUID) throws {
        let stmt = try prepare("DELETE FROM filetrees WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    /// Rows of JSON in column 0, decoded; one that doesn't decode is skipped.
    private func decoded<T: Decodable>(_ sql: String) throws -> [T] {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var result: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let bytes = sqlite3_column_blob(stmt, 0) else { continue }
            if let value = try? JSONDecoder().decode(T.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))) { result.append(value) }
        }
        return result
    }

    private func bindJSON(_ stmt: OpaquePointer?, _ index: Int32, _ value: some Encodable) throws {
        let data = try JSONEncoder().encode(value)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
    }

    /// Chat cards, in the order they were added; each is its JSON.
    func chats() throws -> [ChatRecord] { try decoded("SELECT data FROM chatcards ORDER BY rowid") }

    func saveChat(_ chat: ChatRecord) throws {
        let stmt = try prepare("INSERT OR REPLACE INTO chatcards (id, data) VALUES (?, ?)")
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, chat.id.uuidString)
        try bindJSON(stmt, 2, chat)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    /// Forgets the chat and its messages.
    func deleteChat(id: UUID) throws {
        for sql in ["DELETE FROM chatmessages WHERE chat = ?", "DELETE FROM chatcards WHERE id = ?"] {
            let stmt = try prepare(sql)
            defer { sqlite3_finalize(stmt) }
            bind(stmt, 1, id.uuidString)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
        }
    }

    /// Every chat's messages, oldest first.
    func chatMessages() throws -> [ChatMessage] { try decoded("SELECT data FROM chatmessages ORDER BY time, rowid") }

    /// Keeps a message; one with an id already kept stays as it was.
    func saveChatMessage(_ message: ChatMessage) throws {
        let stmt = try prepare("INSERT OR IGNORE INTO chatmessages (id, chat, agent, time, data) VALUES (?, ?, ?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, message.id.uuidString)
        bind(stmt, 2, message.chat.uuidString)
        bind(stmt, 3, message.agent.uuidString)
        sqlite3_bind_double(stmt, 4, message.time.timeIntervalSinceReferenceDate)
        try bindJSON(stmt, 5, message)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    func clearChatMessages(chat: UUID, agent: UUID) throws {
        let stmt = try prepare("DELETE FROM chatmessages WHERE chat = ? AND agent = ?")
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, chat.uuidString)
        bind(stmt, 2, agent.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    /// Event sources, deleted ones included, in the order they were added; each is its JSON.
    func eventSources() throws -> [EventSourceRecord] {
        let stmt = try prepare("SELECT data FROM eventsources ORDER BY rowid")
        defer { sqlite3_finalize(stmt) }
        var result: [EventSourceRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let bytes = sqlite3_column_blob(stmt, 0) else { continue }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
            if let record = try? JSONDecoder().decode(EventSourceRecord.self, from: data) { result.append(record) }
        }
        return result
    }

    func saveEventSource(_ source: EventSourceRecord) throws {
        let stmt = try prepare("INSERT OR REPLACE INTO eventsources (id, data) VALUES (?, ?)")
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, source.id.uuidString)
        let data = try JSONEncoder().encode(source)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    /// Images, in the order they were added.
    func images() throws -> [ImageRecord] {
        let stmt = try prepare("SELECT id, worktree, name, x, y, width, height, file, pixel_width, pixel_height, organization, duration FROM images ORDER BY rowid")
        defer { sqlite3_finalize(stmt) }
        var result: [ImageRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 0))) else { continue }
            result.append(ImageRecord(
                id: id,
                worktree: String(cString: sqlite3_column_text(stmt, 1)),
                name: String(cString: sqlite3_column_text(stmt, 2)),
                frame: CGRect(x: sqlite3_column_double(stmt, 3), y: sqlite3_column_double(stmt, 4),
                              width: sqlite3_column_double(stmt, 5), height: sqlite3_column_double(stmt, 6)),
                file: String(cString: sqlite3_column_text(stmt, 7)),
                pixelSize: CGSize(width: sqlite3_column_double(stmt, 8), height: sqlite3_column_double(stmt, 9)),
                organization: sqlite3_column_text(stmt, 10).flatMap { UUID(uuidString: String(cString: $0)) },
                duration: sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 11)))
        }
        return result
    }

    func saveImage(_ image: ImageRecord) throws {
        let stmt = try prepare("""
            INSERT OR REPLACE INTO images (id, worktree, name, x, y, width, height, file, pixel_width, pixel_height, organization, duration)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, image.id.uuidString)
        bind(stmt, 2, image.worktree)
        bind(stmt, 3, image.name)
        for (index, value) in [image.frame.minX, image.frame.minY, image.frame.width, image.frame.height].enumerated() {
            sqlite3_bind_double(stmt, Int32(index + 4), value)
        }
        bind(stmt, 8, image.file)
        sqlite3_bind_double(stmt, 9, image.pixelSize.width)
        sqlite3_bind_double(stmt, 10, image.pixelSize.height)
        if let organization = image.organization { bind(stmt, 11, organization.uuidString) } else { sqlite3_bind_null(stmt, 11) }
        if let duration = image.duration { sqlite3_bind_double(stmt, 12, duration) } else { sqlite3_bind_null(stmt, 12) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    func deleteImage(id: UUID) throws {
        let stmt = try prepare("DELETE FROM images WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    /// The notes blocks of the build before become post-its with the same ids (so their lines
    /// hold), their notes as a markdown list; their statuses are dropped.
    private func migrateNotesBlocks() throws {
        guard try !columns(of: "notes").isEmpty else { return }
        struct Entry: Decodable {
            let kind: String
            let text: String
        }
        let stmt = try prepare("SELECT id, worktree, name, x, y, width, height, entries FROM notes ORDER BY rowid")
        var blocks: [PostItRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 0))) else { continue }
            let entries = (try? JSONDecoder().decode([Entry].self, from: Data(String(cString: sqlite3_column_text(stmt, 7)).utf8))) ?? []
            let text = entries.filter { $0.kind == "note" }.map { "- " + $0.text.replacingOccurrences(of: "\n", with: "\n  ") }
            blocks.append(PostItRecord(
                id: id,
                worktree: String(cString: sqlite3_column_text(stmt, 1)),
                name: String(cString: sqlite3_column_text(stmt, 2)),
                frame: CGRect(x: sqlite3_column_double(stmt, 3), y: sqlite3_column_double(stmt, 4),
                              width: sqlite3_column_double(stmt, 5), height: sqlite3_column_double(stmt, 6)),
                text: text.joined(separator: "\n")))
        }
        sqlite3_finalize(stmt)
        for block in blocks { try savePostIt(block) }
        try execute("DROP TABLE notes")
    }

    /// Ids of the elements the board stored (browsers, simulators, file trees), so lines to them survive
    /// loading before any board has said which elements it has.
    /// Throws when a table that exists can't be read; one the app hasn't created yet is empty.
    func browserIDs() throws -> Set<UUID> {
        var result = Set<UUID>()
        for table in ["browsers", "simulators", "file_trees", "chats"] {
            let exists = try prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '\(table)'")
            let found = sqlite3_step(exists) == SQLITE_ROW
            sqlite3_finalize(exists)
            guard found else { continue }
            let stmt = try prepare("SELECT id FROM \(table)")
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let id = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 0))) { result.insert(id) }
            }
        }
        return result
    }

    /// Lines between cards, in the order they were drawn.
    func connections() throws -> [Connection] {
        let stmt = try prepare("SELECT id, a, b, a_side, b_side, ties FROM connections ORDER BY rowid")
        defer { sqlite3_finalize(stmt) }
        func side(_ column: Int32) -> Side? {
            sqlite3_column_type(stmt, column) == SQLITE_NULL ? nil : Side(rawValue: Int(sqlite3_column_int(stmt, column)))
        }
        var result: [Connection] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let ids = (0..<3).map { UUID(uuidString: String(cString: sqlite3_column_text(stmt, $0))) }
            guard let id = ids[0], let a = ids[1], let b = ids[2] else { continue }
            let ties = sqlite3_column_text(stmt, 5).flatMap { try? JSONDecoder().decode([CableTie].self, from: Data(String(cString: $0).utf8)) }
            result.append(Connection(id: id, a: a, b: b, aSide: side(3), bSide: side(4), ties: ties))
        }
        return result
    }

    /// Replaces the stored lines with `connections`, keeping their order.
    func saveConnections(_ connections: [Connection]) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("DELETE FROM connections")
            let stmt = try prepare("INSERT INTO connections (id, a, b, a_side, b_side, ties) VALUES (?, ?, ?, ?, ?, ?)")
            defer { sqlite3_finalize(stmt) }
            for connection in connections {
                sqlite3_reset(stmt)
                bind(stmt, 1, connection.id.uuidString)
                bind(stmt, 2, connection.a.uuidString)
                bind(stmt, 3, connection.b.uuidString)
                for (column, side) in [(Int32(4), connection.aSide), (5, connection.bSide)] {
                    if let side { sqlite3_bind_int(stmt, column, Int32(side.rawValue)) } else { sqlite3_bind_null(stmt, column) }
                }
                if let ties = connection.ties { bind(stmt, 6, String(decoding: try JSONEncoder().encode(ties), as: UTF8.self)) } else { sqlite3_bind_null(stmt, 6) }
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw error() }
        return stmt
    }

    private func bind(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, index, value, -1, transient)
    }

    private func error() -> CardDatabaseError {
        .sqlite(String(cString: sqlite3_errmsg(db)))
    }
}
