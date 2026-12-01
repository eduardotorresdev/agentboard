import AgentRuntime
import Foundation
import Orchestration

/// One bubble: who wrote it and its text.
struct ChatMessage: Hashable {
    enum Role { case user, agent }
    let role: Role
    let text: String
}

/// Reads an agent's conversation from the file its program writes: Claude Code's transcript or
/// Codex's rollout, text turns only (no tool calls or results).
enum ChatTranscript {
    /// Where the agent's conversation is, if it has one yet.
    // shortcut: this Mac's files only; an agent on another host shows no messages until its
    // transcript is read over the host link.
    static func file(of agent: AgentRecord) -> URL? {
        let id = (agent.conversation ?? agent.id).uuidString.lowercased()
        let files = FileManager.default
        if agent.providerID == "codex" {
            let home = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex"
            let walk = files.enumerator(atPath: home + "/sessions")
            while let file = walk?.nextObject() as? String {
                if file.hasSuffix("-\(id).jsonl") { return URL(fileURLWithPath: home + "/sessions/" + file) }
            }
            return nil
        }
        let root = (OrganizationHome.claudeDirectory(agent.organization) ?? URL(fileURLWithPath: NSHomeDirectory() + "/.claude"))
            .appendingPathComponent("projects")
        for folder in (try? files.contentsOfDirectory(atPath: root.path)) ?? [] {
            let url = root.appendingPathComponent(folder).appendingPathComponent(id + ".jsonl")
            if files.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// The last `limit` bytes of the file, from its first whole line.
    static func tail(of url: URL, limit: Int = 1 << 20) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(limit) ? size - UInt64(limit) : 0
        try? handle.seek(toOffset: start)
        let text = String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
        guard start > 0, let newline = text.firstIndex(of: "\n") else { return text }
        return String(text[text.index(after: newline)...])
    }

    /// The text turns of a Claude Code transcript or a Codex rollout, oldest first.
    static func messages(_ jsonl: String) -> [ChatMessage] {
        jsonl.split(separator: "\n").compactMap { line in
            guard let entry = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return nil }
            // Codex: {"type":"response_item","payload":{"type":"message","role":…,"content":[…]}}
            if entry["type"] as? String == "response_item" {
                guard let payload = entry["payload"] as? [String: Any], payload["type"] as? String == "message",
                      let role = payload["role"] as? String, role == "user" || role == "assistant" else { return nil }
                return message(role: role, content: payload["content"])
            }
            // Claude Code: {"type":"user"|"assistant","message":{"content":"…"|[…]}}
            guard let type = entry["type"] as? String, type == "user" || type == "assistant",
                  entry["isSidechain"] as? Bool != true, entry["isMeta"] as? Bool != true,
                  let body = entry["message"] as? [String: Any] else { return nil }
            return message(role: type, content: body["content"])
        }
    }

    private static func message(role: String, content: Any?) -> ChatMessage? {
        let text: String
        if let plain = content as? String {
            text = plain
        } else if let blocks = content as? [[String: Any]] {
            text = blocks.filter { ["text", "input_text", "output_text"].contains($0["type"] as? String ?? "") }
                .compactMap { $0["text"] as? String }.joined(separator: "\n\n")
        } else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Tags are the programs' own context (commands, environment, reminders), not the user's words.
        guard !trimmed.isEmpty, !trimmed.hasPrefix("<") else { return nil }
        return ChatMessage(role: role == "user" ? .user : .agent, text: trimmed)
    }

    /// Paths of pictures the text names that exist on this Mac.
    static func imagePaths(in text: String) -> [String] {
        let pattern = #"(/[^\s'"`()\[\]]+\.(?:png|jpe?g|gif|webp|heic|tiff?))"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        var seen = Set<String>()
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let path = String(text[range])
            return FileManager.default.fileExists(atPath: path) && seen.insert(path).inserted ? path : nil
        }
    }
}
