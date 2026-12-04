import Foundation

/// A way to reach a host's core: a pipe, not a source of trust. The channel's handshake and
/// the board's proof run over whatever it gives (see docs/transports.md).
public protocol HostTransport: Sendable {
    /// Stable name, as hosts register it ("tailscale", later "iroh", "lan").
    var id: String { get }
    /// Display name, defined once by the transport (e.g. `TailscaleTransport.title`); every
    /// user-facing sentence about the transport is built from it.
    var title: String { get }
    /// Whether this board can use it now, and if not, why (shown in the host's row).
    func availability() -> TransportAvailability
    /// A connected byte stream to `host`, from what the host registered for this transport
    /// (`paths[id]`), within `timeout`; nil when it can't be reached that way.
    func dial(_ host: HostRecord, timeout: Double) -> HostChannel.Line?
    /// What the host's row says after `dial` found nothing.
    var unreachable: String { get }
}

extension HostTransport {
    public var unreachable: String { "Not reachable over \(title)." }
}

public enum TransportAvailability: Sendable, Equatable {
    case ready
    case unavailable(reason: String)
}

/// What a transport needs to know of a host: what it registered.
public struct HostRecord: Sendable, Equatable {
    public var id: UUID
    /// What each transport needs to dial the host, by transport id.
    public var paths: [String: HostPath]

    public init(id: UUID, paths: [String: HostPath] = [:]) {
        self.id = id
        self.paths = paths
    }
}

/// One transport's entry in a host's `paths`. Read leniently: the server checks only that it is
/// an object, so a field of another shape reads as absent.
public struct HostPath: Codable, Sendable, Equatable {
    public var addresses: [String]?
    public var dnsName: String?

    public init(addresses: [String]? = nil, dnsName: String? = nil) {
        self.addresses = addresses
        self.dnsName = dnsName
    }

    enum CodingKeys: String, CodingKey {
        case addresses
        case dnsName = "dns_name"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        addresses = try? container.decode([String].self, forKey: .addresses)
        dnsName = try? container.decode(String.self, forKey: .dnsName)
    }
}
