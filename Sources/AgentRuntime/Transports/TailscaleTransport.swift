import Darwin
import Foundation

/// The host on the user's tailnet: a TCP connection to the Tailscale address it registered.
/// Tailscale picks the path (LAN, NAT traversal, its DERP relays); the channel brings the trust.
public struct TailscaleTransport: HostTransport {
    public static let id = "tailscale"
    public static let title = "Tailscale"
    public var id: String { Self.id }
    public var title: String { Self.title }
    public var needsTicket: Bool { true }
    public var unreachable: String { "Not reachable over \(title). Is the host signed in to the same tailnet?" }
    /// This device's interfaces that are up: name and numeric address (tests give their own).
    let interfaces: @Sendable () -> [(name: String, address: String)]

    public init() { interfaces = Self.upInterfaces }
    init(interfaces: @escaping @Sendable () -> [(name: String, address: String)]) { self.interfaces = interfaces }

    /// A hint, without asking Tailscale: an up `utun` with an address in Tailscale's own IPv6
    /// range, or failing that in the CGNAT range it uses (which other VPNs use too).
    public func availability() -> TransportAvailability {
        let tunnels = interfaces().filter { $0.name.hasPrefix("utun") }.map(\.address)
        return tunnels.contains(where: Self.isTailscale) ? .ready : .unavailable(reason: "\(title) isn't connected on this device.")
    }

    /// Whether `address` is in `fd7a:115c:a1e0::/48` or `100.64.0.0/10`.
    static func isTailscale(_ address: String) -> Bool {
        var v6 = in6_addr(), v4 = in_addr()
        if inet_pton(AF_INET6, address, &v6) == 1 {
            return withUnsafeBytes(of: &v6) { Array($0.prefix(6)) } == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
        }
        guard inet_pton(AF_INET, address, &v4) == 1 else { return false }
        let bytes = withUnsafeBytes(of: &v4) { Array($0) }
        return bytes[0] == 100 && bytes[1] & 0xc0 == 64
    }

    /// Every advertised address at once, 2 seconds at most; the MagicDNS name only when none
    /// answers (MagicDNS may be off).
    public func dial(_ host: HostRecord, timeout: Double) -> HostChannel.Line? {
        guard let entry = host.paths[id], let addresses = entry.addresses, !addresses.isEmpty else { return nil }
        let within = min(timeout, 2)
        if let fd = HostChannel.reach(addresses, within: within) { return HostChannel.framed(fd) }
        guard let name = entry.dnsName, !name.isEmpty, let port = addresses.first?.split(separator: ":").last else { return nil }
        return HostChannel.reach(["\(name):\(port)"], within: within, numeric: false).map(HostChannel.framed)
    }

    static func upInterfaces() -> [(name: String, address: String)] {
        var found: [(name: String, address: String)] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return found }
        defer { freeifaddrs(list) }
        var entry = list
        while let interface = entry?.pointee {
            entry = interface.ifa_next
            guard let address = interface.ifa_addr, interface.ifa_flags & UInt32(IFF_UP) != 0,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            // A scoped IPv6 address reads "fe80::1%utun3": the scope isn't part of the address.
            let text = String(cString: host).split(separator: "%").first.map(String.init) ?? ""
            found.append((String(cString: interface.ifa_name), text))
        }
        return found
    }
}
