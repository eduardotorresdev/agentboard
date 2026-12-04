@testable import AgentRuntime
import Connections
import Darwin
import Foundation
@testable import Orchestration
import Testing
@testable import AgentBoard

/// A repository on `main` with an `origin` (which nothing fetches from), in a fresh temporary folder.
private func repository(origin: String = "https://example.invalid/team/repo.git") throws -> URL {
    let repository = FileManager.default.temporaryDirectory.appendingPathComponent("agentboard-hosts-\(UUID().uuidString)/repo")
    _ = isolatedGitConfig
    try Git.createRepository(at: repository)
    git("-C", repository.path, "remote", "add", "origin", origin)
    return repository
}

private func git(_ arguments: String...) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.environment = Git.environment
    process.arguments = arguments
    process.standardOutput = Pipe()
    process.standardError = Pipe()
    try? process.run()
    process.waitUntilExit()
}

private func waitUntil(_ seconds: Double = 20, _ condition: @MainActor () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while await !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
}

private let clone = "/home/dev/agentboard/projects/repo"

// MARK: What is known of each host's clones

@Test func theDatabaseKeepsWhatEachHostsCloneHolds() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("abhosts-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    let host = UUID(), other = UUID()
    let listed = [Worktree(path: clone, branch: "main", host: host), Worktree(path: clone + "-worktrees/topic", branch: nil, host: host)]
    do {
        let database = try Database(url: url)
        try database.setHostWorktrees(listed, host: host, project: "/projects/repo")
        try database.setHostWorktrees([Worktree(path: clone, branch: "main", host: other)], host: other, project: "/projects/repo")
    }
    let database = try Database(url: url)
    #expect(try database.hostWorktrees() == [host: ["/projects/repo": listed], other: ["/projects/repo": [Worktree(path: clone, branch: "main", host: other)]]])
    // Listed again with less; an empty list forgets the clone.
    try database.setHostWorktrees([listed[0]], host: host, project: "/projects/repo")
    try database.setHostWorktrees([], host: other, project: "/projects/repo")
    #expect(try database.hostWorktrees() == [host: ["/projects/repo": [listed[0]]]])
}

@Test func worktreesOfTheSamePathOnTwoHostsAreToldApart() {
    let host = UUID()
    #expect(Worktree(path: "/w", branch: "a").id == "/w")
    #expect(Worktree(path: "/w", branch: "a", host: host).id != Worktree(path: "/w", branch: "a").id)
    #expect(Worktree(path: "/w", branch: "a", host: host) != Worktree(path: "/w", branch: "a"))
}

// MARK: A host's store, against a second core

/// A core in this process on a socket of its own, standing in for another host's.
@MainActor
private func core(at path: String, folder: URL, version: Int = CoreProtocol.version) throws -> (CoreServer, Orchestrator) {
    let server = CoreServer(socketPath: path, queue: .main)
    server.versions = CoreProtocol.Versions(version: version, oldest: CoreProtocol.oldest)
    server.lock = open(path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    let orchestrator = Orchestrator(server: server, dataFolder: folder, providers: [], searchPath: "/usr/bin:/bin")
    server.service = orchestrator
    try server.start(listening: nil)
    return (server, orchestrator)
}

/// What the end-to-end tests share: a project with a real `origin`, signed in to an account
/// with one host online, whose core is a second core in this process reached over a descriptor
/// (`CoreClient.open(on:)`), as the relay's channel is. The host's home is a temporary folder.
@MainActor
struct Rig {
    let folder: URL
    let repo: URL
    let home: URL
    let host = UUID(uuidString: "0B6F0D6E-5F0A-4A55-9A37-0D5B8F1C2E11")!
    let socket: String
    let server: CoreServer
    let orchestrator: Orchestrator
    let projects: ProjectStore
    let hosts: HostStores
    let project: Project

    /// `coreVersion`: the protocol the host's core speaks; 10 is one from before intents.
    /// `localCore`: this Mac's store connects to that same core too (`CoreMode.thisMac`).
    init(coreVersion: Int = CoreProtocol.version, localCore: Bool = false) async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("agentboard-rig-\(UUID().uuidString.prefix(8))")
        let origin = folder.appendingPathComponent("origin.git"), home = folder.appendingPathComponent("home")
        self.home = home
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        _ = isolatedGitConfig
        repo = folder.appendingPathComponent("repo")
        try Git.createRepository(at: repo)
        git("init", "--bare", "-b", "main", origin.path)
        git("-C", repo.path, "remote", "add", "origin", origin.path)
        git("-C", repo.path, "push", "-u", "origin", "main")

        socket = NSTemporaryDirectory() + "abhost-\(UUID().uuidString.prefix(8)).sock"
        (server, orchestrator) = try core(at: socket, folder: folder.appendingPathComponent("host-data"), version: coreVersion)

        let stub = StubServer.make { call in call.path == "/v1/hosts" ? (200, hostsJSON) : (200, "{}") }
        let file = folder.appendingPathComponent("account.json")
        try Data(#"{"token":"secret","account":{"login":"octo"}}"#.utf8).write(to: file)
        let account = AccountStore(server: stub.server, session: stub.session, file: file)
        let socket = socket
        let local = AgentStore(database: folder.appendingPathComponent("cards.sqlite"), connect: {
            localCore ? CoreClient.open(socketPath: socket, timeout: 10) : .failure(.noCore)
        })
        hosts = HostStores(local: local, account: account) { _ in
            { (try? UnixSocket.connect(to: socket)).map { CoreClient.open(on: $0) } ?? .failure(.noCore) }
        }
        // Not the home of whoever runs the tests.
        orchestrator.home = home.path
        projects = ProjectStore(databaseURL: folder.appendingPathComponent("board.sqlite"))
        projects.hosts = hosts
        let hosts = hosts, projects = projects
        hosts.prepare = { $0.projectTools = ProjectTools(projects: projects, agents: $0, hosts: hosts) }
        hosts.prepare?(local)
        // host_list doesn't wait long for stats of a host it can't reach.
        ProjectTools.statsPatience = 0.2
        project = try #require(projects.addProject(at: repo))
        try await waitUntil { account.hosts.count == 2 }
    }

    func cleanUp() {
        server.stop()
        unlink(socket)
        unlink(socket + ".lock")
        try? FileManager.default.removeItem(at: folder)
    }
}

@MainActor @Test func aHostsStoreMirrorsItsCoreAndNeverShutsItDown() async throws {
    let rig = try await Rig()
    defer { rig.cleanUp() }
    let store = rig.hosts.store(for: rig.host)
    #expect(store.host?.name == "builder")
    #expect(rig.hosts[rig.host] === store && rig.hosts[nil] === rig.hosts.local)
    try await waitUntil { store.isLoaded }
    #expect(rig.hosts.connected.contains { $0 === store })

    // A card added through the host's store is the host's core's, in the organization shown.
    let worktree = rig.home.appendingPathComponent("work").path
    let record = store.addRunner(command: "true", name: "probe", directory: rig.home.path, to: worktree, at: .zero)
    try await waitUntil { rig.orchestrator.cards.contains { $0.id == record.id } }
    #expect(rig.hosts.local.record(record.id) == nil)
    #expect(rig.hosts.store(of: record.id) === store)

    // A program run there, as git is.
    let client = try #require(store.core)
    let ran = try #require(await client.run("/bin/sh", ["-c", "printf %s hello"]))
    #expect(ran.status == 0 && String(decoding: ran.output, as: UTF8.self) == "hello")

    // Quitting the board hangs up; the host's core and its cards stay.
    store.quit()
    try await Task.sleep(for: .milliseconds(200))
    #expect(rig.orchestrator.cards.contains { $0.id == record.id })
    let socket = rig.socket
    let again = await Task.detached { CoreClient.connect(socketPath: socket) }.value
    #expect(again != nil)
    again?.disconnect()
}

@MainActor @Test func aHostThatDoesntAnswerSaysSoAndIsNeverReplacedByACoreHere() async throws {
    let account = AccountStore(server: URL(string: "https://nowhere.test")!, session: StubServer.make { _ in (404, "{}") }.session, file: accountFile())
    let local = AgentStore(database: FileManager.default.temporaryDirectory.appendingPathComponent("abcards-\(UUID().uuidString).sqlite"),
                           connect: { .failure(.noCore) })
    let hosts = HostStores(local: local, account: account) { _ in { .failure(.noCore) } }
    let store = hosts.store(for: UUID())
    // The notice and the cards' state change together (`show`); it comes after the link's patience, later on a busy machine.
    try await waitUntil(60) { store.notice != nil }
    try #require(store.notice != nil, "the store says its host can't be reached")
    #expect(!store.isLoaded, "no core in this process stood in for the host's")
    #expect(!hosts.connected.contains { $0 === store })
    // A card shown meanwhile says the same.
    let record = AgentRecord(id: UUID(), worktree: "/w", providerID: "claude", name: "Agent", frame: .zero, organization: store.organizationID)
    #expect(store.session(for: record, cols: 80, rows: 24).state == .failed(store.notice ?? ""))
    // Signing out drops the hosts' stores.
    await account.signOut()
}

@MainActor @Test func worktreesAreCreatedListedAndRemovedOnAHostThroughItsCore() async throws {
    let rig = try await Rig()
    defer { rig.cleanUp() }
    let clone = rig.home.appendingPathComponent("agentboard/projects/repo").path
    let caller = AgentRecord(id: UUID(), worktree: rig.repo.path, providerID: "claude", name: "Agent", frame: .zero,
                             organization: rig.projects.organizationID)
    rig.hosts.local.insert(caller)
    let tools = ProjectTools(projects: rig.projects, agents: rig.hosts.local, hosts: rig.hosts)

    // The tool, by host name: clones from origin on the host and adds the worktree there.
    let result = await tools.call("worktree_create", arguments: ["branch": "topic", "host": "builder"], caller: caller.id)
    #expect(!result.isError, "\(result)")
    #expect(FileManager.default.fileExists(atPath: clone + "/.git"))
    let path = URL(fileURLWithPath: clone + "-worktrees/topic").resolvingSymlinksInPath().path
    #expect(FileManager.default.fileExists(atPath: path + "/.git"))
    #expect(Git.worktrees(at: rig.repo.path)?.count == 1, "nothing was added on this Mac")

    // The host's list has it after its clone, and the database remembers it for the next launch;
    // an agent's worktree isn't a workspace, so the sidebar doesn't list it.
    let listed = try #require(rig.projects.hostWorktrees[rig.host]?[rig.repo.path])
    #expect(listed.count == 2)
    let remote = try #require(listed.last)
    #expect(remote.host == rig.host && remote.branch == "topic")
    #expect(URL(fileURLWithPath: remote.path).resolvingSymlinksInPath().path == path)
    #expect(rig.projects.worktrees[rig.project.id]?.isEmpty == true)
    #expect(try Database(url: rig.folder.appendingPathComponent("board.sqlite")).hostWorktrees()[rig.host]?[rig.repo.path]?.count == 2)

    // A second one fetches first: a branch pushed since is continued, not started again.
    git("-C", rig.repo.path, "branch", "pushed")
    git("-C", rig.repo.path, "push", "origin", "pushed")
    let second = await tools.call("worktree_create", arguments: ["branch": "pushed", "host": rig.host.uuidString.lowercased()], caller: caller.id)
    #expect(!second.isError, "\(second)")
    #expect(rig.projects.hostWorktrees[rig.host]?[rig.repo.path]?.count == 3)

    // An agent on the host finds its project from its worktree, and its own host is the default.
    let there = rig.hosts.store(for: rig.host)
    let agent = AgentRecord(id: UUID(), worktree: remote.path, providerID: "claude", name: "Agent", frame: .zero,
                            organization: rig.projects.organizationID)
    there.insert(agent)
    let third = await ProjectTools(projects: rig.projects, agents: there, hosts: rig.hosts)
        .call("worktree_create", arguments: ["branch": "from-the-host"], caller: agent.id)
    #expect(!third.isError, "\(third)")
    #expect(rig.projects.hostWorktrees[rig.host]?[rig.repo.path]?.count == 4)
    // This Mac's core stands in for the host's and reports no stats: host_list then shows none.
    let hostList = await there.projectTools?.call("host_list", arguments: [:], caller: agent.id)
    #expect(hostList?.isError == false)

    // The title goes by the host's path.
    #expect(rig.projects.setAgentTitle("On the host", path: remote.path) == .applied)

    // Removing runs on the host too.
    rig.projects.removeWorktree(remote, from: rig.project, force: false)
    try await waitUntil { rig.projects.hostWorktrees[rig.host]?[rig.repo.path]?.contains(remote) == false }
    #expect(!FileManager.default.fileExists(atPath: path))
    #expect(rig.projects.errorMessage == nil)
}

/// A host whose core predates intents (protocol 10): the board does the same work through
/// `run`, as it did before.
@MainActor @Test func aHostWithACoreFromBeforeIntentsStillCreatesAndRemovesWorktrees() async throws {
    let rig = try await Rig(coreVersion: 10)
    defer { rig.cleanUp() }
    let store = rig.hosts.store(for: rig.host)
    try await waitUntil { store.core != nil }
    #expect(store.core?.version == 10 && !store.speaksIntents)

    let made = try await rig.projects.createWorktree(branch: "old-core", in: rig.repo.path, on: rig.host)
    #expect(FileManager.default.fileExists(atPath: made.path + "/.git"))
    let worktree = Worktree(path: made.path, branch: "old-core", host: rig.host)
    try "x".write(toFile: made.path + "/new.txt", atomically: true, encoding: .utf8)
    #expect(await rig.projects.pendingWork(worktree)?.changedFiles == 1)

    rig.projects.removeWorktree(worktree, from: rig.project, force: true)
    try await waitUntil { !FileManager.default.fileExists(atPath: made.path) }
    #expect(!FileManager.default.fileExists(atPath: made.path))
    #expect(rig.projects.errorMessage == nil)
}

/// This Mac's worktrees go through this Mac's core as a host's go through its own: the core
/// does the git work and tells every board what changed.
@MainActor @Test func thisMacsWorktreesGoThroughItsCoreToo() async throws {
    let rig = try await Rig()
    defer { rig.cleanUp() }
    try await waitUntil { rig.projects.localIntents != nil }
    let local = try #require(rig.projects.localIntents)
    let kept = local.onWorktrees
    #expect(kept != nil, "the project store hears this Mac's worktrees")
    var heard: [String] = [], pulled: [String] = []
    local.onWorktrees = { heard.append($0); kept?($0, $1) }
    local.onGitStatus = { worktree, _ in pulled.append(worktree) }

    let worktree = try #require(try rig.projects.addWorktree(branch: "here", to: rig.project))
    git("-C", worktree.path, "push", "-u", "origin", "here")
    try "x".write(toFile: worktree.path + "/new.txt", atomically: true, encoding: .utf8)
    #expect(await rig.projects.pendingWork(worktree)?.changedFiles == 1)

    await rig.projects.pull(worktree).value
    #expect(rig.projects.errorMessage == nil)
    try await waitUntil { pulled.contains(worktree.path) }
    #expect(pulled.contains(worktree.path), "pulled by the core, which says so")

    try await rig.projects.remove(worktree, from: rig.project, force: true)
    #expect(!FileManager.default.fileExists(atPath: worktree.path))
    try await waitUntil { heard.contains(rig.repo.path) }
    #expect(heard.contains(rig.repo.path), "removed by the core, which tells every board")
}

/// A host's core says when it clones and fetches, to the board that asked; the dialog's draft
/// shows the step.
@MainActor @Test func aHostsCoreSaysWhenItClonesAndFetches() async throws {
    let rig = try await Rig()
    defer { rig.cleanUp() }
    let core = try #require(await rig.projects.intentCore(rig.host))
    var args = await rig.projects.intentArgs(rig.repo.path, on: rig.host)
    args.branch = "first"
    var steps: [String] = []
    _ = try await core.ask("worktree.create", args) { steps.append($0.step) }
    #expect(steps == ["cloning", "fetching"])
    #expect(core.intentWaits.isEmpty, "nothing waits once answered")

    let draft = WorktreeDraft(repository: rig.repo.path)
    draft.args = await rig.projects.intentArgs(rig.repo.path, on: rig.host)
    draft.core = core
    draft.name = "Fix login"
    var created: Git.CreatedWorktree?
    draft.onCreated = { created = $0 }
    await draft.validate()
    await draft.submit()
    #expect(created.map { FileManager.default.fileExists(atPath: $0.path + "/.git") } == true)
    #expect(draft.step == "fetching", "the clone is there already")
}

/// An agent's worktree is made on the host it asks for and removed from there, on this Mac as on a host.
@MainActor @Test(arguments: CoreMode.allCases) func worktreesAreCreatedAndRemovedOnEitherCore(_ mode: CoreMode) async throws {
    let rig = try await Rig(mode)
    defer { rig.cleanUp() }
    try await waitUntil { rig.store(mode).isLoaded }
    let caller = AgentRecord(id: UUID(), worktree: rig.repo.path, providerID: "claude", name: "Agent", frame: .zero,
                             organization: rig.projects.organizationID)
    rig.hosts.local.insert(caller)
    let tools = ProjectTools(projects: rig.projects, agents: rig.hosts.local, hosts: rig.hosts)

    let result = await tools.call("worktree_create", arguments: ["branch": "topic", "host": mode == .host ? "builder" : "this mac"], caller: caller.id)
    #expect(!result.isError, "\(result)")
    let text = result.content.map { if case .text(let text) = $0 { text } else { "" } }.joined()
    let path = try #require(text.components(separatedBy: "worktree at ").last?.components(separatedBy: " on ").first)
    #expect(FileManager.default.fileExists(atPath: path + "/.git"))
    #expect(Git.worktrees(at: rig.repo.path)?.count == (mode == .thisMac ? 2 : 1), "made only where it was asked for")

    try await rig.projects.remove(Worktree(path: path, branch: "topic", host: rig.host(mode)), from: rig.project, force: true)
    #expect(!FileManager.default.fileExists(atPath: path))
}

// MARK: The tools

@MainActor @Test func theHostListSaysWhenAHostSendsNoStats() async throws {
    let rig = try await Rig()
    defer { rig.cleanUp() }
    // The host is online on the account, but its core can't be reached: no stats ever arrive.
    rig.server.stop()
    unlink(rig.socket)
    let caller = AgentRecord(id: UUID(), worktree: rig.repo.path, providerID: "claude", name: "Agent", frame: .zero,
                             organization: rig.projects.organizationID)
    rig.hosts.local.insert(caller)
    let tools = ProjectTools(projects: rig.projects, agents: rig.hosts.local, hosts: rig.hosts)
    let result = await tools.call("host_list", arguments: [:], caller: caller.id)
    let list = result.content.map { if case .text(let text) = $0 { text } else { "" } }.joined()
    #expect(list.contains("builder") && list.contains("online") && list.contains("stats: not connected"))
}

@MainActor @Test func theHostToolsSayWhoIsThereAndRefuseWhatIsnt() async throws {
    let rig = try await Rig()
    defer { rig.cleanUp() }
    let caller = AgentRecord(id: UUID(), worktree: rig.repo.path, providerID: "claude", name: "Agent", frame: .zero,
                             organization: rig.projects.organizationID)
    rig.hosts.local.insert(caller)
    let tools = ProjectTools(projects: rig.projects, agents: rig.hosts.local, hosts: rig.hosts)
    func text(_ result: ToolResult) -> String {
        result.content.map { if case .text(let text) = $0 { text } else { "" } }.joined()
    }

    let list = text(await tools.call("host_list", arguments: [:], caller: caller.id))
    #expect(list.contains("This Mac") && list.contains("the host you run on"))
    #expect(list.contains("builder") && list.contains("0b6f0d6e-5f0a-4a55-9a37-0d5b8f1c2e11") && list.contains("online"))
    // An online host this board wasn't connected to is connected to for its stats (the Swift core reports them).
    #expect(rig.hosts[rig.host] != nil && list.contains("CPU ") && !list.contains("stats: not connected"))
    #expect(list.contains("laptop") && list.contains("offline"))

    #expect(await tools.call("worktree_create", arguments: [:], caller: caller.id).isError)
    #expect(await tools.call("worktree_create", arguments: ["branch": "x"], caller: UUID()).isError)
    #expect(text(await tools.call("worktree_create", arguments: ["branch": "x", "host": "nobody"], caller: caller.id)).contains("nobody"))
    #expect(text(await tools.call("worktree_create", arguments: ["branch": "x", "host": "laptop"], caller: caller.id)).contains("offline"))
    #expect(await tools.call("worktree_create", arguments: ["branch": "x", "project": "missing"], caller: caller.id).isError)
    #expect(Git.worktrees(at: rig.repo.path)?.count == 1)

    // Without a host it is made on the caller's own: here, this Mac.
    let local = await tools.call("worktree_create", arguments: ["branch": "here", "project": "repo"], caller: caller.id)
    #expect(!local.isError, "\(local)")
    #expect(Git.worktrees(at: rig.repo.path)?.map(\.branch) == ["main", "here"])
    #expect(rig.projects.worktrees[rig.project.id]?.isEmpty == true, "an agent's worktree isn't a workspace")

    // Removing one: never the repository's own folder, and work that would be lost keeps it unless forced.
    let here = try #require(Git.worktrees(at: rig.repo.path)?.last?.path)
    #expect(await tools.call("worktree_remove", arguments: ["path": rig.repo.path], caller: caller.id).isError)
    #expect(await tools.call("worktree_remove", arguments: ["path": "/nowhere"], caller: caller.id).isError)
    try "draft".write(toFile: here + "/draft.txt", atomically: true, encoding: .utf8)
    let kept = await tools.call("worktree_remove", arguments: ["path": here], caller: caller.id)
    #expect(kept.isError && text(kept).contains("1 changed file"), "\(kept)")
    let removed = await tools.call("worktree_remove", arguments: ["path": here, "force": true], caller: caller.id)
    #expect(!removed.isError, "\(removed)")
    #expect(Git.worktrees(at: rig.repo.path)?.map(\.branch) == ["main"] && !FileManager.default.fileExists(atPath: here))

    // Signed out, there is only this Mac, and the tool says so.
    await rig.hosts.account.signOut()
    let alone = text(await tools.call("host_list", arguments: [:], caller: caller.id))
    #expect(alone.contains("This Mac") && alone.contains("isn't signed in") && !alone.contains("builder"))
    #expect(await tools.call("worktree_create", arguments: ["branch": "y", "host": "builder"], caller: caller.id).isError)
}
