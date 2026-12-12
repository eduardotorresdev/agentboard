import AgentRuntime
import Foundation
import Observation
import Orchestration

/// Gives projects their networks on Linux hosts (docs/project-network.md, "Mac app"): this Mac
/// is where profiles and project networks are set, and it tells every connected Linux host with
/// intents, secrets included; it also asks each host how the networks are doing, every few
/// seconds, while any project has one of its own.
@MainActor
@Observable
final class NetworkStore {
    /// Each Linux host's project networks, as it last said (`network.status`).
    private(set) var statuses: [UUID: [NetworkStatus]] = [:]
    /// Why a host couldn't be told, by host: kept until a later try works, shown once on the
    /// project, never in a dialog.
    private(set) var problems: [UUID: String] = [:]
    /// The key a host knows each project by (see `NetworkPlan.key`), by the project's folder here.
    private(set) var keys: [String: String] = [:]
    /// Whether any project, in any organization, has a network of its own.
    private(set) var hasOwnNetworks = false
    /// The organization whose VPN profiles are being edited (a sheet of the sidebar), if any.
    var editingOrganization: UUID?

    @ObservationIgnored private weak var projects: ProjectStore?
    @ObservationIgnored let secrets: VpnSecrets
    /// Seconds between asking the hosts how their networks are.
    @ObservationIgnored var interval: Double = 5
    @ObservationIgnored private var polling: Task<Void, Never>?
    /// Hosts being asked now, so a slow one isn't asked again on top.
    @ObservationIgnored private var asking: Set<UUID> = []
    /// Hosts that said they don't know network intents: too old, so not asked again until they reconnect.
    @ObservationIgnored private var outdated: Set<UUID> = []
    /// What each host was last told about each profile: `network.profile.set` restarts the host's
    /// tunnel, so it only goes again when the profile or its secret changed.
    @ObservationIgnored private var sent = ProfileSendLedger()

    init(projects: ProjectStore, secrets: VpnSecrets = .standard) {
        self.projects = projects
        self.secrets = secrets
    }

    // MARK: Who gets what

    /// The remote hosts that are Linux and answer intents now.
    private func recipients(only: UUID? = nil) -> [UUID] {
        guard let hosts = projects?.hosts else { return [] }
        let states = hosts.account.hosts.map { host in
            NetworkPlan.HostState(id: host.id, platform: host.platform,
                                  isConnected: hosts.remote[host.id].map { $0.core != nil && $0.speaksIntents } ?? false)
        }
        return NetworkPlan.recipients(states, only: only)
    }

    /// Every project with a network of its own, one per folder.
    private func ownProjects() -> [Project] {
        var seen = Set<String>()
        return ((try? projects?.database?.projectsWithOwnNetwork()) ?? []).filter { seen.insert($0.path).inserted }
    }

    /// A host's core answered: it is told every profile in use and every project's network, and
    /// asked how they are from then on.
    func hostConnected(_ host: UUID) {
        outdated.remove(host)
        refresh()
        push(projects: ownProjects(), to: host)
    }

    /// A project's network changed (`project` has the new one): every Linux host is told, one
    /// that went back to the host's network too.
    func projectChanged(_ project: Project) {
        refresh()
        push(projects: [project])
    }

    /// A profile was saved: its secret is kept in the Keychain (what the user left empty stays),
    /// and the hosts are told when a project uses it.
    func profileSaved(_ profile: VpnProfile, secret typed: VpnSecret?) {
        let vault = secrets
        Task {
            let kept = await Task.detached { () -> Bool in
                let merged = NetworkPlan.merged(vault.read(profile.id), with: typed, auth: profile.auth, protocolName: profile.protocolName)
                return vault.write(profile.id, merged)
            }.value
            if !kept { projects?.errorMessage = L("Couldn't keep the sign-in in the Keychain.") }
            if ownProjects().contains(where: { $0.network.profile == profile.id }) { push(projects: [], also: [profile.id]) }
        }
    }

    /// A profile was removed: its secret goes, hosts forget it, and `projects` (the ones that used
    /// it, already back on the host's network) are told.
    func profileRemoved(_ id: String, projects reset: [Project]) {
        let vault = secrets
        Task.detached { _ = vault.write(id, nil) }
        refresh()
        push(projects: reset, removing: [id])
    }

    /// Whether a secret is kept for the profile, asked off the main thread.
    func hasSecret(_ id: String) async -> Bool {
        let vault = secrets
        return await Task.detached { vault.read(id) != nil }.value
    }

    /// Whether an imported `.ovpn` is kept for the profile, asked off the main thread.
    func hasConfig(_ id: String) async -> Bool {
        let vault = secrets
        return await Task.detached { !(vault.read(id)?.config ?? "").isEmpty }.value
    }

    /// What to tell the hosts (see `NetworkPlan.steps`), read from the app's data off the main thread.
    private func push(projects changed: [Project], also: [String] = [], removing: [String] = [], to only: UUID? = nil) {
        let targets = recipients(only: only)
        guard !targets.isEmpty, let store = projects else { return }
        let known = Dictionary(store.vpnProfiles.values.flatMap { $0 }.map { ($0.id, $0) }) { first, _ in first }
        let vault = secrets
        Task {
            let plan = await Task.detached { () -> [NetworkPlan.Step] in
                let entries = changed.map { NetworkPlan.Entry(path: $0.path, origin: Git.originURL(of: $0.path), network: $0.network) }
                let used = entries.compactMap { $0.network.mode == .vpn ? $0.network.profile : nil } + also
                let kept = used.reduce(into: [String: VpnSecret]()) { $0[$1] = vault.read($1) }
                return NetworkPlan.steps(projects: entries, profiles: known, secrets: kept, also: also, removing: removing)
            }.value
            guard !plan.isEmpty else { return }
            for host in targets { Task { await run(plan, on: host) } }
        }
    }

    /// Asks `host` each step in turn; the first one it refuses stops the rest and is kept as the
    /// host's problem. A host that doesn't know the intents says it needs an update.
    private func run(_ steps: [NetworkPlan.Step], on host: UUID) async {
        guard let store = projects?.hosts?.remote[host] else { return }
        for step in steps where sent.shouldSend(step, to: host) {
            do {
                _ = try await store.ask(step.intent, step.args, patience: 30)
                sent.didSend(step, to: host)
            } catch let error as IntentError where error.code == "unknown" {
                outdated.insert(host)
                problems[host] = L("This host runs an older version. Update it to give projects a network of their own.")
                return
            } catch {
                problems[host] = error.localizedDescription
                return
            }
        }
        problems[host] = nil
    }

    // MARK: Status

    /// Reads what the chips need (which projects have networks, and their keys) and starts or
    /// stops asking the hosts.
    private func refresh() {
        let own = ownProjects()
        hasOwnNetworks = !own.isEmpty
        let paths = ((projects?.projects ?? []) + own).map(\.path)
        Task {
            let found = await Task.detached {
                Set(paths).reduce(into: [String: String]()) { $0[$1] = NetworkPlan.key(origin: Git.originURL(of: $1), path: $1) }
            }.value
            if keys != found { keys = found }
        }
        startPolling()
    }

    private func startPolling() {
        guard polling == nil, hasOwnNetworks else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.hasOwnNetworks else { break }
                self.poll()
                try? await Task.sleep(for: .seconds(self.interval))
            }
            // Nothing to ask for: what was heard goes, and the next network starts it again.
            self?.statuses = [:]
            self?.polling = nil
        }
    }

    /// Asks each host that isn't being asked.
    private func poll() {
        for host in recipients() where !outdated.contains(host) && !asking.contains(host) {
            guard let store = projects?.hosts?.remote[host] else { continue }
            asking.insert(host)
            Task {
                defer { asking.remove(host) }
                do {
                    let answer = try await store.ask("network.status", IntentArgs(), patience: 10)
                    if statuses[host] != (answer.networks ?? []) { statuses[host] = answer.networks ?? [] }
                } catch let error as IntentError where error.code == "unknown" {
                    outdated.insert(host)
                    problems[host] = L("This host runs an older version. Update it to give projects a network of their own.")
                } catch {
                    // Unreachable for now: what was known stays, and the next round asks again.
                }
            }
        }
    }

    // MARK: What the sidebar shows

    /// One host's state of a project's network.
    struct Chip: Identifiable, Equatable {
        var host: UUID
        var hostName: String
        var state: NetworkState
        /// What went wrong, for `failed`.
        var error: String?
        var id: UUID { host }
    }

    /// The state of the project's network on each Linux host that answers: what the host said,
    /// or `failed` with the reason when it couldn't be told.
    func chips(for project: Project) -> [Chip] {
        guard project.network.isOwn else { return [] }
        let key = keys[project.path] ?? project.path
        let names = projects?.hosts?.account.hosts ?? []
        return recipients().compactMap { host -> Chip? in
            let name = names.first { $0.id == host }?.name ?? L("the host")
            if let problem = problems[host] { return Chip(host: host, hostName: name, state: .failed, error: problem) }
            guard let status = NetworkPlan.status(of: key, in: statuses[host] ?? []) else { return nil }
            return Chip(host: host, hostName: name, state: status.state, error: status.error)
        }
    }
}
