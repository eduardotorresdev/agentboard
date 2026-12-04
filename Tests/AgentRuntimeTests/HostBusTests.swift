import Darwin
import Foundation
import Testing
@testable import AgentRuntime

/// A board's `bus` channel against a host written from `core/crates/host/src/lanes.rs`: a vault
/// request on `control` and an echoing port on a `tunnel` stream, over one descriptor.
struct HostBusTests {
    /// Says hello, answers `vault` requests with a key, and echoes every tunnel chunk back.
    private static func fakeHost(_ fd: Int32) {
        func send(_ frame: BusFrame) {
            let bytes = frame.encoded()
            _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        }
        func control(_ message: [String: Any]) {
            send(BusFrame(lane: .control, payload: try! JSONSerialization.data(withJSONObject: message)))
        }
        control(["bus": 1])
        var buffer = Data(), chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            while let frame = try? BusFrame.next(in: &buffer) {
                if frame.lane == .control, let message = (try? JSONSerialization.jsonObject(with: frame.payload)) as? [String: Any],
                   message["vault"] != nil {
                    control(["id": message["id"]!, "reply": ["key": "secret"]])
                } else if frame.lane == .tunnel {
                    send(frame)
                }
            }
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { break }
            buffer.append(contentsOf: chunk[..<count])
        }
        close(fd)
    }

    @Test func vaultAndTunnelRideLanesOfOneChannel() throws {
        var pair: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let host = pair[1]
        Thread.detachNewThread { Self.fakeHost(host) }
        let bus = try #require(HostBus.on(pair[0]))

        let reply = try #require(bus.ask("vault", Data(#"{"get":{}}"#.utf8)))
        #expect(reply.last == 10)
        #expect((try JSONSerialization.jsonObject(with: reply) as? [String: Any])?["key"] as? String == "secret")

        let tunnel = try #require(bus.tunnel(port: 8080))
        defer { close(tunnel) }
        var patience = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(tunnel, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        let sent = (0..<40 * 1024).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        // Written apart: every hop's buffer is smaller than what goes round.
        Thread.detachNewThread { _ = sent.withUnsafeBytes { write(tunnel, $0.baseAddress, $0.count) } }
        var echoed: [UInt8] = [], chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while echoed.count < sent.count {
            let count = read(tunnel, &chunk, chunk.count)
            try #require(count > 0, "the tunnel echoes")
            echoed += chunk[..<count]
        }
        #expect(echoed == sent)
    }
}
