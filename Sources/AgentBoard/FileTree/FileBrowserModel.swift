import Foundation
import Orchestration
import Observation

/// One entry in a folder.
struct FileEntry: Identifiable, Hashable {
    /// Relative to the worktree.
    let path: String
    let isFolder: Bool

    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
}

/// What a file tree card shows: which folders are open, the file open beside them, and the
/// worktree's git status.
@MainActor
@Observable
final class FileBrowserModel {
    /// What the open file holds.
    enum Content: Equatable {
        case lines([String])
        case binary
        case tooLarge
        case unreadable
    }

    let root: String
    /// The worktree's host, when its files aren't on this Mac's disk: folders and files are then
    /// read there, a moment after they are asked for, and again each time a folder opens.
    @ObservationIgnored private let host: (() -> AgentStore?)?
    /// Every file of the host's worktree, as git lists them, for search; read once per reload.
    @ObservationIgnored private var index: Task<[String], Never>?
    private(set) var expanded: Set<String> = []
    private(set) var children: [String: [FileEntry]] = [:]
    /// Git's letter per changed path (M, A, D, U for untracked), and the folders holding one.
    private(set) var status: [String: Character] = [:]
    private(set) var openFile: String?
    private(set) var content: Content?
    /// The open file's lines, colored.
    private(set) var highlighted: [AttributedString] = []
    var query = "" {
        didSet { if query != oldValue { search() } }
    }
    private(set) var matches: [FileEntry] = []
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    static let maxFileSize = 4 * 1024 * 1024
    /// Folders search doesn't walk into.
    nonisolated private static let skipped: Set<String> = [".git", "node_modules", ".build", "DerivedData"]

    /// `host` gives the store connected to the worktree's host at the time; nil reads this Mac's disk.
    init(root: String, host: (() -> AgentStore?)? = nil) {
        self.root = root
        self.host = host
        list("")
        refreshStatus()
    }

    /// The visible rows, folders first, with how deep each sits.
    var rows: [(entry: FileEntry, depth: Int)] {
        var result: [(FileEntry, Int)] = []
        func walk(_ path: String, _ depth: Int) {
            for entry in children[path] ?? [] {
                result.append((entry, depth))
                if entry.isFolder, expanded.contains(entry.path) { walk(entry.path, depth + 1) }
            }
        }
        walk("", 0)
        return result
    }

    func toggle(_ folder: String) {
        if expanded.remove(folder) == nil {
            expanded.insert(folder)
            if host != nil || children[folder] == nil { list(folder) }
        }
    }

    /// Reads the folders again, and git's status.
    func reload() {
        index = nil
        for path in [""] + expanded { list(path) }
        if let openFile { open(openFile) }
        refreshStatus()
    }

    func open(_ path: String) {
        openFile = path
        guard let host else { return show(Self.read(URL(fileURLWithPath: root).appendingPathComponent(path)), of: path) }
        // Nothing of the file before shows under this one's name while it is on its way.
        content = nil
        highlighted = []
        let file = root + "/" + path
        Task {
            let read = try? await host()?.ask("fs.read", IntentArgs(path: file, range: IntentRange(offset: 0, length: Self.maxFileSize + 1)))
            let data = read.map { $0.data ?? Data() }
            guard openFile == path else { return }
            show(data.map { $0.count > Self.maxFileSize ? .tooLarge : Self.content(of: $0) } ?? .unreadable, of: path)
        }
    }

    private func show(_ content: Content, of path: String) {
        self.content = content
        if case .lines(let lines) = content, lines.count <= SyntaxHighlighter.maxLines {
            highlighted = SyntaxHighlighter.highlight(lines, fileName: (path as NSString).lastPathComponent)
        } else {
            highlighted = []
        }
    }

    func closeFile() {
        openFile = nil
        content = nil
        highlighted = []
    }

    /// Reads a folder's entries: at once from this Mac's disk, in a moment from another host
    /// (which keeps what was listed before when it can't be reached).
    private func list(_ path: String) {
        guard let host else { return children[path] = Self.list(path, in: root) }
        let folder = path.isEmpty ? root : root + "/" + path
        Task {
            guard let listed = try? await host()?.ask("fs.list", IntentArgs(path: folder, depth: 1)).entries else { return }
            children[path] = Self.entries(listed.filter { $0.kind != "missing" }.map { ($0.name, $0.kind == "folder") }, in: path)
        }
    }

    private static func list(_ path: String, in root: String) -> [FileEntry] {
        let url = path.isEmpty ? URL(fileURLWithPath: root) : URL(fileURLWithPath: root).appendingPathComponent(path)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return entries(names.map { name in
            var isFolder: ObjCBool = false
            FileManager.default.fileExists(atPath: url.appendingPathComponent(name).path, isDirectory: &isFolder)
            return (name, isFolder.boolValue)
        }, in: path)
    }

    /// A folder's entries as the card shows them: without git's folder, folders first.
    private static func entries(_ named: [(name: String, isFolder: Bool)], in path: String) -> [FileEntry] {
        named.filter { $0.name != ".git" && $0.name != ".DS_Store" }
            .map { FileEntry(path: path.isEmpty ? $0.name : path + "/" + $0.name, isFolder: $0.isFolder) }
            .sorted { $0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Text files only: a NUL byte in the first few kilobytes marks a binary.
    private static func read(_ url: URL) -> Content {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return .unreadable }
        guard size <= maxFileSize else { return .tooLarge }
        guard let data = try? Data(contentsOf: url) else { return .unreadable }
        return content(of: data)
    }

    /// What git printed on the host; empty when it failed. No intent lists per-file status yet, so `run`.
    private static func output(_ store: AgentStore?, _ arguments: [String]) async -> String {
        guard let ran = await store?.run("git", arguments), ran.status == 0 else { return "" }
        return String(decoding: ran.output, as: UTF8.self)
    }

    private static func content(of data: Data) -> Content {
        if data.prefix(8000).contains(0) { return .binary }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        var lines = text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        if lines.count > 1, lines.last == "" { lines.removeLast() }
        return .lines(lines)
    }

    private func refreshStatus() {
        let root = root, host = host
        Task {
            let arguments = ["-C", root, "status", "--porcelain", "-uall"]
            let output = if let host { await Self.output(host(), arguments) } else { await Task.detached { Self.git(arguments) }.value }
            var status: [String: Character] = [:]
            for line in output.split(separator: "\n") where line.count > 3 {
                let code = line.prefix(2)
                var path = String(line.dropFirst(3))
                if let arrow = path.range(of: " -> ") { path = String(path[arrow.upperBound...]) }
                if path.hasPrefix("\""), path.hasSuffix("\""), path.count > 1 { path = String(path.dropFirst().dropLast()) }
                let letter: Character = code == "??" ? "U" : code.contains("D") ? "D" : code.contains("A") ? "A" : "M"
                status[path] = letter
                // Folders show the change they hold.
                var folder = (path as NSString).deletingLastPathComponent
                while !folder.isEmpty {
                    if status[folder] == nil { status[folder] = letter == "U" ? "U" : "M" }
                    folder = (folder as NSString).deletingLastPathComponent
                }
            }
            self.status = status
        }
    }

    private func search() {
        searchTask?.cancel()
        let query = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else {
            matches = []
            return
        }
        let root = root
        if let host, index == nil {
            // One listing for every search until the next reload, however large the repository.
            let store = host()
            index = Task {
                await Self.output(store, ["-C", root, "ls-files", "-co", "--exclude-standard"]).split(separator: "\n").map(String.init)
            }
        }
        let index = index
        searchTask = Task {
            let found = if let index { Self.find(query, among: await index.value) } else { await Task.detached { Self.find(query, in: root) }.value }
            guard !Task.isCancelled else { return }
            matches = found
        }
    }

    nonisolated private static func find(_ query: String, among paths: [String], limit: Int = 300) -> [FileEntry] {
        Array(paths.lazy.filter { ($0 as NSString).lastPathComponent.lowercased().contains(query) }.prefix(limit)
            .map { FileEntry(path: $0, isFolder: false) })
    }

    nonisolated private static func find(_ query: String, in root: String, limit: Int = 300) -> [FileEntry] {
        let rootURL = URL(fileURLWithPath: root)
        guard let walker = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        var result: [FileEntry] = []
        let prefix = rootURL.standardizedFileURL.path.count + 1
        for case let url as URL in walker {
            if skipped.contains(url.lastPathComponent) {
                walker.skipDescendants()
                continue
            }
            let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard !isFolder, url.lastPathComponent.lowercased().contains(query) else { continue }
            result.append(FileEntry(path: String(url.standardizedFileURL.path.dropFirst(prefix)), isFolder: false))
            if result.count >= limit { break }
        }
        return result
    }

    nonisolated private static func git(_ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
