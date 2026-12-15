import Foundation
import Testing
@testable import AgentBoard

@Suite struct SessionTransferTests {
    let id = UUID()

    private func run(_ script: String, home: URL) throws -> (status: Int32, files: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script + " | tar -tzf - | sort"]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init))
    }

    private func home(_ paths: [String]) throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
        for path in paths {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        return home
    }

    @Test func escapesClaudeFolders() {
        #expect(SessionTransfer.escapeClaudeFolder("/Users/ed/.superset/my ws/a-b") == "-Users-ed--superset-my-ws-a-b")
    }

    @Test func rewritesTheFolderAndItsChildrenOnly() {
        let text = #"{"cwd":"/a/ws1","f":"/a/ws1/src","g":"/a/ws10","h":"/a/ws1-old","e":"\/a\/ws1\/x","e2":"\/a\/ws10"}"#
        #expect(SessionTransfer.rewrite(text, from: "/a/ws1", to: "/b/new")
                == #"{"cwd":"/b/new","f":"/b/new/src","g":"/a/ws10","h":"/a/ws1-old","e":"\/b\/new\/x","e2":"\/a\/ws10"}"#)
    }

    @Test func packsEachProvidersFiles() throws {
        let cases: [(String, [String], [String])] = [
            ("claude", [".claude/projects/-old/\(id.uuidString.lowercased()).jsonl", ".claude/projects/-old/\(id.uuidString.lowercased())/sub/a.json", ".claude/projects/-old/other.jsonl"],
             [".claude/projects/-old/\(id.uuidString.lowercased()).jsonl", ".claude/projects/-old/\(id.uuidString.lowercased())/sub/a.json"]),
            ("codex", [".codex/sessions/2026/01/02/rollout-t-\(id.uuidString.lowercased()).jsonl", ".codex/sessions/2026/01/02/rollout-t-other.jsonl"],
             [".codex/sessions/2026/01/02/rollout-t-\(id.uuidString.lowercased()).jsonl"]),
            ("antigravity", [".gemini/antigravity-cli/brain/\(id.uuidString.lowercased())/x", ".gemini/antigravity-cli/conversations/\(id.uuidString.lowercased()).db", ".gemini/antigravity-cli/annotations/\(id.uuidString.lowercased()).pbtxt", ".gemini/antigravity-cli/conversations/other.db"],
             [".gemini/antigravity-cli/brain/\(id.uuidString.lowercased())/x", ".gemini/antigravity-cli/conversations/\(id.uuidString.lowercased()).db", ".gemini/antigravity-cli/annotations/\(id.uuidString.lowercased()).pbtxt"]),
            ("copilot", [".copilot/session-state/\(id.uuidString.lowercased())/workspace.yaml", ".copilot/session-state/other/workspace.yaml"],
             [".copilot/session-state/\(id.uuidString.lowercased())/workspace.yaml"]),
        ]
        for (provider, present, expected) in cases {
            let root = try home(present)
            defer { try? FileManager.default.removeItem(at: root) }
            let ran = try run(SessionTransfer.packScript(providerID: provider, id: id)!, home: root)
            let files = Set(ran.files.filter { !$0.hasSuffix("/") })
            #expect(files == Set(expected), "\(provider)")
        }
    }

    @Test func saysWhenThereIsNothingToCarry() throws {
        let root = try home([])
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for provider in ["claude", "codex", "antigravity", "copilot"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", SessionTransfer.packScript(providerID: provider, id: id)!]
            process.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == SessionTransfer.nothingToCarry, "\(provider)")
        }
        #expect(SessionTransfer.packScript(providerID: "runner", id: id) == nil)
    }
}
