import Foundation
import Testing
@testable import Orchestration

/// The project memory key must match the Rust core's (`project_memory.rs`, same cases), or a
/// Mac and its host would keep one project's memory in two folders.
struct ProjectMemoryTests {
    @Test func everyWayOfWritingAnOriginIsOneKey() {
        let key = { (origin: String) in ProjectMemory.key(origin: origin, firstCommit: nil) }
        #expect(key("git@github.com:a/b.git") == "github.com/a/b")
        #expect(key("https://github.com/a/b") == "github.com/a/b")
        #expect(key("https://user:token@GitHub.com/A/B.git/") == "github.com/a/b")
        #expect(key("ssh://git@github.com:22/a/b.git") == "github.com/a/b")
        // A folder on this machine isn't the project's: its first commit is.
        #expect(ProjectMemory.key(origin: "/Users/me/b", firstCommit: "abc") == "commit/abc")
        #expect(ProjectMemory.key(origin: "file:///Users/me/b", firstCommit: "abc") == "commit/abc")
        #expect(ProjectMemory.key(origin: nil, firstCommit: nil) == nil)
        #expect(ProjectMemory.slug("github.com/a/b") == "github.com+a+b")
        #expect(ProjectMemory.isSlug("github.com+a+b") && !ProjectMemory.isSlug("..") && !ProjectMemory.isSlug("a/b") && !ProjectMemory.isSlug(""))
        #expect(ProjectMemory.escaped("/Users/me/.x/b_c") == "-Users-me--x-b-c")
    }

    @Test func mergingKeepsTheNewerNote() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("abmemory-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let note = { (name: String, modified: Int64, text: String) in ProjectMemory.File(name: name, modified: modified, data: Data(text.utf8)) }
        #expect(ProjectMemory.merge([note("MEMORY.md", 2_000_000, "newer"), note("topic.md", 1_000_000, "topic")], into: folder) == 2)
        #expect(ProjectMemory.merge([note("MEMORY.md", 1_000_000, "older"), note("../escape.md", 3_000_000, "no"), note(".hidden", 3_000_000, "no")], into: folder) == 0)
        #expect(try String(contentsOf: folder.appendingPathComponent("MEMORY.md"), encoding: .utf8) == "newer")
        #expect(ProjectMemory.merge([note("topic.md", 1_500_000, "topic, later")], into: folder) == 1)
        #expect(ProjectMemory.files(in: folder).map { "\($0.name) \($0.modified)" } == ["MEMORY.md 2000000", "topic.md 1500000"])
        #expect(!FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().appendingPathComponent("escape.md").path))
    }

    @Test func migrationMergesEachOldFolderOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("abmigrate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("old"), folder = root.appendingPathComponent("memory/github.com+a+b")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: old.appendingPathComponent("MEMORY.md"))
        ProjectMemory.migrate([old], into: folder)
        #expect(try String(contentsOf: folder.appendingPathComponent("MEMORY.md"), encoding: .utf8) == "kept")
        #expect(FileManager.default.fileExists(atPath: old.appendingPathComponent("MEMORY.md").path))
        // Deleted by an agent since: the old folder doesn't bring it back.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("MEMORY.md"))
        ProjectMemory.migrate([old], into: folder)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("MEMORY.md").path))
    }
}
