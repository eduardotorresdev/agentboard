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
