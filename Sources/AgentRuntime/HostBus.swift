import CryptoKit
import Darwin
import Foundation

/// A board's bus session with one host (docs/bus.md "Lines and lanes"): `boards` requests ride
/// `control` on an interactive line; `vault` requests (`sync`) and each `tcp:<port>` connection (a
/// `tunnel` stream under credit flow control) ride a background line that joins the session with a
/// proof made with the key derived from the channel's keys. Frames are compressed per lane. When the
/// interactive line drops, the next request resumes the session (replies numbered by `seq` come
/// again, request ids make resending safe); tunnels fail with their line. Callers still get a
/// descriptor each, as from a channel of their own. The protocol is written down in
/// `core/crates/host/src/lanes.rs`.
final class HostBus: @unchecked Sendable {
    typealias Open = @Sendable () -> Int32?

    private let open: Open
    private let keyOf: @Sendable (Int32) -> SymmetricKey?
    private let state = NSCondition()
    /// Held while a line is being opened, so concurrent requests share it.
    private let connecting = NSLock()
    private var interactive: Line?
    private var background: Line?
    /// The session the lines belong to, its key, and the last reply number heard.
    private var session: (id: String, key: SymmetricKey)?
    private var seq: UInt64 = 0
    private var nextID: UInt32 = 1
    /// Requests not answered yet, sent again on a resumed line: (kind, body).
    private var pending: [UInt32: (String, Any)] = [:]
    private var replies: [UInt32: Any] = [:]
    private var tunnels: [UInt32: Tunnel] = [:]
    /// Round trip and bandwidth: tunnels slow while the interactive round trip is high.
    private var polite = BusScheduler()
    private var resending = false

    /// One sealed channel carrying `bus`.
    private final class Line: @unchecked Sendable {
        let fd: Int32
        let background: Bool
        let writing = NSLock()
        let outgoing = BusZstd()
        let incoming = BusZstd()
        var buffer = Data()
        var partial: [BusLane: Data] = [:]
        var ended = false
        init(fd: Int32, background: Bool) {
            self.fd = fd
            self.background = background
        }
        deinit { close(fd) }

        func send(_ frame: BusFrame) -> Bool {
            writing.withLock {
                let bytes = outgoing.compress(frame).encoded()
                return HostBus.writeAll(bytes, to: fd)
            }
        }

        /// A JSON message, split into frames of at most 64 KiB, the last flagged.
        func say(_ lane: BusLane, _ message: Any) -> Bool {
            guard let payload = try? JSONSerialization.data(withJSONObject: message, options: .sortedKeys) else { return false }
            var start = payload.startIndex
            repeat {
                let end = min(start + BusFrame.maxPayload, payload.endIndex)
                guard send(BusFrame(lane: lane, flags: end == payload.endIndex ? .last : [], payload: Data(payload[start..<end]))) else { return false }
                start = end
            } while start < payload.endIndex
            return true
        }

        /// The next frame, inflated; nil when the line ends or breaks.
        func next() -> BusFrame? {
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                do {
                    if let frame = try BusFrame.next(in: &buffer) { return try incoming.decompress(frame) }
                } catch {
                    return nil
                }
                let count = Darwin.read(fd, &chunk, chunk.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return nil }
                buffer.append(contentsOf: chunk[..<count])
            }
        }

        /// A whole JSON message once its last frame is in; nil while it isn't.
        func message(_ frame: BusFrame) -> [String: Any]? {
            partial[frame.lane, default: Data()].append(frame.payload)
            guard frame.flags.contains(.last), let whole = partial.removeValue(forKey: frame.lane) else { return nil }
            return (try? JSONSerialization.jsonObject(with: whole)) as? [String: Any]
        }

        /// The next control message, before the reader starts; status messages are skipped.
        func handshake() -> [String: Any]? {
            while let frame = next() {
                if let message = message(frame), frame.lane == .control { return message }
            }
            return nil
        }
    }

    private final class Tunnel {
        let inner: Int32
        var credit = BusStream.initialCredit
        var received: UInt64 = 0
        /// The host ended its direction (a last chunk, `close`, or the line dropped).
        var remoteEnded = false
        init(inner: Int32) { self.inner = inner }
    }

    private init(open: @escaping Open, keyOf: @escaping @Sendable (Int32) -> SymmetricKey?) {
        self.open = open
        self.keyOf = keyOf
    }

    enum Begun { case bus(HostBus), legacy, failed }

    // MARK: Lines

    private enum Hello { case line(Line, String, SymmetricKey?), legacy, failed }

    /// Waits for the host's `{"bus":1,"session":id}` on `fd`, a channel opened carrying `bus`. A host
    /// that doesn't speak it ends the channel at once: `legacy`.
    private func hello(_ fd: Int32, background: Bool, timeout: Int = 10) -> Hello {
        var patience = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        Self.noSignal(fd)
        let key = keyOf(fd)
        let line = Line(fd: fd, background: background)
        var chunk = [UInt8](repeating: 0, count: 4096)
        // The first read tells an older host (it ends the channel at once) from a silent one.
        var count = Darwin.read(fd, &chunk, chunk.count)
        while count < 0 && errno == EINTR { count = Darwin.read(fd, &chunk, chunk.count) }
        if count == 0 { return .legacy }
        guard count > 0 else { return .failed }
        line.buffer.append(contentsOf: chunk[..<count])
        guard let said = line.handshake(), said["bus"] as? Int == 1, let id = said["session"] as? String else { return .failed }
        return .line(line, id, key)
    }

    /// Reads after the handshake: no timeout, the pings tell a dead line.
    private func start(_ line: Line) {
        var patience = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(line.fd, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        Thread.detachNewThread { [self] in read(line) }
        if !line.background { Thread.detachNewThread { [self] in ping(line) } }
    }

    /// The first line, opened when the bus is made: tells an older host apart.
    private func first() -> Begun {
        guard let fd = open() else { return .failed }
        switch hello(fd, background: false) {
        case .legacy: return .legacy
        case .failed: return .failed
        case .line(let line, let id, let key):
            guard let key else { return .failed }
            state.withLock {
                session = (id, key)
                interactive = line
            }
            start(line)
            return .bus(self)
        }
    }

    /// The line to send on, opened (resumed or joined) when there is none.
    private func line(background wanted: Bool) -> Line? {
        if let line = state.withLock({ wanted ? background : interactive }) { return line }
        return connecting.withLock { () -> Line? in
            if let line = state.withLock({ wanted ? background : interactive }) { return line }
            if wanted, state.withLock({ interactive }) == nil, line(background: false) == nil { return nil }
            guard let fd = open(), case .line(let line, let fresh, let key) = hello(fd, background: wanted) else { return nil }
            let (old, heard) = state.withLock { (session, seq) }
            if wanted {
                guard let old else { return nil }
                guard line.say(.control, ["join": ["session": old.id, "proof": BusSession.proof(sessionKey: old.key, session: old.id)]]),
                      line.handshake()?["joined"] as? Bool == true else { return nil }
            } else if let old {
                guard line.say(.control, ["resume": ["session": old.id, "proof": BusSession.proof(sessionKey: old.key, session: old.id), "seq": heard]]),
                      let answer = line.handshake() else { return nil }
                if answer["resumed"] as? Bool != true {
                    // The host forgot the session (restarted, or gone too long): this line's fresh one.
                    guard let key else { return nil }
                    state.withLock {
                        session = (fresh, key)
                        seq = 0
                    }
                }
            }
            state.withLock {
                if wanted { background = line } else { interactive = line }
            }
            start(line)
            return line
        }
    }

    // MARK: Requests

    private func newID() -> UInt32 {
        state.withLock {
            defer { nextID &+= 1 }
            return nextID
        }
    }

    /// Where a request kind rides: `boards` interactive `control`, `vault` background `sync`.
    private static func route(_ kind: String) -> (background: Bool, lane: BusLane) {
        kind == "vault" ? (true, .sync) : (false, .control)
    }

    /// One `boards` or `vault` request; its reply as one JSON line, nil when the host doesn't
    /// answer by `timeout`. A dropped line is reopened and the request sent again with its id.
    func ask(_ kind: String, _ request: Data, timeout: Double = 10) -> Data? {
        guard let body = try? JSONSerialization.jsonObject(with: request) else { return nil }
        let id = newID()
        state.withLock { pending[id] = (kind, body) }
        defer { state.withLock { pending[id] = nil; replies[id] = nil } }
        let route = Self.route(kind)
        if line(background: route.background)?.say(route.lane, ["id": id, kind: body]) != true { resend() }
        let deadline = Date().addingTimeInterval(timeout)
        let reply: Any? = state.withLock {
            while replies[id] == nil, state.wait(until: deadline) {}
            return replies[id]
        }
        guard let reply, let data = try? JSONSerialization.data(withJSONObject: reply, options: .fragmentsAllowed) else { return nil }
        return data + Data([10])
    }

    /// Reopens dropped lines and sends what is still unanswered, backing off from 0.5 s to 30 s
    /// while anything is.
    private func resend() {
        let starting = state.withLock { () -> Bool in
            guard !resending else { return false }
            resending = true
            return true
        }
        guard starting else { return }
        Thread.detachNewThread { [self] in
            var wait = 0.5
            while true {
                let waiting = state.withLock { () -> [(UInt32, String, Any)]? in
                    let left = pending.map { ($0.key, $0.value.0, $0.value.1) }
                    if left.isEmpty { resending = false }
                    return left.isEmpty ? nil : left
                }
                guard let waiting else { return }
                let sent = waiting.allSatisfy { id, kind, body in
                    let route = Self.route(kind)
                    return line(background: route.background)?.say(route.lane, ["id": id, kind: body]) == true
                }
                if sent {
                    state.withLock { resending = false }
                    return
                }
                Thread.sleep(forTimeInterval: wait)
                wait = min(wait * 2, 30)
            }
        }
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
    /// carrying `tcp:<port>` does: it ends when the host can't reach the port or the line drops.
    func tunnel(port: UInt16) -> Int32? {
        guard let line = line(background: true) else { return nil }
        var pair: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return nil }
        let inner = pair[1], id = newID()
        Self.noSignal(inner)
        let tunnel = Tunnel(inner: inner)
        let alive = state.withLock { () -> Bool in
            guard !line.ended else { return false }
            tunnels[id] = tunnel
            return true
        }
        guard alive, line.say(.control, ["open": ["stream": id, "port": Int(port)]]) else {
            state.withLock { tunnels[id] = nil }
            close(pair[0])
            close(inner)
            return nil
        }
        Thread.detachNewThread { [self] in pump(id, tunnel, on: line) }
        return pair[0]
    }

    /// What the caller writes, to the host within the credit it grants and while the interactive
    /// round trip stays low, in chunks sized by the measured bandwidth; then, once the host is
    /// done too, the stream is closed on both sides.
    private func pump(_ id: UInt32, _ tunnel: Tunnel, on line: Line) {
        var chunk = [UInt8](repeating: 0, count: BusFrame.maxPayload)
        var offset: UInt64 = 0
        while true {
            // shortcut: polled every 20 ms while the round trip is high; a wake-up from `noteRTT` if that ever costs.
            while state.withLock({ polite.yielding && !line.ended && !tunnel.remoteEnded }) { Thread.sleep(forTimeInterval: 0.02) }
            let size = state.withLock { polite.chunkSize } - BusStream.headerSize
            let count = Darwin.read(tunnel.inner, &chunk, size)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            let granted = state.withLock { () -> Bool in
                while tunnel.credit < count, !tunnel.remoteEnded, !line.ended { state.wait() }
                guard !tunnel.remoteEnded, !line.ended else { return false }
                tunnel.credit -= count
                return true
            }
            let header = Data(bigEndian: id) + Data(bigEndian: offset)
            guard granted, line.send(BusFrame(lane: .tunnel, payload: header + Data(chunk[..<count]))) else { break }
            offset += UInt64(count)
        }
        _ = line.send(BusFrame(lane: .tunnel, flags: .last, payload: Data(bigEndian: id) + Data(bigEndian: offset)))
        // The reply may still be coming: the stream ends once the host's side has.
        state.withLock { while !tunnel.remoteEnded, !line.ended { state.wait() } }
        _ = line.say(.control, ["close": ["stream": id]])
        state.withLock { tunnels[id] = nil }
        close(tunnel.inner)
    }

    // MARK: Reading

    private static func clock() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    /// Pings the host every second on `status`; a line silent for 25 s is dead.
    private func ping(_ line: Line) {
        var heard = Self.clock()
        while !state.withLock({ line.ended }) {
            guard line.say(.status, ["ping": Int(Self.clock() * 1000)]) else { break }
            Thread.sleep(forTimeInterval: 1)
            let last = state.withLock { lastHeard[ObjectIdentifier(line)] } ?? heard
            heard = max(heard, last)
            if Self.clock() - heard > 25 {
                shutdown(line.fd, SHUT_RDWR)
                break
            }
        }
    }

    private var lastHeard: [ObjectIdentifier: Double] = [:]

    private func read(_ line: Line) {
        while let frame = line.next() {
            state.withLock { lastHeard[ObjectIdentifier(line)] = Self.clock() }
            handle(frame, on: line)
        }
        let (open, waiting) = state.withLock { () -> ([Tunnel], Bool) in
            line.ended = true
            lastHeard[ObjectIdentifier(line)] = nil
            if interactive === line { interactive = nil }
            if background === line { background = nil }
            state.broadcast()
            // The line's tunnels fail with it: callers open new ones.
            let open = line.background ? Array(tunnels.values) : []
            open.forEach { $0.remoteEnded = true }
            return (open, !pending.isEmpty)
        }
        for tunnel in open { shutdown(tunnel.inner, SHUT_RDWR) }
        shutdown(line.fd, SHUT_RDWR)
        if waiting { resend() }
    }

    private func handle(_ frame: BusFrame, on line: Line) {
        if frame.lane == .tunnel {
            received(frame, on: line)
            return
        }
        guard let message = line.message(frame) else { return }
        if frame.lane == .status {
            if let sent = message["ping"] {
                _ = line.say(.status, ["pong": sent])
            } else if let sent = (message["pong"] as? NSNumber)?.doubleValue {
                state.withLock { polite.noteRTT(max(Self.clock() - sent / 1000, 0)) }
            }
            return
        }
        if let id = (message["id"] as? NSNumber)?.uint32Value, let reply = message["reply"] {
            state.withLock {
                if let number = (message["seq"] as? NSNumber)?.uint64Value, !line.background { seq = max(seq, number) }
                if pending[id] != nil { replies[id] = reply }
                state.broadcast()
            }
        } else if let credit = message["credit"] as? [String: Any], let id = (credit["stream"] as? NSNumber)?.uint32Value,
                  let bytes = credit["bytes"] as? Int {
            state.withLock {
                tunnels[id]?.credit += bytes
                polite.noteGranted(bytes, at: Self.clock())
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
    }

    private func received(_ frame: BusFrame, on line: Line) {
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
            _ = line.say(.control, ["close": ["stream": id]])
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
            _ = line.say(.control, ["credit": ["stream": id, "bytes": bytes.count]])
        }
    }

    // MARK: One bus per host

    private static let registry = Registry()

    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        /// Held while a bus is being made, so a page's many connections share the first.
        // shortcut: one lock for every host, so a slow host delays opening another's bus; per-host if that shows.
        let opening = NSLock()
        /// Kept while the app runs: a dropped line is reopened by the next request.
        var buses: [String: HostBus] = [:]
        /// Hosts that ended a channel carrying `bus` at once: older ones, asked per channel as before.
        // shortcut: remembered until the app quits, so a host updated meanwhile is asked the old way until then.
        var legacy: Set<String> = []
    }

    /// `carrying` (`boards`, `vault` or `tcp:`) on the bus to the host `key` names, opened with
    /// `open` (a channel carrying `bus`) when there is none yet. Nil when the host is an older
    /// one, to ask with a channel of its own.
    static func carry(_ carrying: HostChannel.Carrying, key: String, open: @escaping @Sendable () -> HostChannel.Opened) -> HostChannel.Opened? {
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
            let handed = NSLock(), first = UnsafeSendableBox(fd)
            let bus = HostBus(open: {
                // The channel just opened goes to the first line; later lines open their own.
                if let fd = handed.withLock({ () -> Int32? in defer { first.value = nil }; return first.value }) { return fd }
                return open().channel
            }, keyOf: { HostChannel.sessionKey(of: $0) })
            switch bus.first() {
            case .bus:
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

    /// For tests: a bus whose lines `open` gives, each channel's session key `key`.
    static func on(key: SymmetricKey, open: @escaping Open) -> HostBus? {
        let bus = HostBus(open: open, keyOf: { _ in key })
        if case .bus = bus.first() { return bus }
        return nil
    }

    private final class UnsafeSendableBox: @unchecked Sendable {
        var value: Int32?
        init(_ value: Int32) { self.value = value }
    }

    private static func noSignal(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    fileprivate static func writeAll(_ data: Data, to fd: Int32) -> Bool {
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
