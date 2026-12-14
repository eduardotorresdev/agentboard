import Testing
@testable import AgentBoard

struct HostProxyTests {
    @Test func aHostsPageIsNeverDialledToThisMac() {
        let own = ["192.168.1.20", "fd00::20"]
        for address in ["127.0.0.1", "127.8.9.1", "::1", "0.0.0.0", "::", "::ffff:127.0.0.1", "169.254.1.1", "0.1.2.3", "169.254.255.255", "fe80::1", "febf::1",
                        "192.168.1.20", "::ffff:192.168.1.20", "fd00::20", "not an address"] {
            #expect(HostProxy.refuses(address: address, interfaces: own), "\(address)")
        }
        for address in ["93.184.216.34", "192.168.1.21", "2606:2800:220:1::1", "::2", "fec0::1", "128.0.0.1", "169.253.1.1"] {
            #expect(!HostProxy.refuses(address: address, interfaces: own), "\(address)")
        }
    }
}
