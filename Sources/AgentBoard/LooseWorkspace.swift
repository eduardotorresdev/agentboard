import AgentRuntime
import Foundation
import Orchestration

/// A workspace of no project: a folder of its own in the organization's folder, with no git and
/// no branch, where its agents start and set up whatever they need.
enum LooseWorkspace {
    private static var root: String { DataFolder.url.appendingPathComponent("organizations", isDirectory: true).path + "/" }

    /// A new one's folder, made so a card can start in it.
    static func make(in organization: UUID) throws -> Worktree {
        let url = OrganizationHome.folder(organization).appendingPathComponent("workspaces/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return Worktree(path: url.path, branch: nil)
    }

    /// The folder of the user's own board from before loose workspaces: it becomes one, once.
    static func legacyBoard(in organization: UUID) -> String {
        OrganizationHome.folder(organization).appendingPathComponent("board", isDirectory: true).path
    }

    /// A host's loose workspaces' folder, relative to the host's home.
    static let hostFolder = "agentboard/workspaces"

    /// Whether `path` is a loose workspace's folder, in any organization, or on a host.
    static func contains(_ path: String) -> Bool {
        let tail = path.split(separator: "/", omittingEmptySubsequences: false).suffix(3)
        if tail.count == 3, tail.dropLast().joined(separator: "/") == hostFolder, !tail.last!.isEmpty { return true }
        guard path.hasPrefix(root) else { return false }
        let parts = Array(path.dropFirst(root.count).split(separator: "/", omittingEmptySubsequences: false).dropFirst())
        return parts == ["board"] || (parts.count == 2 && parts[0] == "workspaces" && !parts[1].isEmpty) || isProjectBoard(parts)
    }

    /// A project's own board from before loose workspaces (`projects/<id>/board`): kept where it is.
    static func projectBoardID(_ path: String) -> Int64? {
        guard path.hasPrefix(root) else { return nil }
        let parts = Array(path.dropFirst(root.count).split(separator: "/", omittingEmptySubsequences: false).dropFirst())
        return isProjectBoard(parts) ? Int64(parts[1]) : nil
    }

    private static func isProjectBoard(_ parts: [Substring]) -> Bool {
        parts.count == 3 && parts[0] == "projects" && Int64(parts[1]) != nil && parts[2] == "board"
    }

    /// The organization whose folder holds `path`, if it is a loose workspace's.
    static func organization(of path: String) -> UUID? {
        guard contains(path) else { return nil }
        return path.dropFirst(root.count).split(separator: "/").first.flatMap { UUID(uuidString: String($0)) }
    }

    static let symbol = "scribble.variable"

    /// The Darwin notification posted after another process (the phone, through its host) adds one
    /// to the database: the sidebar reads them again.
    static let changed = "dev.agentboard.workspaces"

    /// What it is called until the user names it.
    static var defaultTitle: String { L("Workspace") }
}
