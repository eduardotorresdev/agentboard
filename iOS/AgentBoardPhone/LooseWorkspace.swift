import Foundation

/// A workspace of no project: a plain folder with no git. Each host's core keeps the list
/// (`workspace.*` intents); the phone reads and adds to it there, then tells a Mac board to reload.
enum LooseWorkspace {
    static let symbol = "scribble.variable"
    static let defaultTitle = "Workspace"
    /// The Darwin notification the Mac's ProjectStore reloads on.
    static let changed = "dev.agentboard.workspaces"

    /// The organization whose loose workspace `path` is (`…/organizations/<id>/workspaces/<name>`,
    /// or its old board `…/organizations/<id>/board`); nil for any other folder.
    static func organization(of path: String) -> UUID? {
        let parts = path.split(separator: "/").map(String.init)
        guard let index = parts.lastIndex(of: "organizations"), index + 1 < parts.count,
              let id = UUID(uuidString: parts[index + 1]) else { return nil }
        let rest = Array(parts[(index + 2)...])
        return rest == ["board"] || (rest.count == 2 && rest[0] == "workspaces") ? id : nil
    }

    /// Prints each loose workspace the host's board lists: path, organization, and the name the
    /// user (or else an agent) gave it, tab-separated, oldest first. Exits 3 on a host with no board database.
    static let listScript = #"""
    f=$(agentboard data-folder 2>/dev/null) || exit 3
    db="${f%/}/agentboard.sqlite"
    [ -f "$db" ] && command -v sqlite3 >/dev/null || exit 3
    sqlite3 -readonly -separator '	' "$db" "SELECT l.path, l.organization, COALESCE(a.alias, t.title, '') FROM loose_workspaces l LEFT JOIN worktree_aliases a ON a.path = l.path LEFT JOIN worktree_titles t ON t.path = l.path ORDER BY l.rowid" 2>/dev/null || exit 3
    """#

    struct Listed: Equatable {
        let path: String
        let organization: UUID?
        let name: String?
    }

    static func parse(_ output: String) -> [Listed] {
        output.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 2, !fields[0].isEmpty else { return nil }
            let name = fields.count > 2 && !fields[2].isEmpty ? fields[2] : nil
            return Listed(path: fields[0], organization: UUID(uuidString: fields[1]), name: name)
        }
    }

    /// The `Listed` of a `workspace.list` / `workspace.create` answer.
    static func listed(_ answer: [String: Any]) -> [Listed] {
        (answer["workspaces"] as? [[String: Any]] ?? []).compactMap { item in
            guard let path = item["path"] as? String, !path.isEmpty else { return nil }
            let title = item["title"] as? String
            return Listed(path: path, organization: (item["organization"] as? String).flatMap(UUID.init(uuidString:)),
                          name: title?.isEmpty == false ? title : nil)
        }
    }

    @MainActor static func list(on link: HostLink) async -> [Listed] {
        do {
            return listed(try await link.ask("workspace.list", [:], timeout: 20))
        } catch let failure as IntentFailure where failure.code == "unknown" {
        } catch { return [] }
        // For cores from before `workspace.*`.
        guard let ran = await link.run("sh", ["-c", listScript]), ran.status == 0 else { return [] }
        return parse(String(decoding: ran.output, as: UTF8.self))
    }

    /// Makes one as the Mac's `ProjectStore.addLooseWorkspace` does: `$1` the organization (lowercase,
    /// its folder's name), `$2` the new folder's name, `$3` the organization as the database keeps it.
    /// Prints the folder.
    static let makeScript = #"""
    f=$(agentboard data-folder 2>/dev/null) || exit 3
    f="${f%/}"; d="$f/organizations/$1/workspaces/$2"
    command -v sqlite3 >/dev/null || exit 3
    mkdir -p "$d" || exit 4
    q=$(printf %s "$d" | sed "s/'/''/g")
    sqlite3 "$f/agentboard.sqlite" ".timeout 3000" "INSERT OR IGNORE INTO loose_workspaces (path, organization) VALUES ('$q', '$3')" >/dev/null || exit 5
    notifyutil -p dev.agentboard.workspaces 2>/dev/null
    printf %s "$d"
    """#

    /// The new workspace's folder on `link`'s host, or nil when it couldn't be made.
    @MainActor static func make(on link: HostLink, organization: UUID) async -> String? {
        do {
            let path = try await link.ask("workspace.create", ["organization": organization.uuidString], timeout: 20)["path"] as? String
            _ = await link.run("sh", ["-c", "notifyutil -p \(changed) 2>/dev/null; true"])
            return path?.isEmpty == false ? path : nil
        } catch let failure as IntentFailure where failure.code == "unknown" {
        } catch { return nil }
        // For cores from before `workspace.*`.
        let arguments = ["-c", makeScript, "sh", organization.uuidString.lowercased(), UUID().uuidString, organization.uuidString]
        guard let ran = await link.run("sh", arguments), ran.status == 0 else { return nil }
        let path = String(decoding: ran.output, as: UTF8.self)
        return path.isEmpty ? nil : path
    }
}
