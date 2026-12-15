import Foundation

/// Carries agents' conversations from one machine to another, rewritten for the workspace's new folder.
enum SessionTransfer {
    /// An agent conversation to carry along: its provider and id.
    struct Conversation: Sendable {
        let providerID: String
        let id: UUID
        /// The card's name, for messages.
        let name: String
    }

    /// `packScript` exits with this when the agent has no conversation on disk (never used).
    static let nothingToCarry: Int32 = 3

    /// Copies each conversation from `from`'s machine to `to`'s, rewritten from `sourceFolder` to `destinationFolder`.
    /// Returns the names of the cards whose conversation could not be carried; one never used has none, which is fine.
    @MainActor
    static func copy(_ conversations: [Conversation], from: AgentStore, sourceFolder: String, to: AgentStore, destinationFolder: String) async -> [String] {
        var failed: [String] = []
        for conversation in conversations {
            guard let script = packScript(providerID: conversation.providerID, id: conversation.id) else { continue }
            // shortcut: the archive is whole in memory, capped by the host's 64 MiB output; a longer conversation fails.
            guard let packed = await from.run("sh", ["-c", script], bulk: true, patience: 16 * 60) else { failed.append(conversation.name); continue }
            if packed.status == nothingToCarry { continue }
            guard packed.status == 0, packed.output.count < 64 * 1024 * 1024 - 1,
                  let rewritten = await Task.detached(operation: {
                      rewriteArchive(packed.output, claude: conversation.providerID == "claude", from: sourceFolder, to: destinationFolder)
                  }).value,
                  let landed = await to.run("sh", ["-c", #"cd "$HOME" && tar -xzf -"#], input: rewritten, bulk: true, patience: 16 * 60),
                  landed.status == 0
            else { failed.append(conversation.name); continue }
        }
        return failed
    }

    /// How Claude Code names a folder's project: everything but letters and digits becomes `-`.
    static func escapeClaudeFolder(_ path: String) -> String {
        String(path.unicodeScalars.map { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0)) ? Character($0) : "-" })
    }

    /// `text` with the folder `from` (also in its `\/`-escaped JSON form) replaced by `to`: the folder itself and what is
    /// inside it, never a longer name that merely starts with it.
    static func rewrite(_ text: String, from: String, to: String) -> String {
        var text = text
        for (old, new) in [(from.replacingOccurrences(of: "/", with: "\\/"), to.replacingOccurrences(of: "/", with: "\\/")), (from, to)] {
            let name = "[A-Za-z0-9._-]"
            guard let pattern = try? NSRegularExpression(pattern: "(?<!\(name))" + NSRegularExpression.escapedPattern(for: old) + "(?!\(name))") else { continue }
            text = pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: NSRegularExpression.escapedTemplate(for: new))
        }
        return text
    }

    /// A shell script (run with the machine's home as `$HOME`) that prints a gzip tar of the conversation's files on stdout
    /// and exits `nothingToCarry` when there are none; nil for a provider without a conversation.
    // shortcut: Codex and Copilot are looked for in their default homes (~/.codex, ~/.copilot), not CODEX_HOME / COPILOT_HOME; upgrade if hosts set them.
    static func packScript(providerID: String, id: UUID) -> String? {
        let id = id.uuidString.lowercased()
        let globs: [String]
        switch providerID {
        case "claude": globs = [".claude/projects/*/\(id).jsonl", ".claude/projects/*/\(id)"]
        case "codex": globs = [".codex/sessions/*/*/*/rollout-*-\(id).jsonl"]
        case "antigravity": globs = [".gemini/antigravity-cli/brain/\(id)", ".gemini/antigravity-cli/conversations/\(id).db", ".gemini/antigravity-cli/annotations/\(id).pbtxt"]
        case "copilot": globs = [".copilot/session-state/\(id)"]
        default: return nil
        }
        return """
        cd "$HOME" || exit 1
        set --
        for p in \(globs.joined(separator: " ")); do [ -e "$p" ] && set -- "$@" "$p"; done
        [ $# -gt 0 ] || exit \(nothingToCarry)
        if tar --version 2>/dev/null | grep -q bsdtar; then COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata -czf - "$@"; else tar -czf - "$@"; fi
        """
    }

    private static let textExtensions: Set<String> = ["jsonl", "json", "yaml", "yml", "md"]

    /// Unpacks `archive` in a temporary folder, moves Claude's files under the destination's project folder, rewrites the
    /// folder in text files and packs it again; nil when a step fails.
    private static func rewriteArchive(_ archive: Data, claude: Bool, from: String, to: String) -> Data? {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("session-transfer-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        do {
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            guard tar(["-xzf", "-", "-C", root.path], input: archive) != nil else { return nil }
            if claude {
                let projects = root.appendingPathComponent(".claude/projects")
                let target = projects.appendingPathComponent(escapeClaudeFolder(to))
                for folder in try files.contentsOfDirectory(atPath: projects.path) where folder != target.lastPathComponent {
                    let old = projects.appendingPathComponent(folder)
                    try files.createDirectory(at: target, withIntermediateDirectories: true)
                    for item in try files.contentsOfDirectory(atPath: old.path) {
                        try files.moveItem(at: old.appendingPathComponent(item), to: target.appendingPathComponent(item))
                    }
                    try files.removeItem(at: old)
                }
            }
            for case let url as URL in files.enumerator(at: root, includingPropertiesForKeys: nil) ?? NSEnumerator()
            where textExtensions.contains(url.pathExtension) {
                // Lossy decoding would corrupt a file with stray bytes; those are left as they are.
                guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { continue }
                let changed = rewrite(text, from: from, to: to)
                if changed != text { try Data(changed.utf8).write(to: url) }
            }
            return tar(["-czf", "-", "-C", root.path, "."])
        } catch {
            return nil
        }
    }

    /// Runs the Mac's tar without macOS metadata, returning what it printed; nil when it fails.
    private static func tar(_ arguments: [String], input: Data? = nil) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = (arguments.contains("-czf") ? ["--no-xattrs", "--no-mac-metadata"] : []) + arguments
        process.environment = ["COPYFILE_DISABLE": "1"]
        // Files, not pipes: a big archive on a pipe would deadlock against this thread.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("tar-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let inURL = scratch.appendingPathExtension("in"), outURL = scratch.appendingPathExtension("out")
        defer { try? FileManager.default.removeItem(at: inURL); try? FileManager.default.removeItem(at: outURL) }
        guard (try? Data(input ?? Data()).write(to: inURL)) != nil, FileManager.default.createFile(atPath: outURL.path, contents: nil),
              let reading = try? FileHandle(forReadingFrom: inURL), let writing = try? FileHandle(forWritingTo: outURL) else { return nil }
        process.standardInput = reading
        process.standardOutput = writing
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return try? Data(contentsOf: outURL)
    }
}
