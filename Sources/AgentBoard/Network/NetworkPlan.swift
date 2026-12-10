import Foundation
import Orchestration

/// What goes to which host so projects get their networks (docs/project-network.md, "Mac app"),
/// as plain values: no store, no connection, so tests can check it.
enum NetworkPlan {
    /// A host as the plan sees it: what it runs, and whether its core answers intents now.
    struct HostState: Equatable {
        var id: UUID
        /// "linux-x86_64", as the account lists it.
        var platform: String
        var isConnected: Bool
    }

    /// A project to tell hosts about, as the host will find it: its folder here and its origin.
    struct Entry: Equatable {
        var path: String
        var origin: String?
        var network: ProjectNetwork
    }

    /// One intent to ask a host.
    struct Step: Equatable {
        var intent: String
        var args: IntentArgs
    }

    /// The hosts that get networks: Linux ones that answer now (`only` narrows to one). A Mac or
    /// a Windows host can't give a project a network of its own.
    static func recipients(_ hosts: [HostState], only: UUID? = nil) -> [UUID] {
        hosts.filter { $0.isConnected && HostSystem(platform: $0.platform) == .linux && (only == nil || $0.id == only) }.map(\.id)
    }

    /// The intents that bring a host up to date, in the order it needs them:
    /// - `network.profile.set` for each profile the `projects` use and each of `also` (a profile
    ///   that was edited), with its secret when there is one, so a project never meets a profile
    ///   its host doesn't know;
    /// - `network.set` for each of `projects` (one that went back to `host` too);
    /// - `network.profile.remove` for each of `removing`.
    /// A profile that isn't in `profiles` is skipped.
    static func steps(projects: [Entry], profiles: [String: VpnProfile], secrets: [String: VpnSecret],
                      also: [String] = [], removing: [String] = []) -> [Step] {
        var ids: [String] = []
        for entry in projects where entry.network.mode == .vpn {
            if let id = entry.network.profile, !ids.contains(id) { ids.append(id) }
        }
        for id in also where !ids.contains(id) { ids.append(id) }
        var steps: [Step] = []
        for id in ids {
            guard let profile = profiles[id] else { continue }
            steps.append(Step(intent: "network.profile.set", args: IntentArgs(vpnProfile: profile, vpnSecret: secrets[id])))
        }
        for entry in projects {
            steps.append(Step(intent: "network.set", args: IntentArgs(project: entry.path, origin: entry.origin, network: entry.network)))
        }
        for id in removing {
            steps.append(Step(intent: "network.profile.remove", args: IntentArgs(profileId: id)))
        }
        return steps
    }

    /// What a profile's secret becomes after the user typed `typed`: a field left empty keeps
    /// what was kept, and the seed only exists for a sign-in that uses it. Nil: nothing to keep.
    static func merged(_ existing: VpnSecret?, with typed: VpnSecret?, auth: VpnProfile.Auth) -> VpnSecret? {
        var result = existing ?? VpnSecret()
        if let secret = typed?.secret, !secret.isEmpty { result.secret = secret }
        if let totp = typed?.totp, !totp.isEmpty { result.totp = totp }
        if auth != .totp { result.totp = nil }
        return result.isEmpty ? nil : result
    }

    /// The key a host knows a project by: its origin, normalized, else its folder.
    static func key(origin: String?, path: String) -> String {
        origin.map { Git.normalized($0) } ?? path
    }

    /// The status of the project known by `key`, among a host's.
    static func status(of key: String, in statuses: [NetworkStatus]) -> NetworkStatus? {
        statuses.first { $0.project == key }
    }
}

extension NetworkState {
    /// What the state says, in a word.
    var label: String {
        switch self {
        case .down: L("Off")
        case .connecting: L("Connecting…")
        case .needsAuth: L("Sign-in needed")
        case .up: L("Connected")
        case .failed: L("Failed")
        }
    }
}
