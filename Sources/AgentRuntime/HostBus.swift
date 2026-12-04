import Darwin
import Foundation

/// A board's `bus` channel to one host (docs/bus.md, Migration step 3): `boards` and `vault`
/// requests ride `control` with request ids, and each `tcp:<port>` connection is a `tunnel`
/// stream under credit flow control, all on one sealed channel instead of one per request or
/// connection. Callers still get a descriptor each, as from a channel of their own. The host
/// answers it all itself (the core never sees the vault or who a board is); the protocol is
/// written down in `core/crates/host/src/lanes.rs`.
final class HostBus: @unchecked Sendable {
    /// Tunnel chunks sent: small enough that a frame fits one sealed message.
    static let tunnelChunk = 16 * 1024

    private let fd: Int32
    private let state = NSCondition()
    private let writing = NSLock()
    private var buffer = Data()
    private var ended = false
    private var nextID: UInt32 = 1
    private var replies: [UInt32: Any] = [:]
    private var waiting: Set<UInt32> = []
    private var tunnels: [UInt32: Tunnel] = [:]
    /// Heard once, when the channel ends.
    var onEnd: (@Sendable () -> Void)?

    private final class Tunnel {
        let inner: Int32
        var credit = BusStream.initialCredit
        var received: UInt64 = 0
        /// The host ended its direction (a last chunk, or `close`).
        var remoteEnded = false
        init(inner: Int32) { self.inner = inner }
    }

    enum Begun { case bus(HostBus), legacy, failed }

    private init(fd: Int32, buffer: Data) {
        self.fd = fd
        self.buffer = buffer
    }

    deinit { close(fd) }

    /// Waits for the host's `{"bus":1}` on `fd`, a channel opened carrying `bus`. A host that
    /// doesn't speak it ends the channel at once: `legacy`. Takes `fd` either way.
    static func begin(_ fd: Int32, timeout: Double = 10) -> Begun {
        var patience = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        var buffer = Data(), chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let next: BusFrame?
            do { next = try BusFrame.next(in: &buffer) } catch { break }
            if let frame = next {
                let hello = (try? JSONSerialization.jsonObject(with: frame.payload)) as? [String: Any]
                guard frame.lane == .control, hello?["bus"] as? Int == 1 else { break }
                patience = timeval(tv_sec: 0, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
                let bus = HostBus(fd: fd, buffer: buffer)
                Thread.detachNewThread { bus.read() }
                return .bus(bus)
            }
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            if count == 0 {
                close(fd)
                return .legacy
            }
            guard count > 0 else { break }
            buffer.append(contentsOf: chunk[..<count])
        }
        close(fd)
        return .failed
    }

    // MARK: Sending

    private func send(_ frame: BusFrame) -> Bool {
        let bytes = frame.encoded()
        return writing.withLock {
            bytes.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let count = write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { return false }
                    offset += count
                }
                return true
            }
        }
    }

    private func control(_ message: [String: Any]) -> Bool {
        guard let payload = try? JSONSerialization.data(withJSONObject: message, options: .sortedKeys) else { return false }
        return send(BusFrame(lane: .control, payload: payload))
    }

    private func newID() -> UInt32 {
        state.withLock {
            defer { nextID &+= 1 }
            return nextID
        }
    }

    // MARK: Requests

    /// One `boards` or `vault` request; its reply as one JSON line, nil when the host doesn't answer.
    func ask(_ kind: String, _ request: Data, timeout: Double = 10) -> Data? {
        guard let body = try? JSONSerialization.jsonObject(with: request) else { return nil }
        let id = newID()
        state.withLock { waiting.insert(id) }
        defer { state.withLock { waiting.remove(id); replies[id] = nil } }
        guard control(["id": id, kind: body]) else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        let reply: Any? = state.withLock {
            while replies[id] == nil, !ended, state.wait(until: deadline) {}
            return replies[id]
        }
        guard let reply, let data = try? JSONSerialization.data(withJSONObject: reply, options: .fragmentsAllowed) else { return nil }
        return data + Data([10])
    }

    /// A descriptor that takes `kind` requests one JSON line each and gives each reply as a
    /// line, as a channel carrying `boards` or `vault` does; it ends when the host doesn't answer.
    func requests(_ kind: String) -> Int32? {
        var pair: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return nil }
        let inner = pair[1]
        Self.noSignal(inner)
        Thread.detachNewThread { [self] in
            var unread = Data(), chunk = [UInt8](repeating: 0, count: 16 * 1024)
            reading: while true {
                while let end = unread.firstIndex(of: 10) {
                    let line = Data(unread[unread.startIndex..<end])
                    unread = Data(unread[(end + 1)...])
                    guard let reply = ask(kind, line), Self.writeAll(reply, to: inner) else { break reading }
                }
                let count = Darwin.read(inner, &chunk, chunk.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0, unread.count < 256 * 1024 else { break }
                unread.append(contentsOf: chunk[..<count])
            }
            close(inner)
        }
        return pair[0]
    }

    // MARK: Tunnels

    /// A descriptor carrying a connection to `port` on the host's loopback, as a channel
    /// carrying `tcp:<port>` does: it ends when the host can't reach the port.
    func tunnel(port: UInt16) -> Int32? {
        var pair: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return nil }
        let inner = pair[1], id = newID()
        Self.noSignal(inner)
        let tunnel = Tunnel(inner: inner)
        let alive = state.withLock { () -> Bool in
            guard !ended else { return false }
            tunnels[id] = tunnel
            return true
        }
        guard alive, control(["open": ["stream": id, "port": Int(port)]]) else {
            state.withLock { tunnels[id] = nil }
            close(pair[0])
            close(inner)
            return nil
        }
        Thread.detachNewThread { [self] in pump(id, tunnel) }
        return pair[0]
    }

    /// What the caller writes, to the host within the credit it grants; then, once the host is
    /// done too, the stream is closed on both sides.
    private func pump(_ id: UInt32, _ tunnel: Tunnel) {
        var chunk = [UInt8](repeating: 0, count: Self.tunnelChunk)
        var offset: UInt64 = 0
        while true {
            let count = Darwin.read(tunnel.inner, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            let granted = state.withLock { () -> Bool in
                while tunnel.credit < count, !tunnel.remoteEnded, !ended { state.wait() }
                guard !tunnel.remoteEnded, !ended else { return false }
                tunnel.credit -= count
                return true
            }
            let header = Data(bigEndian: id) + Data(bigEndian: offset)
            guard granted, send(BusFrame(lane: .tunnel, payload: header + Data(chunk[..<count]))) else { break }
            offset += UInt64(count)
        }
        _ = send(BusFrame(lane: .tunnel, flags: .last, payload: Data(bigEndian: id) + Data(bigEndian: offset)))
        // The reply may still be coming: the stream ends once the host's side has.
        state.withLock { while !tunnel.remoteEnded, !ended { state.wait() } }
        _ = control(["close": ["stream": id]])
        state.withLock { tunnels[id] = nil }
        close(tunnel.inner)
    }

    // MARK: Reading

    private func read() {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        reading: while true {
            do {
                while let frame = try BusFrame.next(in: &buffer) { handle(frame) }
            } catch {
                break
            }
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            buffer.append(contentsOf: chunk[..<count])
        }
        let open = state.withLock { () -> [Tunnel] in
            ended = true
            state.broadcast()
            return Array(tunnels.values)
        }
        for tunnel in open { shutdown(tunnel.inner, SHUT_RDWR) }
        shutdown(fd, SHUT_RDWR)
        onEnd?()
    }

    private func handle(_ frame: BusFrame) {
        switch frame.lane {
        case .control:
            guard let message = (try? JSONSerialization.jsonObject(with: frame.payload)) as? [String: Any] else { return }
            if let id = (message["id"] as? NSNumber)?.uint32Value, let reply = message["reply"] {
                state.withLock {
                    if waiting.contains(id) { replies[id] = reply }
                    state.broadcast()
                }
            } else if let credit = message["credit"] as? [String: Any], let id = (credit["stream"] as? NSNumber)?.uint32Value,
                      let bytes = credit["bytes"] as? Int {
                state.withLock {
                    tunnels[id]?.credit += bytes
                    state.broadcast()
                }
            } else if let close = message["close"] as? [String: Any], let id = (close["stream"] as? NSNumber)?.uint32Value {
                let tunnel = state.withLock { () -> Tunnel? in
                    tunnels[id]?.remoteEnded = true
                    state.broadcast()
                    return tunnels[id]
                }
                if let tunnel { shutdown(tunnel.inner, SHUT_RDWR) }
            }
        case .tunnel:
            guard let id = BusStream.id(of: frame), let tunnel = state.withLock({ tunnels[id] }) else { return }
            let offset = frame.payload.readBigEndian(at: 4, as: UInt64.self)
            let bytes = frame.payload.dropFirst(BusStream.headerSize)
            // shortcut: a caller slow to read holds up every lane here; a writer per tunnel if that shows.
            guard offset == tunnel.received, Self.writeAll(Data(bytes), to: tunnel.inner) else {
                state.withLock {
                    tunnel.remoteEnded = true
                    state.broadcast()
                }
                shutdown(tunnel.inner, SHUT_RDWR)
                _ = control(["close": ["stream": id]])
                return
            }
            tunnel.received += UInt64(bytes.count)
            if frame.flags.contains(.last) {
                shutdown(tunnel.inner, SHUT_WR)
                state.withLock {
                    tunnel.remoteEnded = true
                    state.broadcast()
                }
            } else if !bytes.isEmpty {
                _ = control(["credit": ["stream": id, "bytes": bytes.count]])
            }
        default:
            break
        }
    }

    // MARK: One bus per host

    private static let registry = Registry()

    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        /// Held while a bus is being opened, so a page's many connections share the first.
        // shortcut: one lock for every host, so a slow host delays opening another's bus; per-host if that shows.
        let opening = NSLock()
        var buses: [String: HostBus] = [:]
        /// Hosts that ended a channel carrying `bus` at once: older ones, asked per channel as before.
        // shortcut: remembered until the app quits, so a host updated meanwhile is asked the old way until then.
        var legacy: Set<String> = []
    }

    /// `carrying` (`boards`, `vault` or `tcp:`) on the bus to the host `key` names, opened with
    /// `open` (a channel carrying `bus`) when there is none yet. Nil when the host is an older
    /// one, to ask with a channel of its own.
    static func carry(_ carrying: HostChannel.Carrying, key: String, open: () -> HostChannel.Opened) -> HostChannel.Opened? {
        let registry = registry
        guard !registry.lock.withLock({ registry.legacy.contains(key) }) else { return nil }
        var refused = HostChannel.Opened.failed
        let found: HostBus? = registry.opening.withLock {
            if let bus = registry.lock.withLock({ registry.buses[key] }) { return bus }
            let opened = open()
            guard let fd = opened.channel else {
                refused = opened
                return nil
            }
            switch begin(fd) {
            case .bus(let bus):
                bus.onEnd = { registry.lock.withLock { if registry.buses[key] === bus { registry.buses[key] = nil } } }
                registry.lock.withLock { registry.buses[key] = bus }
                return bus
            case .legacy:
                registry.lock.withLock { _ = registry.legacy.insert(key) }
                return nil
            case .failed:
                return nil
            }
        }
        guard let bus = found else {
            // Not trusted (yet), or nothing answered: as `open` said; an older host: its own channel.
            if registry.lock.withLock({ registry.legacy.contains(key) }) { return nil }
            return refused
        }
        let fd: Int32? = switch carrying {
        case .tcp(let port): bus.tunnel(port: port)
        case .boards: bus.requests("boards")
        case .vault: bus.requests("vault")
        case .core, .bus: nil
        }
        return fd.map { .channel($0) } ?? .failed
    }

    /// For tests: a bus on a descriptor that already said hello.
    static func on(_ fd: Int32) -> HostBus? {
        if case .bus(let bus) = begin(fd) { return bus }
        return nil
    }

    private static func noSignal(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }
}
