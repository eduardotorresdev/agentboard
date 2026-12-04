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

    /// Whether `path` is a loose workspace's folder, in any organization.
    static func contains(_ path: String) -> Bool {
        guard path.hasPrefix(root) else { return false }
        let parts = Array(path.dropFirst(root.count).split(separator: "/", omittingEmptySubsequences: false).dropFirst())
        return parts == ["board"] || (parts.count == 2 && parts[0] == "workspaces" && !parts[1].isEmpty)
    }

    static let symbol = "scribble.variable"

    /// The Darwin notification posted after another process (the phone, through its host) adds one
    /// to the database: the sidebar reads them again.
    static let changed = "dev.agentboard.workspaces"

    /// What it is called until the user names it.
    static var defaultTitle: String { L("Workspace") }
}
