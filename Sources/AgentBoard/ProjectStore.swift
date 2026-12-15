import AgentRuntime
import AppKit
import Foundation
import notify
import Observation
import Orchestration

@MainActor
@Observable
final class ProjectStore {
    /// Every organization, the default one first.
    private(set) var organizations: [Organization] = []
    /// The organization whose projects are shown; kept per data folder.
    private(set) var organizationID: UUID = OrganizationHome.defaultID
    /// The current organization's projects.
    private(set) var projects: [Project] = []
    /// Every organization's VPN profiles, without their secrets (see docs/project-network.md).
    private(set) var vpnProfiles: [UUID: [VpnProfile]] = [:]
    /// Gives projects their networks on Linux hosts, and says how they are doing.
    @ObservationIgnored lazy var networks = NetworkStore(projects: self, secrets: vpnSecrets)
    /// Where VPN profiles' secrets are kept (another in tests).
    @ObservationIgnored let vpnSecrets: VpnSecrets
    /// Workspaces per project, this Mac's then those on the account's hosts: the worktrees the
    /// user made (see `workspaces`). The checkout itself (the project's folder, a host's clone) is
    /// only where they are made from, and agents' own worktrees aren't listed. A missing entry
    /// means the project path is not a git repository.
    var worktrees: [Project.ID: [Worktree]] {
        let known = hosts?.account.hosts ?? []
        var all: [Project.ID: [Worktree]] = [:]
        for project in projects {
            // git lists the checkout first, a host its clone: neither is a workspace.
            guard let listed = local[project.id] else { continue }
            var found = Array(listed.dropFirst())
            for host in known { found += (hostWorktrees[host.id]?[project.path] ?? []).dropFirst() }
            // The core says which are workspaces; the stored ones keep those an offline host or an
            // older core can't tell, and the ones made before workspaces lived in git.
            let kept = workspaces[project.id] ?? []
            all[project.id] = Self.ordered(found.filter { $0.isWorkspace || kept.contains($0.id) }, by: worktreePositions)
        }
        return all
    }
    /// The worktrees the user made as workspaces, by `Worktree.id`, per project.
    private(set) var workspaces: [Project.ID: Set<String>] = [:]
    /// Where the user dragged worktrees in the sidebar, by `Worktree.id`.
    private(set) var worktreePositions: [String: Int] = [:]

    /// `worktrees` as the user ordered them: the ones dragged by their position, the rest after,
    /// in the order given.
    nonisolated static func ordered(_ worktrees: [Worktree], by positions: [String: Int]) -> [Worktree] {
        worktrees.enumerated().sorted { (positions[$0.element.id] ?? .max, $0.offset) < (positions[$1.element.id] ?? .max, $1.offset) }.map(\.element)
    }

    /// Keeps the shown organization's projects in the order of `ids`, as dragged in the sidebar.
    func moveProjects(to ids: [Project.ID]) {
        projects = ids.compactMap { id in projects.first { $0.id == id } } + projects.filter { !ids.contains($0.id) }
        do { try database?.setProjectOrder(ids) } catch { errorMessage = "\(error)" }
    }

    /// Keeps a project's worktrees in the order of `ids` (`Worktree.id`), as dragged in the sidebar.
    func moveWorktrees(to ids: [Worktree.ID]) {
        for (position, id) in ids.enumerated() { worktreePositions[id] = position }
        do { try database?.setWorktreeOrder(ids) } catch { errorMessage = "\(error)" }
    }
    /// The worktrees on this Mac.
    private var local: [Project.ID: [Worktree]] = [:]
    /// What other organizations' projects listed when last shown: switching back shows it at once
    /// while git lists them again.
    @ObservationIgnored private var listedBefore: [Project.ID: [Worktree]] = [:]
    /// Lists again when git adds or removes a worktree of a shown project.
    @ObservationIgnored private lazy var watcher = WorktreeWatcher { [weak self] in self?.listLocalWorktrees() }
    /// What other hosts' clones of the projects hold, by host then project path, as last listed
    /// (see `Database.hostWorktrees`): an offline host's worktrees still show.
    private(set) var hostWorktrees: [UUID: [String: [Worktree]]] = [:]
    /// The account's hosts and their stores, set by the app; without it there is only this Mac.
    @ObservationIgnored weak var hosts: HostStores? {
        // This Mac's core says when a project's worktrees changed, whichever board changed them.
        didSet {
            hosts?.onHostConnect = { [weak self] host in self?.hostConnected(host) }
            hosts?.local.onWorktrees = { [weak self] repository, listed in
                guard let self, let project = projects.first(where: { $0.path == repository }) else { return }
                local[project.id] = listed.map { Worktree(path: $0.path, branch: $0.branch, isWorkspace: $0.workspace == true) }
            }
        }
    }
    /// User-given names for worktrees, keyed by worktree path.
    private(set) var aliases: [String: String] = [:]
    /// Titles agents gave worktrees (see `WorktreeTitle`), keyed by worktree path.
    private(set) var agentTitles: [String: String] = [:]
    var errorMessage: String?
    /// The shown organization's workspaces of no project (see `LooseWorkspace`), oldest first.
    private(set) var looseWorkspaces: [Worktree] = []
    /// This Mac's loose workspaces, of every organization once its core answered, else the shown one's from the database.
    @ObservationIgnored private var localLoose: [IntentWorkspace] = []
    @ObservationIgnored private var localLooseListed = false
    /// Other hosts' loose workspaces, as last listed (see `Database.hostLooseWorkspaces`): an offline host's still show.
    @ObservationIgnored private var hostLoose: [UUID: [IntentWorkspace]] = [:]
    /// The core's title of each loose workspace, by folder.
    @ObservationIgnored private var looseTitles: [String: String] = [:]
    @ObservationIgnored private var workspacesToken: Int32 = 0

    let database: Database?
    /// Title writes go through their own connection on this queue, so a database another
    /// process holds locked (it waits up to the busy timeout, 3 s) never stalls the UI.
    @ObservationIgnored private let titleWriter: TitleWriter?

    /// `databaseURL`: the data folder's database by default; another in tests. `secrets`: the
    /// Keychain by default.
    init(databaseURL: URL? = nil, secrets: VpnSecrets? = nil) {
        vpnSecrets = secrets ?? .standard
        do {
            let url = try databaseURL ?? Database.defaultURL()
            database = try Database(url: url)
            titleWriter = TitleWriter(url: url)
        } catch {
            database = nil
            titleWriter = nil
            errorMessage = L("Failed to open database: \(String(describing: error))")
        }
        if let stored = AppDefaults.shared.string(forKey: Self.organizationKey).flatMap(UUID.init) {
            organizationID = stored
        }
        if database?.madeWorkspaces == true { makeListedWorktreesWorkspaces() }
        if database?.madeLooseWorkspaces == true { keepOldBoards() }
        reload()
        // The phone adds loose workspaces to the database itself, then says so.
        notify_register_dispatch(LooseWorkspace.changed, &workspacesToken, .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload(listing: false) }
        }
    }

    /// Once, when workspaces came: the worktrees the sidebar listed until then (every one but the
    /// checkout, on this Mac and on the hosts) stay listed, as workspaces.
    private func makeListedWorktreesWorkspaces() {
        guard let database else { return }
        let cached = (try? database.hostWorktrees()) ?? [:]
        for organization in (try? database.organizations()) ?? [] {
            for project in (try? database.projects(in: organization.id)) ?? [] {
                var found = Git.worktrees(at: project.path)?.dropFirst().map(\.self) ?? []
                for clones in cached.values { found += (clones[project.path] ?? []).dropFirst() }
                for worktree in found { try? database.addWorkspace(worktree.id, to: project.id) }
            }
        }
    }

    /// Once, when loose workspaces came: each organization's own board, if it was ever opened,
    /// stays as a loose workspace with its cards.
    private func keepOldBoards() {
        guard let database else { return }
        for organization in (try? database.organizations()) ?? [] {
            let board = LooseWorkspace.legacyBoard(in: organization.id)
            if FileManager.default.fileExists(atPath: board) { try? database.addLooseWorkspace(board, to: organization.id) }
        }
    }

    /// Makes a loose workspace in the shown organization on this Mac without its core, and returns it.
    @discardableResult
    func addLooseWorkspace() -> Worktree? {
        do {
            let workspace = try LooseWorkspace.make(in: organizationID)
            try database?.addLooseWorkspace(workspace.path, to: organizationID)
            localLoose.append(IntentWorkspace(path: workspace.path, organization: organizationID.uuidString))
            refreshLooseWorkspaces()
            return workspace
        } catch {
            errorMessage = "\(error)"
            return nil
        }
    }

    /// Makes a loose workspace in the shown organization on `host` (nil: this Mac), where that
    /// machine's core keeps it, and returns it.
    func makeLooseWorkspace(on host: UUID?) async throws -> Worktree {
        let core = if let host { try await hostCore(host) } else { localIntents }
        guard let core else { return try makeLocalLooseWorkspace() }
        let made: IntentResult
        do {
            made = try await core.ask("workspace.create", IntentArgs(organization: organizationID.uuidString))
        } catch let error as IntentError where error.code == "unknown" {
            guard let host else { return try makeLocalLooseWorkspace() }
            throw olderVersion(host)
        }
        guard let workspace = made.workspaces?.first ?? made.path.map({ IntentWorkspace(path: $0, organization: organizationID.uuidString) }) else {
            throw GitError(message: L("The workspace wasn't made."))
        }
        if let host { hostLoose[host, default: []].append(workspace); keepHostLoose(host) } else { localLoose.append(workspace) }
        refreshLooseWorkspaces()
        return Worktree(path: workspace.path, branch: nil, host: host)
    }

    private func makeLocalLooseWorkspace() throws -> Worktree {
        guard let workspace = addLooseWorkspace() else { throw GitError(message: errorMessage ?? "") }
        return workspace
    }

    private func olderVersion(_ host: UUID) -> GitError {
        let name = hosts?.account.hosts.first { $0.id == host }?.name ?? L("the host")
        return GitError(message: L("\(name) runs an older version. Update it to use its workspaces."))
    }

    /// Takes the loose workspace off the sidebar. Its folder stays, so nothing agents made in it is lost.
    func removeLooseWorkspace(_ workspace: Worktree) {
        let host = workspace.host
        guard host != nil || localIntents != nil else { return removeLocalLooseWorkspace(workspace.path) }
        Task {
            do {
                let core = if let host { try await hostCore(host) } else { localIntents }
                do {
                    _ = try await core?.ask("workspace.remove", IntentArgs(path: workspace.path))
                } catch let error as IntentError where error.code == "unknown" {
                    guard let host else { return removeLocalLooseWorkspace(workspace.path) }
                    throw olderVersion(host)
                }
                if let host {
                    hostLoose[host]?.removeAll { $0.path == workspace.path }
                    keepHostLoose(host)
                } else {
                    localLoose.removeAll { $0.path == workspace.path }
                }
                refreshLooseWorkspaces()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func removeLocalLooseWorkspace(_ path: String) {
        do {
            try database?.removeLooseWorkspace(path)
            localLoose.removeAll { $0.path == path }
            refreshLooseWorkspaces()
        } catch {
            errorMessage = "\(error)"
        }
    }

    /// Whether `path` is a loose workspace on `host` (nil: this Mac), in any organization.
    func isLooseWorkspace(path: String, on host: UUID?) -> Bool {
        (host.map { hostLoose[$0] } ?? localLoose)?.contains { $0.path == path } == true
    }

    /// The loose workspaces to show: this Mac's, then each host's in `hostOrder`, of `organization`,
    /// in the order listed.
    nonisolated static func shownLooseWorkspaces(local: [IntentWorkspace], hosts: [UUID: [IntentWorkspace]],
                                                 hostOrder: [UUID], organization: UUID) -> [Worktree] {
        func shown(_ list: [IntentWorkspace], on host: UUID?) -> [Worktree] {
            list.filter { UUID(uuidString: $0.organization) == organization }.map { Worktree(path: $0.path, branch: nil, host: host) }
        }
        return shown(local, on: nil) + hostOrder.flatMap { shown(hosts[$0] ?? [], on: $0) }
    }

    private func refreshLooseWorkspaces() {
        let account = hosts?.account.hosts.map(\.id) ?? []
        let order = account + hostLoose.keys.filter { !account.contains($0) }.sorted { $0.uuidString < $1.uuidString }
        looseWorkspaces = Self.shownLooseWorkspaces(local: localLoose, hosts: hostLoose, hostOrder: order, organization: organizationID)
        looseTitles = Dictionary(((localLoose + hostLoose.values.flatMap { $0 }).compactMap { w in w.title.map { (w.path, $0) } }),
                                 uniquingKeysWith: { first, _ in first })
    }

    private func keepHostLoose(_ host: UUID) {
        try? database?.setHostLooseWorkspaces(hostLoose[host] ?? [], host: host)
    }

    /// Asks this Mac's core which loose workspaces it keeps; until it answers, the database's show.
    private func listLocalLooseWorkspaces() {
        guard hosts != nil else { return }
        Task {
            guard let core = await intentCore(nil),
                  let listed = try? await core.ask("workspace.list", IntentArgs()).workspaces else { return }
            localLoose = listed
            localLooseListed = true
            refreshLooseWorkspaces()
        }
    }

    /// Asks `host`'s core which loose workspaces it keeps. One that can't be reached, or is too old, keeps what was known.
    private func listHostLooseWorkspaces(on host: UUID) async {
        guard let core = await intentCore(host),
              let listed = try? await core.ask("workspace.list", IntentArgs()).workspaces else { return }
        hostLoose[host] = listed
        keepHostLoose(host)
        refreshLooseWorkspaces()
    }

    /// Lists the worktree as one of the project's workspaces. Worktrees agents make for themselves
    /// aren't: they'd fill the sidebar.
    func addWorkspace(_ worktree: Worktree, to project: Project) {
        workspaces[project.id, default: []].insert(worktree.id)
        do { try database?.addWorkspace(worktree.id, to: project.id) } catch { errorMessage = "\(error)" }
    }

    /// Adds the folder at `url` and returns the stored project.
    @discardableResult
    func addProject(at url: URL) -> Project? {
        perform { try $0.insertProject(name: url.lastPathComponent, path: url.path, organization: organizationID) }
        return projects.first { $0.path == url.path }
    }

    /// Adds a project to `organization`, which needn't be the one shown.
    func addProject(at url: URL, to organization: UUID) {
        perform { try $0.insertProject(name: url.lastPathComponent, path: url.path, organization: organization) }
    }

    /// `organization`'s projects, read fresh from the database.
    func projects(in organization: UUID) -> [Project] {
        (try? database?.projects(in: organization)) ?? []
    }

    func removeProject(_ project: Project) {
        perform { try $0.deleteProject(id: project.id) }
    }

    /// The user's name for the worktree, else the title an agent or its creation gave it, else
    /// a fallback that never shows a branch (see `WorktreeTitle`).
    func displayName(of worktree: Worktree) -> String {
        displayName(ofPath: worktree.path)
    }

    /// Where an agent works, for a title: project first, then worktree. A worktree outside
    /// every project, and a loose workspace, have no project.
    struct Place: Equatable {
        var project: String?
        var worktree: String

        var title: String { [project, worktree].compactMap { $0 }.joined(separator: " - ") }
    }

    func place(ofPath path: String) -> Place {
        Place(project: project(ofPath: path)?.name, worktree: displayName(ofPath: path))
    }

    /// The shown project `path` belongs to: its checkout, a workspace or another worktree git lists.
    func project(ofPath path: String) -> Project? {
        LooseWorkspace.contains(path) ? nil : projects.first { project in
            project.path == path || local[project.id]?.contains { $0.path == path } == true
                || worktrees[project.id]?.contains { $0.path == path } == true
        }
    }

    /// The same for a worktree that may not be in the shown organization (Needs you).
    func displayName(ofPath path: String) -> String {
        if LooseWorkspace.contains(path) { return aliases[path] ?? looseTitles[path] ?? LooseWorkspace.defaultTitle }
        // NSString, not URL(fileURLWithPath:): that one asks the disk whether the path is a
        // folder, on every sidebar redraw, and a host's path (/home/…) waits on the automounter.
        return WorktreeTitle.resolve(user: aliases[path], agent: agentTitles[path], folder: (path as NSString).lastPathComponent)
    }

    /// Whether the user named the worktree (since an agent last titled it).
    func isNamedByUser(_ worktree: Worktree) -> Bool {
        aliases[worktree.path] != nil
    }

    /// The user named the worktree in the sidebar, until an agent titles it again. An empty name
    /// goes back to the agents' title.
    func rename(_ worktree: Worktree, to name: String) {
        let alias = WorktreeTitle.clean(name), path = worktree.path, before = aliases[path]
        aliases[path] = alias
        titleWriter?.write({ try $0.setAlias(alias, path: path) }) { [weak self] error in
            guard let self, aliases[path] == alias else { return }
            aliases[path] = before
            errorMessage = "\(error)"
        }
        // The loose workspace's machine keeps the title too, so the phone and other computers show it.
        if LooseWorkspace.contains(path) {
            looseTitles[path] = alias
            let host = worktree.host
            Task {
                let core = if let host { await intentCore(host) } else { localIntents }
                _ = try? await core?.ask("workspace.rename", IntentArgs(name: alias ?? "", path: path))
            }
        }
    }

    enum TitleResult: Equatable {
        case applied
        case unknownWorktree
        /// Nothing visible was left once cleaned, or it would pass for a label the app shows.
        case invalid
        case failed(String)
    }

    /// The name typed when the worktree was created: its first title, which agents may refine
    /// with `worktree_set_title` (unlike a rename, it doesn't lock). `organization`: where the
    /// worktree's project is, when not the shown one.
    @discardableResult
    func setInitialTitle(_ title: String, path: String, in organization: UUID? = nil) -> TitleResult {
        setTitle(title, path: path, in: organization)
    }

    /// An agent's title for the worktree at `path` (in its card's organization). It replaces a
    /// name the user gave: the latest title wins.
    func setAgentTitle(_ title: String, path: String, in organization: UUID? = nil, on host: UUID? = nil) -> TitleResult {
        setTitle(title, path: path, in: organization, on: host)
    }

    private func setTitle(_ title: String, path: String, in organization: UUID?, on host: UUID? = nil) -> TitleResult {
        // A host's worktrees are known for every organization, shown or not.
        let known = host.map { project(ofWorktree: path, on: $0, in: organization ?? organizationID) != nil }
        guard known ?? isWorktree(path, in: organization ?? organizationID) else { return .unknownWorktree }
        guard let title = WorktreeTitle.clean(title) else { return .invalid }
        guard let titleWriter else { return .failed("The app's database isn't open.") }
        let before = agentTitles[path], userBefore = aliases[path]
        agentTitles[path] = title
        aliases[path] = nil
        // Shown at once; a write that fails puts the old titles back.
        titleWriter.write({
            try $0.setWorktreeTitle(title, path: path)
            if userBefore != nil { try $0.setAlias(nil, path: path) }
        }) { [weak self] error in
            guard let self, agentTitles[path] == title else { return }
            agentTitles[path] = before
            if aliases[path] == nil { aliases[path] = userBefore }
            errorMessage = "\(error)"
        }
        return .applied
    }

    /// Waits for the title writes sent so far (tests, before reading the database back).
    func finishTitleWrites() { titleWriter?.finish() }

    /// Whether `path` is a worktree of one of `organization`'s projects.
    private func isWorktree(_ path: String, in organization: UUID) -> Bool {
        if organization == organizationID, local.values.contains(where: { $0.contains { $0.path == path } }) { return true }
        // Agents' worktrees aren't workspaces, so not in `worktrees`: a host's are known from its list.
        return projects(in: organization).contains { project in
            hostWorktrees.values.contains { $0[project.path]?.contains { $0.path == path } == true }
                || Git.worktrees(at: project.path)?.contains { $0.path == path } == true
        }
    }

    /// Adds a workspace on `branch` to the project and returns it.
    func addWorktree(branch: String, to project: Project) throws -> Worktree? {
        let worktree = worktree(at: try Git.addWorktree(branch: branch, to: project.path), in: project)
        if let worktree { addWorkspace(worktree, to: project) }
        return worktree
    }

    /// The project's worktree at `path`, after rereading the project's worktrees (only this
    /// project's, which is one quick git call) so a just-added one is there.
    func worktree(at path: String, in project: Project) -> Worktree? {
        if let list = Git.worktrees(at: project.path) { local[project.id] = list }
        // git reports the path resolved (e.g. /private/var for /var): match on the folder.
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return local[project.id]?.first {
            URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == resolved
        }
    }

    func removeWorktree(_ worktree: Worktree, from project: Project, force: Bool) {
        if let host = worktree.host {
            Task {
                do {
                    try await removeOnHost(worktree, from: project.path, on: host, force: force)
                    forget(worktree)
                } catch {
                    errorMessage = error.localizedDescription
                }
                await listHostWorktrees(of: project.path, on: host)
            }
            return
        }
        if let core = localIntents {
            Task {
                do {
                    _ = try await core.ask("worktree.remove", IntentArgs(project: project.path, worktree: worktree.path, force: force))
                    forget(worktree)
                } catch {
                    errorMessage = error.localizedDescription
                }
                reload()
            }
            return
        }
        do {
            try Git.removeWorktree(at: worktree.path, from: project.path, force: force)
            forget(worktree)
        } catch {
            errorMessage = error.localizedDescription
        }
        reload()
    }

    /// Removes it off the main thread and throws git's words when it can't (the agents' tool;
    /// the sidebar's `removeWorktree` shows them in `errorMessage`).
    func remove(_ worktree: Worktree, from project: Project, force: Bool) async throws {
        let repository = project.path
        if let host = worktree.host {
            try await removeOnHost(worktree, from: repository, on: host, force: force)
            await listHostWorktrees(of: repository, on: host)
        } else if let core = localIntents {
            _ = try await core.ask("worktree.remove", IntentArgs(project: repository, worktree: worktree.path, force: force))
            reload()
        } else {
            try await Task.detached { try Git.removeWorktree(at: worktree.path, from: repository, force: force) }.value
            reload()
        }
        forget(worktree)
    }

    /// A worktree made again at this path starts without the old one's titles, and isn't a
    /// workspace unless the user makes it one.
    private func forget(_ worktree: Worktree) {
        try? database?.forgetWorktreeNames(path: worktree.path)
        try? database?.removeWorkspace(worktree.id)
        for project in workspaces.keys { workspaces[project]?.remove(worktree.id) }
    }

    /// Pulls the worktree's branch where the worktree is, off the main thread; git's own words
    /// show when it can't.
    @discardableResult
    func pull(_ worktree: Worktree) -> Task<Void, Never> {
        Task {
            do {
                if let host = worktree.host {
                    _ = try await hostCore(host).ask("git.pull", IntentArgs(worktree: worktree.path))
                } else if let core = localIntents {
                    _ = try await core.ask("git.pull", IntentArgs(worktree: worktree.path))
                } else {
                    try await Task.detached { try Git.pull(at: worktree.path) }.value
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Saves the worktree's work to the remote, then removes it; stops at the first failure.
    func commitPushAndRemove(_ worktree: Worktree, from project: Project) {
        let message = "Save work before removing the worktree"
        if worktree.host != nil || localIntents != nil {
            Task {
                do {
                    let core: AgentStore? = if let host = worktree.host { try await hostCore(host) } else { localIntents }
                    _ = try await core?.ask("git.commitAndPush", IntentArgs(worktree: worktree.path, message: message))
                    removeWorktree(worktree, from: project, force: false)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            return
        }
        do {
            try Git.commitAndPush(at: worktree.path, message: message)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        removeWorktree(worktree, from: project, force: false)
    }

    /// `listing`: false shows what was listed before (none yet: no rows) and leaves git to the caller.
    func reload(listing: Bool = true) {
        guard let database else { return }
        do {
            organizations = try database.organizations()
            if !organizations.contains(where: { $0.id == organizationID }) { organizationID = OrganizationHome.defaultID }
            projects = try database.projects(in: organizationID)
            watcher.watch(projects.map(\.path))
            if !localLooseListed {
                localLoose = try database.looseWorkspaces(in: organizationID).map { IntentWorkspace(path: $0, organization: organizationID.uuidString) }
            }
            hostLoose = try database.hostLooseWorkspaces()
            refreshLooseWorkspaces()
            listLocalLooseWorkspaces()
            // Names of paths missing on disk stay: a volume may be unmounted. Only removing the
            // worktree in the app forgets them.
            aliases = try database.aliases()
            agentTitles = try database.worktreeTitles()
            local = projects.reduce(into: [:]) { $0[$1.id] = listing ? Git.worktrees(at: $1.path) : listedBefore[$1.id] ?? [] }
            hostWorktrees = try database.hostWorktrees()
            vpnProfiles = try database.vpnProfiles()
            worktreePositions = try database.worktreePositions()
            workspaces = try database.workspaces()
        } catch {
            errorMessage = "\(error)"
        }
    }

    // MARK: Other hosts

    /// `host`'s core answered: what its clones of every project hold is listed once (a clone
    /// made from another computer shows then); after that its core pushes `worktrees` when they
    /// change. Nothing polls.
    func hostConnected(_ host: UUID) {
        networks.hostConnected(host)
        Task { await listHostLooseWorkspaces(on: host) }
        for repository in Set(projects.map(\.path)) {
            Task { await listHostWorktrees(of: repository, on: host) }
        }
    }

    /// `host`'s core when it takes intents (docs/bus.md), so the work is done there in one
    /// round trip; nil for one that predates them. Hears the worktrees that core says changed.
    func intentCore(_ host: UUID?) async -> AgentStore? {
        guard let hosts else { return nil }
        let store = hosts.store(for: host)
        let deadline = Date().addingTimeInterval(8)
        while store.core == nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        guard store.speaksIntents else { return nil }
        if let host, store.onWorktrees == nil {
            store.onWorktrees = { [weak self] repository, listed in
                self?.keep(listed.map { Worktree(path: $0.path, branch: $0.branch, host: host, isWorkspace: $0.workspace == true) }, of: repository, on: host)
            }
        }
        return store
    }

    /// This Mac's core when it takes intents, connected now; nil does git here, as before.
    var localIntents: AgentStore? {
        guard let store = hosts?.local, store.speaksIntents else { return nil }
        return store
    }

    /// The arguments that find the project at `repository` (on this Mac) on `host`: its folder
    /// and, for another host, the origin its clone is made from.
    func intentArgs(_ repository: String, on host: UUID?, worktree: String? = nil, force: Bool? = nil) async -> IntentArgs {
        let origin = host == nil ? nil : await Task.detached { Git.originURL(of: repository) }.value
        // This Mac's core can't give a project a network: only another host is told.
        return IntentArgs(project: repository, origin: origin, worktree: worktree, force: force,
                          network: host == nil ? nil : ownNetwork(ofRepository: repository))
    }

    /// The network of the project at `repository`, when it isn't the host's: what every intent
    /// about it carries.
    func ownNetwork(ofRepository repository: String) -> ProjectNetwork? {
        let network = projects.first { $0.path == repository }?.network
            ?? ((try? database?.projectsWithOwnNetwork()) ?? []).first { $0.path == repository }?.network
        return network?.isOwn == true ? network : nil
    }

    private func removeOnHost(_ worktree: Worktree, from repository: String, on host: UUID, force: Bool) async throws {
        _ = try await hostCore(host).ask("worktree.remove", await intentArgs(repository, on: host, worktree: worktree.path, force: force))
    }

    /// `host`'s core, or why it can't do the work: offline, or too old to take intents.
    func hostCore(_ host: UUID) async throws -> AgentStore {
        if let core = await intentCore(host) { return core }
        let name = hosts?.account.hosts.first { $0.id == host }?.name ?? L("the host")
        if hosts?.store(for: host).core != nil { throw olderVersion(host) }
        throw GitError(message: L("Couldn't reach \(name). It may be offline."))
    }

    /// Makes a worktree on `branch` in `host`'s clone of the project at `repository`, made from
    /// origin on first use; a new branch starts where it would on this Mac, as origin has it.
    func createWorktree(branch: String, in repository: String, on host: UUID) async throws -> Git.CreatedWorktree {
        let core = try await hostCore(host)
        var args = await intentArgs(repository, on: host)
        guard args.origin != nil else {
            throw GitError(message: L("This project has no origin remote, so its workspaces can only be on this Mac."))
        }
        args.branch = branch
        if case .newBranch(let base) = await Task.detached(operation: { Git.worktreeStart(for: branch, in: repository) }).value { args.base = base }
        let made = try await core.ask("worktree.create", args, patience: 180)
        return Git.CreatedWorktree(path: made.path ?? "", warning: made.warning)
    }

    /// What removing the worktree would lose, asked where it is.
    func pendingWork(_ worktree: Worktree) async -> Git.PendingWork? {
        let core = if let host = worktree.host { await intentCore(host) } else { localIntents }
        if let core {
            guard let answer = try? await core.ask("worktree.pendingWork", IntentArgs(worktree: worktree.path)) else { return nil }
            return Git.PendingWork(changedFiles: answer.changedFiles ?? 0, unpushedCommits: answer.unpushedCommits ?? 0)
        }
        guard worktree.host == nil else { return nil }
        return await Task.detached { Git.pendingWork(at: worktree.path) }.value
    }

    /// Reads what `host`'s clone of the project at `repository` holds, and keeps it. A host
    /// that can't be reached keeps what was known; a clone that is gone is forgotten.
    private func listHostWorktrees(of repository: String, on host: UUID) async {
        if let core = await intentCore(host) {
            guard let listed = try? await core.ask("worktree.list", await intentArgs(repository, on: host)).worktrees else { return }
            keep(listed.map { Worktree(path: $0.path, branch: $0.branch, host: host, isWorkspace: $0.workspace == true) }, of: repository, on: host)
        }
    }

    /// What `host`'s clone of the project at `repository` holds now; an empty list forgets it.
    func keep(_ worktrees: [Worktree], of repository: String, on host: UUID) {
        // Stored, so the host's workspaces still show while it is offline (the cached list has no flag).
        for project in projects where project.path == repository {
            for worktree in worktrees where worktree.isWorkspace && workspaces[project.id]?.contains(worktree.id) != true {
                addWorkspace(worktree, to: project)
            }
        }
        guard (hostWorktrees[host]?[repository] ?? []) != worktrees else { return }
        hostWorktrees[host, default: [:]][repository] = worktrees.isEmpty ? nil : worktrees
        try? database?.setHostWorktrees(worktrees, host: host, project: repository)
    }

    /// The worktree just made at `path` in `host`'s clone of the project, after listing the
    /// clone again so the sidebar shows it.
    func hostWorktree(at path: String, branch: String?, on host: UUID, in project: Project) async -> Worktree {
        await listHostWorktrees(of: project.path, on: host)
        // git may report the path resolved: a clone has one worktree per branch, so that tells too.
        let listed = hostWorktrees[host]?[project.path] ?? []
        return listed.first { $0.path == path } ?? listed.first { branch != nil && $0.branch == branch }
            ?? Worktree(path: path, branch: branch, host: host)
    }

    /// The project `path` is a worktree of, on `host` (nil: this Mac), among `organization`'s.
    func project(ofWorktree path: String, on host: UUID?, in organization: UUID) -> Project? {
        projects(in: organization).first { project in
            if let host { return hostWorktrees[host]?[project.path]?.contains { $0.path == path } == true }
            return project.path == path || Git.worktrees(at: project.path)?.contains { $0.path == path } == true
        }
    }

    // MARK: Networks

    /// The organization's VPN profiles, oldest first.
    func vpnProfiles(in organization: UUID) -> [VpnProfile] { vpnProfiles[organization] ?? [] }

    /// The profile with this id, in any organization.
    func vpnProfile(_ id: String) -> VpnProfile? { vpnProfiles.values.lazy.flatMap { $0 }.first { $0.id == id } }

    /// Keeps the profile in the organization. `secret` is what the user typed: a field left empty
    /// keeps what the Keychain holds. Linux hosts that use the profile are told.
    func saveVpnProfile(_ profile: VpnProfile, in organization: UUID, secret: VpnSecret?) {
        do {
            try database?.saveVpnProfile(profile, organization: organization)
            vpnProfiles = try database?.vpnProfiles() ?? vpnProfiles
        } catch {
            errorMessage = "\(error)"
            return
        }
        networks.profileSaved(profile, secret: secret)
    }

    /// Removes the profile and its secret; the projects that used it go back to the host's network.
    func removeVpnProfile(_ profile: VpnProfile) {
        let users = ((try? database?.projectsWithOwnNetwork()) ?? []).filter { $0.network.profile == profile.id }
        do {
            try database?.deleteVpnProfile(id: profile.id)
            vpnProfiles = try database?.vpnProfiles() ?? vpnProfiles
        } catch {
            errorMessage = "\(error)"
            return
        }
        for index in projects.indices where projects[index].network.profile == profile.id { projects[index].network = .host }
        networks.profileRemoved(profile.id, projects: users.map { user -> Project in var reset = user; reset.network = .host; return reset })
    }

    /// Sets how the project reaches the network on Linux hosts, which every connected one is told.
    func setNetwork(_ network: ProjectNetwork, of project: Project) {
        guard project.network != network else { return }
        do {
            try database?.setProjectNetwork(network, project: project.id)
        } catch {
            errorMessage = "\(error)"
            return
        }
        var changed = project
        changed.network = network
        if let index = projects.firstIndex(where: { $0.id == project.id }) { projects[index].network = network }
        networks.projectChanged(changed)
    }

    // MARK: Organizations

    private static var organizationKey: String { "organization:" + DataFolder.url.path }

    var organization: Organization? { organizations.first { $0.id == organizationID } }

    func selectOrganization(_ id: UUID) {
        guard id != organizationID else { return }
        organizationID = id
        AppDefaults.shared.set(id.uuidString, forKey: Self.organizationKey)
        listedBefore.merge(local) { $1 }
        // git runs once per project: off the main thread, so a switch never waits on it.
        reload(listing: false)
        listLocalWorktrees()
    }

    /// Lists the shown projects' worktrees off the main thread, then keeps what changed, unless
    /// another organization came forward meanwhile.
    private func listLocalWorktrees() {
        let shown = projects, organization = organizationID
        Task {
            let listed = await Task.detached {
                shown.reduce(into: [Project.ID: [Worktree]]()) { $0[$1.id] = Git.worktrees(at: $1.path) }
            }.value
            guard organizationID == organization else { return }
            for project in shown where local[project.id] != listed[project.id] { local[project.id] = listed[project.id] }
        }
    }

    /// Adds an organization signed in as `~/.claude` is, and switches to it.
    @discardableResult
    func addOrganization(named name: String) -> Organization {
        let organization = Organization(id: UUID(), name: name, color: organizations.count % OrganizationAvatar.palette.count)
        perform { try $0.saveOrganization(organization) }
        // Copying the login may ask for keychain access: off the main thread.
        Task.detached(priority: .userInitiated) { OrganizationHome.prepare(organization.id) }
        selectOrganization(organization.id)
        return organization
    }

    func updateOrganization(_ organization: Organization) {
        perform { try $0.saveOrganization(organization) }
    }

    /// Copies the image at `url` into the organization's folder and uses it as its avatar.
    func setIcon(of organization: Organization, from url: URL) {
        guard let image = NSImage(contentsOf: url), let png = image.squarePNG(side: 128) else {
            errorMessage = L("That file isn't an image.")
            return
        }
        let folder = OrganizationHome.folder(organization.id)
        // A new name each time, so the avatar doesn't show a cached old image.
        let file = folder.appendingPathComponent("icon-\(UUID().uuidString.prefix(8)).png")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try png.write(to: file)
        } catch {
            errorMessage = "\(error)"
            return
        }
        if let old = organization.icon { try? FileManager.default.removeItem(atPath: old) }
        var updated = organization
        updated.icon = file.path
        updateOrganization(updated)
    }

    func clearIcon(of organization: Organization) {
        if let old = organization.icon { try? FileManager.default.removeItem(atPath: old) }
        var updated = organization
        updated.icon = nil
        updateOrganization(updated)
    }

    /// Removes an organization and its project list (the projects stay on disk, and its
    /// folder, with its login, stays too). The default one can't be removed.
    func removeOrganization(_ organization: Organization) {
        guard !organization.isDefault else { return }
        if organization.id == organizationID { selectOrganization(OrganizationHome.defaultID) }
        for profile in vpnProfiles(in: organization.id) { removeVpnProfile(profile) }
        perform { try $0.deleteOrganization(id: organization.id) }
    }

    private func perform(_ change: (Database) throws -> Void) {
        guard let database else { return }
        do {
            try change(database)
        } catch {
            errorMessage = "\(error)"
        }
        reload()
    }
}

/// Writes worktree titles on a queue of its own, through a connection only that queue uses.
private final class TitleWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "worktree-titles", qos: .userInitiated)
    private let url: URL
    private var database: Database?

    init(url: URL) { self.url = url }

    /// `failed` runs on the main actor when the write throws.
    func write(_ body: @escaping (Database) throws -> Void, failed: @escaping @MainActor (Error) -> Void) {
        queue.async { [self] in
            do {
                if database == nil { database = try Database(url: url) }
                try body(database!)
            } catch {
                DispatchQueue.main.async { MainActor.assumeIsolated { failed(error) } }
            }
        }
    }

    func finish() { queue.sync {} }
}
