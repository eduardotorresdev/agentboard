import CryptoKit
import Darwin
import Foundation
import Testing
@testable import AgentRuntime

/// How `HostChannel.open` picks among transports, over in-memory ones whose far end is a fake
/// host that runs the handshake as docs/hosts.md writes it.
struct HostTransportTests {
    /// A host's end of one stream: the handshake, then its verdict after `delay`.
    final class FakeHost: @unchecked Sendable {
        let identity: Curve25519.Signing.PrivateKey
        let verdict: String?, delay: Double, expectsTicket: Bool
        private let lock = NSLock()
        private var _tickets: [Data] = [], _hungUp = false
        var tickets: [Data] { lock.withLock { _tickets } }
        /// Whether the board closed the stream after it was told the verdict, or before.
        var hungUp: Bool { lock.withLock { _hungUp } }

        /// `verdict` nil: the host never answers the proof.
        init(verdict: String?, delay: Double = 0, expectsTicket: Bool = true, identity: Curve25519.Signing.PrivateKey = FakeHost.identity) {
            (self.verdict, self.delay, self.expectsTicket, self.identity) = (verdict, delay, expectsTicket, identity)
        }

        /// The host's identity: every fake is the same host reached different ways.
        static let identity = Curve25519.Signing.PrivateKey()

        func line() -> HostChannel.Line {
            var pair: [Int32] = [0, 0]
            precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            var one: Int32 = 1
            for fd in pair { setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) }
            let fd = pair[1]
            Thread.detachNewThread { self.serve(fd) }
            return HostChannel.framed(pair[0])
        }

        private func serve(_ fd: Int32) {
            defer { close(fd) }
            let info = Data("agentboard channel v1".utf8)
            let mine = Curve25519.KeyAgreement.PrivateKey()
            guard let boardKey = Self.frame(from: fd), boardKey.count == 32,
                  let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: boardKey),
                  let secret = try? mine.sharedSecretFromKeyAgreement(with: theirs) else { return }
            let salt = boardKey + mine.publicKey.rawRepresentation
            guard let signature = try? identity.signature(for: info + salt),
                  Self.send(mine.publicKey.rawRepresentation + signature, to: fd) else { return }
            let keys = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: info, outputByteCount: 64).withUnsafeBytes { Data($0) }
            let (opening, sealing) = (SymmetricKey(data: keys.prefix(32)), SymmetricKey(data: keys.suffix(32)))
            var heard: [Data] = []
            for number in 0..<(expectsTicket ? 3 : 2) {
                guard let message = Self.frame(from: fd), message.count >= 16,
                      let box = try? ChaChaPoly.SealedBox(nonce: HostChannel.nonce(UInt64(number)), ciphertext: message.dropLast(16), tag: message.suffix(16)),
                      let plain = try? ChaChaPoly.open(box, using: opening) else { return }
                heard.append(plain)
            }
            if expectsTicket { lock.withLock { _tickets.append(heard[0]) } }
            Thread.sleep(forTimeInterval: delay)
            guard let verdict else { return markHungUp(after: fd) }
            let sealed = try! ChaChaPoly.seal(Data(verdict.utf8), using: sealing, nonce: HostChannel.nonce(0))
            _ = Self.send(sealed.ciphertext + sealed.tag, to: fd)
            markHungUp(after: fd)
        }

        /// Waits for the board's end to close (or 5 seconds), and notes it closed.
        private func markHungUp(after fd: Int32) {
            var time = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
            var byte: UInt8 = 0
            while read(fd, &byte, 1) > 0 {}
            if errno != EAGAIN { lock.withLock { _hungUp = true } }
        }

        static func frame(from fd: Int32) -> Data? {
            func fill(_ count: Int) -> Data? {
                var data = Data(count: count), filled = 0
                while filled < count {
                    let got = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + filled, count - filled) }
                    guard got > 0 else { return nil }
                    filled += got
                }
                return data
            }
            guard let length = fill(4) else { return nil }
            return fill(Int(length.reduce(0) { $0 << 8 | UInt32($1) }))
        }

        static func send(_ message: Data, to fd: Int32) -> Bool {
            let frame = withUnsafeBytes(of: UInt32(message.count).bigEndian) { Data($0) } + message
            return frame.withUnsafeBytes { write(fd, $0.baseAddress!, frame.count) } == frame.count
        }
    }

    final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    /// A transport whose streams lead to `host`, or nowhere when it is nil.
    struct Fake: HostTransport {
        let id: String
        var title: String { "Fake \(id)" }
        var needsTicket = true
        var host: FakeHost?
        var available: @Sendable () -> TransportAvailability = { .ready }
        let dials = Count()
        func availability() -> TransportAvailability { available() }
        func dial(_ record: HostRecord, timeout: Double) -> HostChannel.Line? {
            dials.add()
            return host?.line()
        }
    }

    let board = HostChannel.Board(key: Curve25519.Signing.PrivateKey(), name: "Test Mac")

    /// Opens over `transports` to a host whose key is `key`; tickets are fresh random bytes, counted.
    func open(_ transports: [HostTransport], key: Curve25519.Signing.PrivateKey, host: UUID = UUID(), tickets: Count = Count(),
              took: Box<String?> = Box(nil)) -> HostChannel.Opened {
        HostChannel.open(host: HostRecord(id: host), hostKey: key.publicKey.rawRepresentation, board: board, carrying: .core,
                         transports: transports, timeout: 5, took: { took.value = $0 }) {
            tickets.add()
            return Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        }
    }

    final class Box<Value>: @unchecked Sendable {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    @Test func theOrderComesFromTheSettingAndSkipsWhatItDoesNotKnow() {
        let server = URL(string: "https://example.invalid")!
        #expect(HostChannel.transports(server: server, token: "t", order: "relay, tailscale,carrier-pigeon,direct").map(\.id) == ["relay", "tailscale", "direct"])
        #expect(HostChannel.transports(server: server, token: "t", order: "tailscale").map(\.id) == ["tailscale"])
        #expect(HostChannel.transports(server: server, token: "t", order: "").isEmpty)
    }

    @Test func eachAttemptThatNeedsATicketGetsItsOwn() throws {
        // Every host thinks it over for a second, so each has read its ticket before one wins and the others are closed.
        let first = FakeHost(verdict: "trusted", delay: 1), second = FakeHost(verdict: "trusted", delay: 1), keyless = FakeHost(verdict: "trusted", delay: 1, expectsTicket: false)
        let tickets = Count()
        let opened = open([Fake(id: "a", host: first), Fake(id: "b", host: second), Fake(id: "c", needsTicket: false, host: keyless)], key: FakeHost.identity, tickets: tickets)
        if let fd = opened.channel { close(fd) }
        #expect(opened.channel != nil)
        #expect(tickets.count == 2, "a ticket for each attempt that needs one, none for the one that doesn't")
        try waitUntil { first.tickets.count == 1 && second.tickets.count == 1 }
        #expect(first.tickets[0] != second.tickets[0], "no ticket is shared between attempts")
        #expect(keyless.tickets.isEmpty)
    }

    @Test func theFirstHandshakeWinsAndTheOthersAreClosed() throws {
        let slow = FakeHost(verdict: "trusted", delay: 1.5), fast = FakeHost(verdict: "trusted", delay: 0.1)
        let took = Box<String?>(nil)
        let started = Date()
        let raced = UUID(), slowWay = Fake(id: "slow", host: slow)
        let opened = open([slowWay, Fake(id: "fast", host: fast)], key: FakeHost.identity, host: raced, took: took)
        let fd = try #require(opened.channel)
        defer { close(fd) }
        #expect(took.value == "fast", "the first to answer, not the first in the order")
        #expect(Date().timeIntervalSince(started) < 1.2, "no wait for the slower one")
        // The loser's stream is closed while its host still thinks it over.
        try waitUntil { slow.hungUp }
        // Losing a race isn't failing: the slow transport is still tried next time.
        Thread.sleep(forTimeInterval: 0.3)
        if let again = open([slowWay], key: FakeHost.identity, host: raced).channel { close(again) }
        #expect(slowWay.dials.count == 2, "a loser closed by the winner isn't marked unreachable")

        // "pending" is an answer too: it wins over one that never comes.
        let waiting = FakeHost(verdict: "pending 3"), mute = FakeHost(verdict: nil)
        #expect(open([Fake(id: "mute", host: mute), Fake(id: "waiting", host: waiting)], key: FakeHost.identity) == .pending(trusted: 3))

        // Nothing answering: failed, with what the first transport says of it.
        let host = UUID()
        #expect(open([Fake(id: "x"), Fake(id: "y")], key: Curve25519.Signing.PrivateKey(), host: host) == .failed)
        #expect(HostChannel.failure(for: host) == "Not reachable over Fake x.")
    }

    @Test func aTransportThatFailedIsSkippedUntilTheNetworkChanges() {
        let host = UUID(), key = Curve25519.Signing.PrivateKey()
        let nowhere = Fake(id: "nowhere")
        #expect(open([nowhere], key: key, host: host) == .failed)
        #expect(open([nowhere], key: key, host: host) == .failed)
        #expect(nowhere.dials.count == 1, "skipped for a while after it failed")
        HostChannel.networkChanged()
        #expect(open([nowhere], key: key, host: host) == .failed)
        #expect(nowhere.dials.count == 2, "tried again on a new network")
        // Another host isn't skipped for this one's failure.
        #expect(open([nowhere], key: key) == .failed)
        #expect(nowhere.dials.count == 3)
    }

    @Test func aTransportThatWasUnavailableIsTriedAtOnceWhenItIsBack() {
        let host = UUID(), key = Curve25519.Signing.PrivateKey()
        let up = Box(true)
        let flaky = Fake(id: "vpn", available: { up.value ? .ready : .unavailable(reason: "Fake vpn isn't connected on this device.") })
        #expect(open([flaky], key: key, host: host) == .failed)
        up.value = false
        #expect(open([flaky], key: key, host: host) == .failed)
        #expect(HostChannel.failure(for: host) == "Fake vpn isn't connected on this device.")
        up.value = true
        #expect(open([flaky], key: key, host: host) == .failed)
        #expect(flaky.dials.count == 2, "dialed once before, never while down, and again once back")
    }

    @Test func tailscaleIsReadyOnlyWithATunnelInItsRanges() {
        func availability(_ interfaces: [(String, String)]) -> TransportAvailability {
            TailscaleTransport(interfaces: { interfaces.map { (name: $0.0, address: $0.1) } }).availability()
        }
        let down = TransportAvailability.unavailable(reason: "Tailscale isn't connected on this device.")
        #expect(availability([("utun4", "fd7a:115c:a1e0::1234")]) == .ready)
        #expect(availability([("utun2", "100.101.102.103")]) == .ready)
        #expect(availability([("utun2", "100.127.255.254")]) == .ready)
        #expect(availability([]) == down)
        #expect(availability([("en0", "100.101.102.103"), ("en0", "fd7a:115c:a1e0::1")]) == down, "not a tunnel")
        #expect(availability([("utun3", "100.63.255.255"), ("utun3", "100.128.0.1"), ("utun3", "fd7a:115c:a1e1::1"), ("utun3", "10.0.0.1")]) == down)
    }

    @Test func tailscaleDialsTheAdvertisedAddressesThenItsName() throws {
        // Both families on one port, so "localhost" answers whichever it resolves to first.
        let listener = socket(AF_INET6, SOCK_STREAM, 0)
        defer { close(listener) }
        var off: Int32 = 0
        setsockopt(listener, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        var size = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, size) } }
        try #require(bound == 0 && listen(listener, 8) == 0)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &size) } }
        let port = UInt16(bigEndian: address.sin6_port)
        let transport = TailscaleTransport(interfaces: { [] })
        func dial(_ path: HostPath?) -> HostChannel.Line? {
            let line = transport.dial(HostRecord(id: UUID(), addresses: ["127.0.0.1:\(port)"], paths: path.map { ["tailscale": $0] } ?? [:]), timeout: 5)
            line?.close()
            line?.dispose()
            return line
        }
        // One address that refuses, one that answers.
        #expect(dial(HostPath(addresses: ["127.0.0.1:1", "127.0.0.1:\(port)"])) != nil)
        // Nothing for this transport: the host's other addresses aren't its business.
        #expect(dial(nil) == nil && dial(HostPath(addresses: [], dnsName: "localhost")) == nil)
        // An address that never answers (TEST-NET-1); the name does, on the address's port.
        #expect(dial(HostPath(addresses: ["192.0.2.1:\(port)"], dnsName: "localhost")) != nil)
        #expect(dial(HostPath(addresses: ["192.0.2.1:\(port)"])) == nil)
    }

    private func waitUntil(_ seconds: Double = 5, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            try #require(Date() < deadline, "in time")
            Thread.sleep(forTimeInterval: 0.02)
        }
    }
}
