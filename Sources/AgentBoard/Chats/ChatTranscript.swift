import AgentRuntime
import Foundation
import Orchestration

/// One bubble: who wrote it and its text.
struct ChatMessage: Hashable {
    enum Role { case user, agent }
    let role: Role
    let text: String
    var time: Date? = nil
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
                return message(role: role, content: payload["content"], at: entry["timestamp"])
            }
            // Claude Code: {"type":"user"|"assistant","message":{"content":"…"|[…]}}
            guard let type = entry["type"] as? String, type == "user" || type == "assistant",
                  entry["isSidechain"] as? Bool != true, entry["isMeta"] as? Bool != true,
                  let body = entry["message"] as? [String: Any] else { return nil }
            return message(role: type, content: body["content"], at: entry["timestamp"])
        }
    }

    /// Remote agents: finds the conversation on the agent's host (`known` once found) and
    /// returns its path and the end of it.
    static func remoteTail(of agent: AgentRecord, known: String?, on store: AgentStore) async -> (path: String, text: String)? {
        let id = (agent.conversation ?? agent.id).uuidString.lowercased()
        let script = #"""
        f="$2"; [ -f "$f" ] || f=$( (ls "$HOME"/.claude/projects/*/"$1".jsonl; find "$HOME/.local/share/agentboard" "${CODEX_HOME:-$HOME/.codex}/sessions" \( -name "$1.jsonl" -o -name "*-$1.jsonl" \) ) 2>/dev/null | head -1)
        [ -n "$f" ] || exit 1; printf '%s\n' "$f"; tail -c 262144 "$f"
        """#
        guard let ran = await store.run("sh", ["-c", script, "sh", id, known ?? ""], bulk: true), ran.status == 0 else { return nil }
        let output = String(decoding: ran.output, as: UTF8.self)
        guard let newline = output.firstIndex(of: "\n") else { return nil }
        return (String(output[..<newline]), String(output[output.index(after: newline)...]))
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = format.date(from: text) { return date }
        format.formatOptions = [.withInternetDateTime]
        return format.date(from: text)
    }

    private static func message(role: String, content: Any?, at time: Any?) -> ChatMessage? {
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
        return ChatMessage(role: role == "user" ? .user : .agent, text: trimmed, time: date(time))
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
