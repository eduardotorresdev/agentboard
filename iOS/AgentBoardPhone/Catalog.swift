import AgentRuntime
import Foundation

/// Where organizations, projects and worktrees come from. Screens read only this, so the
/// source can change without touching them.
@MainActor protocol CatalogSource {
    /// Every worktree the account knows, from any host: the connected ones' git, and the catalog's
    /// list for the rest.
    /// Nil when the account server didn't answer: nothing to go on, so what is shown stays.
    func browse(_ links: [HostLink]) async -> Browse?
}

struct Browse: Equatable, Codable {
    var organizations: [Organization] = []
    var worktrees: [Worktree] = []

    /// `next` in the order this one showed: what both have keeps its slot, what is new goes
    /// after it by project and title, what is gone drops. The catalog's positions still win in `group`.
    func reconciled(_ next: Browse) -> Browse {
        let rank = Dictionary(worktrees.enumerated().map { ($1.id, $0) }, uniquingKeysWith: min)
        var result = next
        result.worktrees = next.worktrees.sorted {
            let (a, b) = (rank[$0.id] ?? .max, rank[$1.id] ?? .max)
            // New ones by name, loose folders (no project) last.
            return a != b ? a < b : ($0.project.isEmpty ? 1 : 0, $0.project, $0.title, $0.host) < ($1.project.isEmpty ? 1 : 0, $1.project, $1.title, $1.host)
        }
        return result
    }

    /// What the screen shows after a load, nil to keep what it shows: the load failed, a host is
    /// still connecting (`settled` false), or it came back empty over something already shown.
    func updated(with next: Browse?, settled: Bool) -> Browse? {
        guard let next else { return nil }
        let showing = !worktrees.isEmpty || !organizations.isEmpty
        // shortcut: an account emptied on purpose keeps its last list until relaunch with no cache; fine while removals are rare.
        if showing, !settled || (next.worktrees.isEmpty && next.organizations.isEmpty) { return nil }
        return reconciled(next)
    }
}

struct Organization: Hashable, Identifiable, Codable {
    /// Nil when nothing says which organization a project is in (no catalog).
    let id: UUID?
    let name: String
    /// Index into the avatar palette, as on the Mac.
    var color: Int = 0
    /// Its avatar image (PNG or JPEG), when it has one.
    var image: Data? = nil
}

extension Organization {
    /// Where worktrees no catalog organization claims go: the Mac's own first organization
    /// (`OrganizationHome.defaultID`, "Default", the first palette color), which it always has.
    static let local = Organization(id: OrganizationHome.defaultID, name: "Default")
}

struct Worktree: Identifiable, Hashable, Codable {
    let path: String
    var branch: String? = nil
    /// The project's name, and its organization when the catalog knows it.
    var project: String = ""
    var organization: UUID? = nil
    /// The host it is on (lowercase id).
    var host: String = ""
    /// The project's own checkout, not an added worktree.
    var isMain = false
    /// The name the user or an agent gave it on the Mac, from the catalog.
    var name: String? = nil
    /// Its place in its project, and the project's in its organization, as the Mac's sidebar has them.
    var position: Int? = nil
    var projectPosition: Int? = nil
    /// Set when the host's core listed it as a loose workspace, wherever its folder is (optional so older saved ones still decode).
    var listedLoose: Bool? = nil
    var id: String { host + ":" + path }
    /// As the Mac's sidebar (`WorktreeTitle`): its name, else "Main" or the folder made readable; never the branch.
    var title: String {
        if let name { return name }
        if isLoose { return LooseWorkspace.defaultTitle }
        if isMain { return "Main" }
        let folder = (path as NSString).lastPathComponent
        let words = folder.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
            .split(separator: " ").joined(separator: " ")
        return words.isEmpty ? folder : words.prefix(1).uppercased() + words.dropFirst()
    }
    /// A workspace of no project (`LooseWorkspace`), shown under its organization, not a project.
    var isLoose: Bool { listedLoose == true || (project.isEmpty && LooseWorkspace.organization(of: path) != nil) }
    /// Project, then worktree, as the Mac's `ProjectStore.Place.title`.
    var place: String { [project, title].filter { !$0.isEmpty }.joined(separator: " - ") }
}

/// Organization → project → worktrees, as the Mac's sidebar has them.
struct OrganizationGroup: Identifiable, Equatable {
    struct Project: Identifiable, Hashable {
        let name: String
        var worktrees: [Worktree]
        /// What the project page lists, as the Mac's sidebar: the checkout is only where workspaces are made from.
        var workspaces: [Worktree] { worktrees.filter { !$0.isMain } }
        var id: String { name }
    }
    let organization: Organization
    var projects: [Project]
    /// Its workspaces of no project, oldest first, as the Mac's sidebar lists them.
    var workspaces: [Worktree] = []
    var id: String { organization.id?.uuidString ?? "" }

    /// Grouped by organization then project, worktrees from every host together. Worktrees whose
    /// organization no catalog entry names go in the Mac's own Default one.
    static func group(_ browse: Browse) -> [OrganizationGroup] {
        let known = Set(browse.organizations.map(\.id))
        let order = Dictionary(browse.worktrees.enumerated().map { ($1.id, $0) }, uniquingKeysWith: min)
        var result = browse.organizations.map { OrganizationGroup(organization: $0, projects: []) }
        for worktree in browse.worktrees {
            let owner = worktree.isLoose ? worktree.organization ?? LooseWorkspace.organization(of: worktree.path) : worktree.organization
            let key = known.contains(owner) ? owner : Organization.local.id
            if !result.contains(where: { $0.organization.id == key }) {
                result.append(OrganizationGroup(organization: .local, projects: []))
            }
            let index = result.firstIndex { $0.organization.id == key }!
            if worktree.isLoose {
                result[index].workspaces.append(worktree)
                continue
            }
            let name = worktree.project.isEmpty ? "Other folders" : worktree.project
            if let p = result[index].projects.firstIndex(where: { $0.name == name }) {
                result[index].projects[p].worktrees.append(worktree)
            } else {
                result[index].projects.append(Project(name: name, worktrees: [worktree]))
            }
        }
        for index in result.indices {
            // As the Mac orders them; what it never placed keeps the order given (the last one shown, `Browse.reconciled`).
            result[index].projects.sort {
                let a = $0.worktrees.compactMap(\.projectPosition).min() ?? .max, b = $1.worktrees.compactMap(\.projectPosition).min() ?? .max
                return a != b ? a < b : order[$0.worktrees[0].id, default: 0] < order[$1.worktrees[0].id, default: 0]
            }
            for p in result[index].projects.indices {
                result[index].projects[p].worktrees.sort { ($0.position ?? .max, order[$0.id, default: 0]) < ($1.position ?? .max, order[$1.id, default: 0]) }
            }
        }
        return result
    }
}

/// The account's catalog (docs/catalog.md) for projects and organizations; each host's git for
/// its worktrees, so the phone doesn't depend on a Mac having listed them.
struct AccountCatalog: CatalogSource {
    let server: AccountServer

    /// The parts of `CatalogDocument` (Sources/AgentBoard/Catalog) the phone reads.
    struct Document: Decodable {
        struct Organization: Decodable { let id: UUID; let name: String; var color: Int? }
        struct Project: Decodable { let organization: UUID; let name: String; let path: String; var position: Int? }
        struct Entry: Decodable { let project: String; let host: String; let path: String; let branch: String?; var isMain: Bool?; var title: String?; var position: Int? }
        let organizations: [Organization]
        let projects: [Project]
        let worktrees: [Entry]
    }

    /// Nil when the server has no catalog (not deployed, or nothing written yet); throws when it didn't answer.
    func document() async throws -> Document? {
        #if DEBUG
        // Whether the server has a catalog for this account at all: status and counts, never the token or contents.
        do {
            let data = try await server.call("GET", "v1/catalog")
            let text = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["document"] as? String
            let decoded = text.flatMap { Data(base64Encoded: $0) }.flatMap { try? JSONDecoder().decode(Document.self, from: $0) }
            DebugTerm.log("catalog: 200, \(decoded?.organizations.count ?? -1) organizations, \(decoded?.projects.count ?? -1) projects")
        } catch let error as AccountServer.ServerError {
            DebugTerm.log("catalog: \(error.status)")
        } catch {
            DebugTerm.log("catalog: no answer")
        }
        #endif
        let answer: Any?
        do { answer = try await fetch("v1/catalog") } catch let error as AccountServer.ServerError where error.status == 404 { return nil }
        guard let text = (answer as? [String: Any])?["document"] as? String, let data = Data(base64Encoded: text) else { return nil }
        return try? JSONDecoder().decode(Document.self, from: data)
    }

    /// An organization's avatar image, when it has one.
    func avatar(_ organization: UUID) async -> Data? {
        (await get("v1/catalog/avatars/\(organization.uuidString.lowercased())")?["image"] as? String).flatMap { Data(base64Encoded: $0) }
    }

    /// Avatar images already brought down, by organization, with their version.
    private static var avatars: [String: (version: Int, image: Data?)] = [:]

    private func get(_ path: String) async -> [String: Any]? { await getAny(path) as? [String: Any] }

    private func getAny(_ path: String) async -> Any? { try? await fetch(path) }

    private func fetch(_ path: String) async throws -> Any? {
        #if DEBUG
        // `-catalogServer <url> -catalogToken <token>`: the catalog alone from another server (a
        // local `wrangler dev`) with its own session; the real token never goes there.
        if let base = DebugLaunch.value("catalogServer").flatMap(URL.init), let token = DebugLaunch.value("catalogToken") {
            var request = URLRequest(url: base.appendingPathComponent(path))
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw AccountServer.ServerError(status: status, code: "http_\(status)") }
            return try? JSONSerialization.jsonObject(with: data)
        }
        #endif
        return try? JSONSerialization.jsonObject(with: try await server.call("GET", path))
    }

    func browse(_ links: [HostLink]) async -> Browse? {
        // Absent (404) is an answer; no answer at all keeps what is shown.
        let document: Document?
        do { document = try await self.document() } catch { return nil }
        var worktrees: [Worktree] = []
        for link in links {
            if link.phase == .connected {
                worktrees += await self.worktrees(on: link, document: document)
            } else {
                // Not reachable: what the catalog last listed for it.
                worktrees += Self.listed(on: link.host.id, in: document)
            }
        }
        // Avatars by version: only the ones that changed since the last look come down again.
        var versions: [String: Int] = [:]
        // Unanswered, every avatar would vanish: keep what is shown instead.
        guard let list = try? await fetch("v1/catalog/avatars") as? [[String: Any]] else { return nil }
        for row in list { if let id = row["organization"] as? String, let version = row["version"] as? Int { versions[id] = version } }
        var organizations: [Organization] = []
        for organization in document?.organizations ?? [] {
            let key = organization.id.uuidString.lowercased()
            var image: Data?
            if let version = versions[key] {
                if let cached = Self.avatars[key], cached.version == version { image = cached.image } else {
                    image = await avatar(organization.id)
                    Self.avatars[key] = (version, image)
                }
            }
            organizations.append(Organization(id: organization.id, name: organization.name, color: organization.color ?? 0, image: image))
        }
        return Browse(organizations: organizations, worktrees: worktrees)
    }

    /// The catalog's worktrees on one host, named after their projects.
    nonisolated static func listed(on hostID: String, in document: Document?) -> [Worktree] {
        let host = hostID.lowercased()
        return (document?.worktrees ?? []).filter { $0.host.lowercased() == host }.map { entry in
            let project = document?.projects.first { $0.path == entry.project }
            return Worktree(path: entry.path, branch: entry.branch, project: project?.name ?? "", organization: project?.organization, host: host,
                            isMain: entry.isMain ?? false, name: entry.title, position: entry.position, projectPosition: project?.position)
        }
    }

    func worktrees(on link: HostLink, document: Document?) async -> [Worktree] {
        let projects = document?.projects ?? []
        var found: [Worktree] = []
        // A host keeps its clone of a project at ~/agentboard/projects/<name>, or <name>-<hash>
        // when two repositories share a name (`GitHost.clone(of:)`). Without a catalog, every
        // clone there is a project named after its folder, in no known organization.
        let script = #"""
        if [ $# -eq 0 ]; then for d in "$HOME"/agentboard/projects/*/; do [ -d "$d" ] || continue; echo "project $(basename "$d")"; git -C "$d" worktree list --porcelain; echo; done; fi
        for p in "$@"; do for d in "$HOME/agentboard/projects/$p" "$HOME/agentboard/projects/$p"-*; do [ -d "$d" ] || continue; echo "project $p"; git -C "$d" worktree list --porcelain; echo; done; done
        """#
        let names = Array(Set(projects.map { ($0.path as NSString).lastPathComponent }))
        if document == nil || !names.isEmpty, let ran = await link.run("sh", ["-c", script, "sh"] + names), ran.status == 0 {
            found = Self.parse(String(decoding: ran.output, as: UTF8.self))
        }
        for index in found.indices {
            if let project = projects.first(where: { ($0.path as NSString).lastPathComponent == found[index].project }) {
                found[index].project = project.name
                found[index].organization = project.organization
                found[index].projectPosition = project.position
            }
        }
        // What the host's board shows (and the catalog lists for it) that git didn't: its loose
        // workspaces, and cards in a folder outside any clone.
        let host = link.host.id.lowercased()
        let loose = await LooseWorkspace.list(on: link).map { Worktree(path: $0.path, organization: $0.organization, host: host, name: $0.name, listedLoose: true) }
        for extra in loose + Self.listed(on: host, in: document) + link.worktrees.map({ Worktree(path: $0, host: host) })
        where !found.contains(where: { $0.path == extra.path }) {
            found.append(extra)
        }
        let listed = Self.listed(on: host, in: document)
        // git and the cards also find agents' own worktrees: only the checkout, loose workspaces
        // and the workspaces the catalog lists show, as in the Mac's sidebar.
        if document != nil { found = found.filter { worktree in worktree.isMain || worktree.isLoose || listed.contains { $0.path == worktree.path } } }
        for index in found.indices {
            found[index].host = host
            let entry = listed.first { $0.path == found[index].path }
            // A loose workspace's name is the board's, not the catalog's.
            if !found[index].isLoose { found[index].name = entry?.name }
            found[index].position = entry?.position
            found[index].projectPosition = found[index].projectPosition ?? entry?.projectPosition
        }
        return found
    }

    /// `project <name>` lines, each followed by `git worktree list --porcelain`.
    nonisolated static func parse(_ output: String) -> [Worktree] {
        var result: [Worktree] = []
        var project = ""
        for block in output.components(separatedBy: "\n\n") {
            var path: String?
            var branch: String?
            for line in block.split(separator: "\n") {
                if line.hasPrefix("project ") { project = String(line.dropFirst(8)) }
                if line.hasPrefix("worktree ") { path = String(line.dropFirst(9)) }
                if line.hasPrefix("branch ") { branch = String(line.dropFirst(7)).replacingOccurrences(of: "refs/heads/", with: "") }
            }
            // git lists the checkout itself first for each project.
            let isMain = !result.contains { $0.project == project }
            if let path, !result.contains(where: { $0.path == path }) { result.append(Worktree(path: path, branch: branch, project: project, isMain: isMain)) }
        }
        return result
    }
}

/// A file the app keeps across launches, in Application Support: unlike Caches, the system never purges it.
enum Stored {
    static func url(_ name: String) -> URL {
        let folder = URL.applicationSupportDirectory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(name)
    }
}

/// The home's last hosts and worktrees (in the order shown), drawn at once on launch while they load again.
enum BrowseCache {
    struct Snapshot: Codable, Equatable { var hosts: [Host]; var browse: Browse }
    private static var file: URL { Stored.url("browse.json") }

    static func load() -> Snapshot? {
        // Where it was kept before Application Support, read once more.
        let data = (try? Data(contentsOf: file)) ?? (try? Data(contentsOf: URL.cachesDirectory.appendingPathComponent("browse.json")))
        return data.flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
    }

    static func save(_ snapshot: Snapshot?) {
        guard let snapshot else { try? FileManager.default.removeItem(at: file); return }
        try? JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
    }
}
