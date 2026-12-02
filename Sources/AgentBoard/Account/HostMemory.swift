import AgentRuntime
import Foundation
import Orchestration

/// A host's project memory, kept in step with this Mac's (`ProjectMemory`): each side takes the
/// other's files it lacks or has older, so a project's agents remember the same things on every
/// machine. Synced when a host's core answers and when an agent there starts or stops.
// shortcut: last writer wins per file, by modification time, and a deletion doesn't travel (the other side brings the file back); merge note by note if agents on two machines edit one at once.
extension AgentStore {
    private struct Export: Decodable {
        let slug: String
        let files: [ProjectMemory.File]
    }

    /// The memory of every project with an agent that keeps one on this host.
    func syncAllMemory() {
        let projects = Set(agents.filter { AgentCatalog.provider(id: $0.providerID)?.keepsMemory == true }
            .map { [$0.organizationID.uuidString, $0.worktree] })
        for project in projects { syncMemory(worktree: project[1], organization: UUID(uuidString: project[0]) ?? OrganizationHome.defaultID) }
    }

    /// The agent's project memory, when it keeps one on this host and its session started or ended.
    func syncMemory(of id: UUID, now state: AgentSession.State) {
        guard state != .running, let record = record(id), AgentCatalog.provider(id: record.providerID)?.keepsMemory == true else { return }
        syncMemory(worktree: record.worktree, organization: record.organizationID)
    }

    /// Takes the host's memory of the worktree's project, then gives it what this Mac has newer.
    private func syncMemory(worktree: String, organization: UUID) {
        guard host != nil else { return }
        let id = organization.uuidString.lowercased()
        Task { [weak self] in
            guard let ran = await self?.run("agentboard", ["memory", "export", id, worktree], bulk: true), ran.status == 0,
                  let theirs = try? JSONDecoder().decode(Export.self, from: ran.output),
                  // What the host names is a folder here: only one of the project memory's own.
                  ProjectMemory.isSlug(theirs.slug) else { return }
            let folder = ProjectMemory.folder(slug: theirs.slug, organization: organization)
            let mine = await Task.detached {
                ProjectMemory.merge(theirs.files, into: folder)
                return ProjectMemory.files(in: folder)
            }.value
            let known = Dictionary(theirs.files.map { ($0.name, $0.modified) }, uniquingKeysWith: max)
            let newer = mine.filter { file in known[file.name].map { $0 < file.modified } ?? true }
            guard !newer.isEmpty, let input = try? JSONEncoder().encode(["files": newer]) else { return }
            _ = await self?.run("agentboard", ["memory", "import", id, theirs.slug], input: input)
        }
    }
}
