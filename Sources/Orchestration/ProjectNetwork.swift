import Foundation

// A project's own network on a Linux host (docs/project-network.md, "Implementation (v1)"): the
// types intents carry. JSON names are snake_case, as in the core's Rust types.

/// How a project reaches the network, sent with every intent about it.
public struct ProjectNetwork: Codable, Sendable, Equatable, Hashable {
    public enum Mode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
        /// The host's network: the default.
        case host
        /// Its own network, with a plain way out and no VPN.
        case isolated
        /// Its own network whose only way out is the VPN tunnel of `profile`.
        case vpn
    }

    public var mode: Mode
    /// For `vpn`: the profile's id.
    public var profile: String?

    public init(mode: Mode, profile: String? = nil) {
        self.mode = mode
        self.profile = profile
    }

    public static let host = ProjectNetwork(mode: .host)
    public static let isolated = ProjectNetwork(mode: .isolated)
    public static func vpn(_ profile: String) -> ProjectNetwork { ProjectNetwork(mode: .vpn, profile: profile) }

    /// Whether this is anything but the host's own network.
    public var isOwn: Bool { mode != .host }
}

/// A VPN profile without its secret: what the app keeps and hosts are told.
public struct VpnProfile: Codable, Sendable, Equatable, Hashable, Identifiable {
    /// `openvpn` (the host runs `openvpn` with the profile's `.ovpn`), then the `openconnect --protocol` names.
    public static let protocols: [String] = ["openvpn", "anyconnect", "gp", "pulse", "nc", "fortinet", "f5", "array"]

    public enum Auth: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
        /// A password, on stdin.
        case password
        /// A password and a TOTP seed, from which openconnect makes the codes.
        case totp
        /// A session cookie obtained elsewhere, on stdin.
        case cookie
    }

    public var id: String
    public var name: String
    /// As `openconnect` takes it: `vpn.example.com`, `https://vpn.example.com/group`.
    public var server: String
    /// `openconnect --protocol`: one of `protocols`. On the wire as `protocol`.
    public var protocolName: String
    public var username: String?
    public var auth: Auth

    enum CodingKeys: String, CodingKey {
        case id, name, server, username, auth
        case protocolName = "protocol"
    }

    public init(id: String, name: String, server: String, protocolName: String = "anyconnect", username: String? = nil, auth: Auth = .password) {
        self.id = id
        self.name = name
        self.server = server
        self.protocolName = protocolName
        self.username = username
        self.auth = auth
    }
}

/// A profile's secret. Never stored in the app's database; its description is redacted so it
/// never reaches a log.
public struct VpnSecret: Codable, Sendable, Equatable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The password, or the cookie for `cookie`.
    public var secret: String?
    /// For `totp`: the base32 seed.
    public var totp: String?
    /// For `openvpn`: the imported `.ovpn` file's text.
    public var config: String?

    public init(secret: String? = nil, totp: String? = nil, config: String? = nil) {
        self.secret = secret
        self.totp = totp
        self.config = config
    }

    public var isEmpty: Bool { (secret ?? "").isEmpty && (totp ?? "").isEmpty && (config ?? "").isEmpty }
    public var description: String { "VpnSecret(redacted)" }
    public var debugDescription: String { description }
}

/// Where a project's network is on a host.
public enum NetworkState: String, Codable, Sendable, Equatable, Hashable {
    case down
    case connecting
    case needsAuth = "needs_auth"
    case up
    case failed
}

/// One project's network on a host, from `network.status`.
public struct NetworkStatus: Codable, Sendable, Equatable, Hashable {
    /// The project's normalized origin (`Git.normalized`), or its folder when it has none.
    public var project: String
    public var mode: ProjectNetwork.Mode
    public var profile: String?
    public var state: NetworkState
    /// Unix seconds since the state began.
    public var since: Int
    public var error: String?

    public init(project: String, mode: ProjectNetwork.Mode, profile: String? = nil, state: NetworkState, since: Int, error: String? = nil) {
        self.project = project
        self.mode = mode
        self.profile = profile
        self.state = state
        self.since = since
        self.error = error
    }
}
