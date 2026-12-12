import CryptoKit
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
    /// The imported `.ovpn` only exists for an `openvpn` profile (`protocolName`, nil when unknown: kept as is).
    static func merged(_ existing: VpnSecret?, with typed: VpnSecret?, auth: VpnProfile.Auth, protocolName: String? = nil) -> VpnSecret? {
        var result = existing ?? VpnSecret()
        if let secret = typed?.secret, !secret.isEmpty { result.secret = secret }
        if let totp = typed?.totp, !totp.isEmpty { result.totp = totp }
        if let config = typed?.config, !config.isEmpty { result.config = config }
        if auth != .totp { result.totp = nil }
        if let protocolName, protocolName != "openvpn" { result.config = nil }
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

/// Reading an imported `.ovpn` file, as plain functions.
enum OpenVpnConfig {
    /// The most a config file may weigh.
    static let maxBytes = 1_048_576

    enum Problem: Error, Equatable {
        case tooLarge
        case notText
        case empty
    }

    /// The text of a file's `data`, or why it can't be a config.
    static func text(from data: Data) throws -> String {
        guard data.count <= maxBytes else { throw Problem.tooLarge }
        guard let text = String(data: data, encoding: .utf8) else { throw Problem.notText }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Problem.empty }
        return text
    }

    /// The host of the first `remote <host> [port] [proto]` line, inside a `<connection>` block or
    /// not; lines starting with `#` or `;` are comments.
    static func remoteHost(in text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.hasPrefix(";") else { continue }
            let words = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard words.count >= 2, words[0] == "remote" else { continue }
            let host = words[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if !host.isEmpty { return host }
        }
        return nil
    }
}

/// What each host was last told about each profile, so a host is sent `network.profile.set` only
/// when the profile or its secret changed since (the host restarts the tunnel on every one).
/// Kept in memory: a new run of the app tells every host again.
struct ProfileSendLedger: Equatable {
    /// A hash of the encoded profile and secret, by host and profile id.
    private var sent: [UUID: [String: String]] = [:]

    /// The hash of what a `network.profile.set` carries; nil for any other step.
    static func fingerprint(of step: NetworkPlan.Step) -> (profile: String, hash: String)? {
        guard step.intent == "network.profile.set", let profile = step.args.vpnProfile else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = (try? encoder.encode(profile)) ?? Data()
        data.append(0)
        if let secret = step.args.vpnSecret, let encoded = try? encoder.encode(secret) { data.append(encoded) }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (profile.id, hash)
    }

    /// Whether `host` needs `step`: any step but a profile's, which only when it changed.
    func shouldSend(_ step: NetworkPlan.Step, to host: UUID) -> Bool {
        guard let print = Self.fingerprint(of: step) else { return true }
        return sent[host]?[print.profile] != print.hash
    }

    /// `host` took `step`.
    mutating func didSend(_ step: NetworkPlan.Step, to host: UUID) {
        if let print = Self.fingerprint(of: step) {
            sent[host, default: [:]][print.profile] = print.hash
        } else if step.intent == "network.profile.remove", let id = step.args.profileId {
            sent[host]?[id] = nil
        }
    }

    /// Forgets what `host` was told, so it gets everything again.
    mutating func forget(host: UUID) { sent[host] = nil }
}

extension NetworkState {
    /// What to tell about the state: the host's own words for a failure or a sign-in that is
    /// needed (when it said any), else the state in a word.
    func detail(_ error: String?) -> String {
        guard self == .failed || self == .needsAuth, let error, !error.isEmpty else { return label }
        return error
    }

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
