@testable import AgentRuntime
import Foundation
@testable import AgentBoard
@testable import Orchestration
import Testing

/// Worktree intents through the board's store and a core in this process (docs/bus.md, steps 1
/// and 2): the store asks, the core does the git work and answers, and every board hears the
/// worktrees that changed.
@MainActor @Test func worktreeIntentsGoThroughTheCore() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("abintents-\(UUID().uuidString)")
    let project = folder.appendingPathComponent("shop").path
    try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try git(["init", "-q", "-b", "main"], in: project)
    try git(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "first"], in: project)

    let store = AgentStore(database: folder.appendingPathComponent("cards.sqlite"), connect: { .failure(.noCore) })
    try await waitUntil { store.core != nil }
    #expect(store.speaksIntents)
    var pushed: [(String, [IntentWorktree])] = []
    store.onWorktrees = { pushed.append(($0, $1)) }

    let checked = try await store.ask("worktree.check", IntentArgs(project: project, name: "Fix login!", branch: "fix-login"))
    #expect(checked.branch == "fix-login")
    #expect(checked.start == "new")
    #expect(checked.problem == nil)

    let made = try await store.ask("worktree.create", IntentArgs(project: project, branch: "fix-login"))
    let path = try #require(made.path)
    #expect(FileManager.default.fileExists(atPath: path + "/.git"))
    try await waitUntil { !pushed.isEmpty }
    #expect(pushed.first?.0 == project)
    #expect(pushed.first?.1.map(\.branch) == ["main", "fix-login"])

    // The branch is now open there: the check says so, naming the other worktree.
    let again = try await store.ask("worktree.check", IntentArgs(project: project, name: "fix-login"))
    #expect(again.problem == "open")
    #expect(again.path.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == URL(fileURLWithPath: path).resolvingSymlinksInPath().path)

    try "x".write(toFile: path + "/new.txt", atomically: true, encoding: .utf8)
    let status = try await store.ask("git.status", IntentArgs(worktree: path))
    #expect(status.branch == "fix-login")
    #expect(status.changed == 1)

    // Pending work keeps it; force discards it.
    await #expect(throws: IntentError.self) { try await store.ask("worktree.remove", IntentArgs(project: project, worktree: path)) }
    #expect(FileManager.default.fileExists(atPath: path))
    _ = try await store.ask("worktree.remove", IntentArgs(project: project, worktree: path, force: true))
    #expect(!FileManager.default.fileExists(atPath: path))

    let unknown = await store.intent("worktree.teleport", IntentArgs())
    guard case .failure(let error) = unknown else { Issue.record("an unknown intent was done"); return }
    #expect(error.code == "unknown")
}

private func waitUntil(_ seconds: Double = 20, _ condition: @MainActor () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while await !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
}

private func git(_ arguments: [String], in folder: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", folder] + arguments
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
}

/// What `Intents.perform` does on this machine's disk, as the Rust core's
/// `reads_writes_and_refuses_what_it_should` checks it there.
@Test func intentsReadWriteAndRefuseWhatTheyShould() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("abfs-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    func perform(_ intent: String, _ args: IntentArgs) throws -> IntentResult {
        try Intents.perform(intent, args, home: root.path, dataFolder: root)
    }
    let file = root.appendingPathComponent("deep/a.txt").path
    _ = try perform("fs.write", IntentArgs(path: file, data: Data("hello world".utf8)))
    #expect(try perform("fs.read", IntentArgs(path: file, range: IntentRange(offset: 6, length: 5))).data == Data("world".utf8))
    #expect(try perform("fs.read", IntentArgs(path: file)).data == Data("hello world".utf8))
    let stat = try perform("fs.stat", IntentArgs(paths: [file, root.appendingPathComponent("gone").path])).entries
    #expect(stat?.map(\.kind) == ["file", "missing"] && stat?.map(\.size) == [11, nil])
    let listed = try perform("fs.list", IntentArgs(path: root.path, depth: 1)).entries
    #expect(listed?.map(\.name) == ["deep"] && listed?.map(\.kind) == ["folder"])
    for path in ["../x", "a/b", "..", ""] {
        #expect(throws: IntentError(code: "invalid", message: "No such picture.")) { try perform("media.get", IntentArgs(hash: path)) }
    }
    #expect((try? perform("nope", IntentArgs())) == nil)
    // No clone yet and a name with nothing to slug: the folder gets the usual name, never an empty one.
    let unnamed = try perform("worktree.check", IntentArgs(project: "/nowhere/shop", origin: "https://example.com/me/shop.git", name: "🎉"))
    #expect(unnamed.branch == "worktree")
    #expect(unnamed.folder?.hasSuffix("/worktree") == true)
}

/// `git.status` with `files` and `fs.index`, as the Rust core's `says_each_changed_file_state`
/// and `indexes_the_files_git_knows_or_would_add` check them.
@Test func intentsSayEachFileStateAndIndexTheWorktree() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("abindex-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
    try git(["init", "-q", "-b", "main"], in: root.path)
    try Data("skip\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
    try Data("x".utf8).write(to: root.appendingPathComponent("skip"))
    try Data("x".utf8).write(to: root.appendingPathComponent("src/new.txt"))
    func perform(_ intent: String, _ args: IntentArgs) throws -> IntentResult {
        try Intents.perform(intent, args, home: root.path, dataFolder: root)
    }
    #expect(try perform("git.status", IntentArgs(worktree: root.path, files: true)).files == [".gitignore": "U", "src/new.txt": "U"])
    #expect(try perform("git.status", IntentArgs(worktree: root.path)).files == nil)
    #expect(try perform("fs.index", IntentArgs(path: root.path)).paths == [".gitignore", "src/new.txt"])
}

/// `fs.write` in pieces, as the Rust core's `writes_a_file_in_pieces_shown_once_whole` checks it.
@Test func intentsWriteAFileInPiecesShownOnceWhole() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("abpiece-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("deep/a.txt").path
    func piece(_ offset: Int, _ text: String) throws -> IntentResult {
        try Intents.perform("fs.write", IntentArgs(path: file, data: Data(text.utf8), offset: offset, size: 11), home: root.path, dataFolder: root)
    }
    #expect(try piece(0, "hello ").size == 6)
    #expect(!FileManager.default.fileExists(atPath: file))
    #expect(throws: IntentError.self) { try piece(3, "x") }
    #expect(try piece(6, "world").size == 11)
    #expect(try Data(contentsOf: URL(fileURLWithPath: file)) == Data("hello world".utf8))
}

/// An intent the core never answers: the store gives up after its patience, or at once when
/// the core goes away, never leaving the caller waiting.
@MainActor @Test func aPendingIntentEndsWhenTheCoreStopsOrPatienceRunsOut() async throws {
    let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("abpending-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let socket = NSTemporaryDirectory() + "abpend-\(UUID().uuidString.prefix(8)).sock"
    defer {
        unlink(socket)
        unlink(socket + ".lock")
        try? FileManager.default.removeItem(at: folder)
    }
    let server = CoreServer(socketPath: socket, queue: .main)
    server.lock = open(socket + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    let orchestrator = Orchestrator(server: server, dataFolder: folder, providers: [], searchPath: "/usr/bin:/bin")
    server.service = orchestrator
    try server.start(listening: nil)
    // Reading a pipe nobody writes blocks the core's work until the test lets it go.
    let pipe = folder.appendingPathComponent("pipe").path
    try #require(mkfifo(pipe, 0o600) == 0)
    defer { Thread.detachNewThread { for _ in 0..<2 { FileHandle(forWritingAtPath: pipe).map { try? $0.close() } } } }

    let store = AgentStore(connect: { CoreClient.open(socketPath: socket, timeout: 10) })
    try await waitUntil { store.core != nil }

    let started = Date()
    await #expect(throws: IntentError.self) {
        do { _ = try await store.ask("fs.read", IntentArgs(path: pipe), patience: 0.5) } catch let error as IntentError {
            #expect(error.code == "timeout")
            throw error
        }
    }
    #expect(Date().timeIntervalSince(started) < 5)

    let waiting = Task { try await store.ask("fs.read", IntentArgs(path: pipe), patience: 60) }
    try await Task.sleep(for: .milliseconds(300))
    let stopped = Date()
    server.stop()
    _ = orchestrator
    do {
        _ = try await waiting.value
        Issue.record("answered by a core that stopped")
    } catch let error as IntentError {
        #expect(error.code == "unreachable")
    }
    #expect(Date().timeIntervalSince(stopped) < 5, "at once, not after the core's 10 seconds of grace or the 60 of patience")
}
