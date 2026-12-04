import CryptoKit
import Darwin
import Foundation

/// A board's end of a channel to another host's core, made straight to the host or relayed by
/// the account server, and sealed end to end either way (see "The channel" in docs/hosts.md). What comes out is a descriptor carrying the
/// core's own frame stream, which `CoreClient.open(on:)` reads like its socket.
public enum HostChannel {
    static let info = Data("agentboard channel v1".utf8)
    /// Per message; the server refuses messages over 1 MiB.
    static let chunk = 64 * 1024

    /// What a channel carries: the host's core, a port on the host's loopback, or the host's
    /// list of boards (see "Board identity" in docs/hosts.md).
    public enum Carrying: Sendable {
        /// `bus`: boards, vault and ports at once, as lanes (`HostBus`); asked for by `open` itself.
        case core, tcp(port: UInt16), boards, vault, bus

        /// What a trusted board says after the host's verdict.
        var text: String {
            switch self {
            case .core: "core"
            case .tcp(let port): "tcp:\(port)"
            case .boards: "boards"
            case .vault: "vault"
            case .bus: "bus"
            }
        }
    }

    /// Who opens the channel: this board's own key, which the host decides by, and what the
    /// computer calls itself (shown beside the key's fingerprint, never decided by).
    public struct Board: Sendable {
        public let key: Curve25519.Signing.PrivateKey
        public let name: String

        public init(key: Curve25519.Signing.PrivateKey, name: String) {
            self.key = key
            self.name = name
        }
    }

    /// How opening a channel went.
    public enum Opened: Sendable, Equatable {
        /// A descriptor carrying what was asked for.
        case channel(Int32)
        /// The host answered, and doesn't trust this board yet; it trusts `trusted` boards.
        case pending(trusted: Int)
        /// Offline, not who its key says, or nothing answered.
        case failed

        public var channel: Int32? { if case .channel(let fd) = self { fd } else { nil } }
    }

    static let boardInfo = Data("agentboard board v1".utf8)

    /// A key as people compare it: the first 10 bytes of the SHA-256 of its 32 bytes, lowercase
    /// hex in five groups of four.
    public static func fingerprint(of key: Data) -> String {
        let hex = SHA256.hash(data: key).prefix(10).map { String(format: "%02x", $0) }.joined()
        return stride(from: 0, to: hex.count, by: 4).map { String(hex.dropFirst($0).prefix(4)) }.joined(separator: " ")
    }

    /// What a board's proof signs: this channel's two ephemeral keys and the host it is for.
    static func signed(boardEphemeral: Data, hostEphemeral: Data, hostIdentity: Data) -> Data {
        boardInfo + boardEphemeral + hostEphemeral + hostIdentity
    }

    /// A board's proof: its key, its signature, and its name cut to 64 bytes of whole characters.
    static func proof(_ board: Board, boardEphemeral: Data, hostEphemeral: Data, hostIdentity: Data) -> Data? {
        guard let signature = try? board.key.signature(for: signed(boardEphemeral: boardEphemeral, hostEphemeral: hostEphemeral, hostIdentity: hostIdentity)) else { return nil }
        var name = board.name
        while name.utf8.count > 64 { name.removeLast() }
        return board.key.publicKey.rawRepresentation + signature + Data(name.utf8)
    }

    /// The host's verdict as it says it; nil for anything else.
    static func verdict(_ text: Data) -> Opened? {
        let words = String(decoding: text, as: UTF8.self).split(separator: " ", omittingEmptySubsequences: false)
        if words == ["trusted"] { return .channel(-1) }
        if words.count == 2, words[0] == "pending", let trusted = Int(words[1]), trusted >= 0 { return .pending(trusted: trusted) }
        return nil
    }

    /// The transports a board tries: the hidden user default `transports` (ids separated by
    /// commas; `tailscale` when unset), so a build can be pointed back to `direct,relay` while
    /// Tailscale settles (docs/transports.md, "Rollout"). Unknown ids are skipped.
    public static func transports(server: URL, token: String, order: String? = nil) -> [HostTransport] {
        ids(order).compactMap { id -> HostTransport? in
            switch id {
            case TailscaleTransport.id: TailscaleTransport()
            case DirectTransport.id: DirectTransport()
            case RelayTransport.id: RelayTransport(server: server, token: token)
            default: nil
            }
        }
    }

    /// The ids in `order`, or in the `transports` user default when nil.
    public static func ids(_ order: String? = nil) -> [String] {
        (order ?? UserDefaults.standard.string(forKey: "transports") ?? TailscaleTransport.id)
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Opens a channel to `host`, whose identity key is `hostKey` (the `public_key` it
    /// registered), as `board`, carrying `carrying`, over `transports` (`transports(server:token:)`
    /// when nil); `took` hears the id of the one that carried it. Blocks until the host proved
    /// who it is and said whether it trusts this board, or `timeout`: call it off the main thread.
    public static func open(server: URL, token: String, host: HostRecord, hostKey: Data, board: Board, carrying: Carrying = .core,
                            transports: [HostTransport]? = nil, timeout: Double = 15, took: ((String) -> Void)? = nil) -> Opened {
        open(host: host, hostKey: hostKey, board: board, carrying: carrying, transports: transports ?? self.transports(server: server, token: token),
             timeout: timeout, took: took) { ticket(server: server, token: token, host: host.id) }
    }

    /// As before transports: the host's `addresses` directly, then the relay (pilots, end-to-end tests).
    public static func open(server: URL, token: String, host: UUID, hostKey: Data, board: Board, carrying: Carrying = .core,
                            addresses: [String] = [], timeout: Double = 15, took: ((String) -> Void)? = nil) -> Opened {
        let transports: [HostTransport] = (addresses.isEmpty ? [] : [DirectTransport()]) + [RelayTransport(server: server, token: token)]
        return open(server: server, token: token, host: HostRecord(id: host, addresses: addresses), hostKey: hostKey, board: board,
                    carrying: carrying, transports: transports, timeout: timeout, took: took)
    }

    /// Dials every transport that is ready and not skipped at once, runs one handshake per
    /// stream, and keeps the first the host answers on (trusted or pending); the others are
    /// closed, their tickets wasted. `ticket` gives one ticket, asked once per attempt that needs it.
    static func open(host: HostRecord, hostKey: Data, board: Board, carrying: Carrying, transports: [HostTransport], timeout: Double,
                     took: ((String) -> Void)?, ticket: @escaping @Sendable () -> Data?) -> Opened {
        // Boards, vault and ports ride lanes of one `bus` channel; a host too old for it, a channel each.
        switch carrying {
        case .boards, .vault, .tcp:
            let key = "\(host.id) \(hostKey.base64EncodedString())"
            if let opened = HostBus.carry(carrying, key: key, open: {
                Self.open(host: host, hostKey: hostKey, board: board, carrying: .bus, transports: transports, timeout: timeout, took: nil, ticket: ticket)
            }) {
                return opened
            }
        case .core, .bus:
            break
        }
        guard let identity = try? Curve25519.Signing.PublicKey(rawRepresentation: hostKey) else { return .failed }
        let kind = Data(carrying.text.utf8)
        var ready: [HostTransport] = []
        var reason: String?
        for transport in transports {
            if case .unavailable(let why) = transport.availability() {
                reason = reason ?? why
                // Once it is back (the VPN turned on) it is tried at once, whatever failed before.
                unreachable.forget(host.id, transport.id)
            } else if !unreachable.recently(host.id, transport.id) {
                // A transport that just failed isn't tried for every channel (a page opens many):
                // each try costs a ticket and the wait on its addresses.
                ready.append(transport)
            }
        }
        guard !ready.isEmpty else {
            if let reason { failures.set(host.id, reason) }
            return .failed
        }
        let race = Race(count: ready.count)
        for (index, transport) in ready.enumerated() {
            Thread.detachNewThread {
                var pass: Data?
                if transport.needsTicket {
                    // None: the host is offline or the server slow, which says nothing of this transport.
                    guard let given = ticket() else { return race.finish(index, .failed) }
                    pass = given
                }
                guard let line = transport.dial(host, timeout: timeout) else {
                    unreachable.note(host.id, transport.id)
                    return race.finish(index, .failed)
                }
                guard race.start(index, line) else {
                    line.close()
                    return line.dispose()
                }
                // The host gives a Tailscale source 10 seconds to say all of this.
                let opened = admit(line, hostKey: hostKey, identity: identity, board: board, ticket: pass, kind: kind, timeout: min(timeout, 10))
                if opened.channel == nil { line.dispose() }
                // A loser the winner closed failed through no fault of its transport.
                if opened == .failed, !race.isWon { unreachable.note(host.id, transport.id) }
                race.finish(index, opened)
            }
        }
        let (opened, winner) = race.wait()
        if let winner {
            failures.set(host.id, nil)
            took?(ready[winner].id)
        } else {
            failures.set(host.id, ready[0].unreachable)
        }
        return opened
    }

    /// Why the last try to reach `host` found nothing, as its row says it; nil after one that did.
    public static func failure(for host: UUID) -> String? { failures.get(host) }

    /// The device's network path changed: every transport that just failed is worth a try again.
    public static func networkChanged() { unreachable.networkChanged() }

    static let failures = Failures()

    final class Failures: @unchecked Sendable {
        private let lock = NSLock()
        private var said: [UUID: String] = [:]
        func get(_ host: UUID) -> String? { lock.withLock { said[host] } }
        func set(_ host: UUID, _ reason: String?) { lock.withLock { said[host] = reason } }
    }

    /// The attempts of one `open`: the first answer wins and closes the lines still trying.
    final class Race: @unchecked Sendable {
        private let lock = NSLock()
        private let done = DispatchSemaphore(value: 0)
        private var left: Int
        private var lines: [Int: Line] = [:]
        private var won: (opened: Opened, index: Int?) = (.failed, nil)

        init(count: Int) { left = count }

        /// Whether some attempt has won (it set this before closing the others' lines).
        var isWon: Bool { lock.withLock { won.index != nil } }

        /// Whether attempt `index` should go on with `line`: not once another one won.
        func start(_ index: Int, _ line: Line) -> Bool {
            lock.withLock {
                guard won.index == nil else { return false }
                lines[index] = line
                return true
            }
        }

        func finish(_ index: Int, _ opened: Opened) {
            let (losers, late): ([Line], Int32?) = lock.withLock {
                lines[index] = nil
                left -= 1
                if won.index == nil, opened != .failed {
                    won = (opened, index)
                    let losers = Array(lines.values)
                    lines = [:]
                    done.signal()
                    return (losers, nil)
                }
                if left == 0, won.index == nil { done.signal() }
                // A channel that came too late is nobody's.
                return ([], opened.channel)
            }
            losers.forEach { $0.close() }
            if let late { Darwin.close(late) }
        }

        func wait() -> (Opened, Int?) {
            done.wait()
            return lock.withLock { (won.opened, won.index) }
        }
    }

    /// The handshake, the board's proof (after the ticket, where the transport needs one), and what the
    /// host makes of it: a channel carrying `kind` when it trusts the board. The line is closed
    /// unless a channel comes out of it.
    private static func admit(_ line: Line, hostKey: Data, identity: Curve25519.Signing.PublicKey, board: Board, ticket: Data?,
                              kind: Data, timeout: Double) -> Opened {
        guard let made = establish(line, identity: identity, timeout: timeout) else {
            line.close()
            return .failed
        }
        let opened = prove(line, keys: (made.sealing, made.opening), boardEphemeral: made.boardEphemeral, hostEphemeral: made.hostEphemeral,
                           hostKey: hostKey, board: board, ticket: ticket, kind: kind, timeout: timeout)
        if opened.channel == nil { line.close() }
        return opened
    }

    /// After the handshake: says the ticket (if any), the proof and `kind` back to back (no
    /// wait for the verdict in between: a host that answers "pending" drops the kind), reads the
    /// host's verdict (its sealed message number 0), and for a trusted board starts the stream.
    static func prove(_ line: Line, keys: (sealing: SymmetricKey, opening: SymmetricKey), boardEphemeral: Data, hostEphemeral: Data,
                      hostKey: Data, board: Board, ticket: Data?, kind: Data, timeout: Double) -> Opened {
        guard let proof = proof(board, boardEphemeral: boardEphemeral, hostEphemeral: hostEphemeral, hostIdentity: hostKey) else { return .failed }
        let first = (ticket.map { [$0] } ?? []) + [proof, kind]
        for (number, message) in first.enumerated() {
            guard let sealed = try? ChaChaPoly.seal(message, using: keys.sealing, nonce: nonce(UInt64(number))),
                  line.send(sealed.ciphertext + sealed.tag, timeout) else { return .failed }
        }
        guard let answer = line.receive(timeout), answer.count >= 16,
              let box = try? ChaChaPoly.SealedBox(nonce: nonce(0), ciphertext: answer.dropLast(16), tag: answer.suffix(16)),
              let text = try? ChaChaPoly.open(box, using: keys.opening), let verdict = verdict(text) else { return .failed }
        guard case .channel = verdict else { return verdict }
        guard let channel = bridge(line, keys: keys, said: UInt64(first.count), heard: 1) else { return .failed }
        return .channel(channel)
    }

    static let unreachable = Unreachable()

    /// The transports that just failed for each host, 45 seconds each, unless the device's
    /// network path changed since.
    final class Unreachable: @unchecked Sendable {
        private let lock = NSLock()
        private var since: [String: (date: Date, generation: Int)] = [:]
        private var generation = 0
        func recently(_ host: UUID, _ transport: String) -> Bool {
            lock.withLock { since["\(host) \(transport)"].map { $0.date.timeIntervalSinceNow > -45 && $0.generation == generation } ?? false }
        }
        func note(_ host: UUID, _ transport: String) { lock.withLock { since["\(host) \(transport)"] = (Date(), generation) } }
        func forget(_ host: UUID, _ transport: String) { lock.withLock { since["\(host) \(transport)"] = nil } }
        /// As if no try had failed (tests).
        func forget(_ host: UUID) { lock.withLock { since = since.filter { !$0.key.hasPrefix("\(host) ") } } }
        func networkChanged() { lock.withLock { generation += 1 } }
    }

    /// What carries a channel's messages, as a transport gives it.
    public struct Line: Sendable {
        /// One message, within so many seconds.
        let send: @Sendable (Data, Double) -> Bool
        /// The next message; nil when there is none within so many seconds (nil: however long).
        let receive: @Sendable (Double?) -> Data?
        /// Ends both directions, waking whoever waits on them. May be called more than once.
        let close: @Sendable () -> Void
        /// Once, when no thread uses the line any more.
        let dispose: @Sendable () -> Void

        public init(send: @escaping @Sendable (Data, Double) -> Bool, receive: @escaping @Sendable (Double?) -> Data?,
                    close: @escaping @Sendable () -> Void, dispose: @escaping @Sendable () -> Void) {
            (self.send, self.receive, self.close, self.dispose) = (send, receive, close, dispose)
        }
    }

    /// The handshake: the keys both ends now seal with, and the two ephemeral keys they came
    /// from. Nil when the other end isn't the host `identity` names.
    private static func establish(_ line: Line, identity: Curve25519.Signing.PublicKey, timeout: Double)
        -> (sealing: SymmetricKey, opening: SymmetricKey, boardEphemeral: Data, hostEphemeral: Data)? {
        let mine = Curve25519.KeyAgreement.PrivateKey()
        let boardKey = mine.publicKey.rawRepresentation
        guard line.send(Data(boardKey), timeout), let answer = line.receive(timeout), answer.count == 96 else { return nil }
        let theirKey = answer.prefix(32), signature = answer.suffix(64)
        let salt = boardKey + theirKey
        // Signed with what it is for (see docs/hosts.md).
        guard identity.isValidSignature(signature, for: info + salt),
              let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirKey),
              let secret = try? mine.sharedSecretFromKeyAgreement(with: theirs) else { return nil }
        let keys = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: info, outputByteCount: 64)
            .withUnsafeBytes { Data($0) }
        return (SymmetricKey(data: keys.prefix(32)), SymmetricKey(data: keys.suffix(32)), Data(boardKey), Data(theirKey))
    }

    /// Pumps the line to a socket pair and back, and gives the pair's other end. `said` and
    /// `heard` are how many messages the board and the host already sealed: the stream's
    /// chunks count on from there.
    private static func bridge(_ line: Line, keys: (sealing: SymmetricKey, opening: SymmetricKey), said: UInt64, heard: UInt64) -> Int32? {
        var pair: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return nil }
        let inner = pair[1]
        let (sealing, opening) = keys
        // Either side ending ends both: the client sees its descriptor close, as a core going away.
        let end: @Sendable () -> Void = {
            shutdown(inner, SHUT_RDWR)
            line.close()
        }
        let sendingEnded = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: chunk)
            var counter = said
            while true {
                let count = read(inner, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0, let sealed = try? ChaChaPoly.seal(buffer.prefix(count), using: sealing, nonce: nonce(counter)),
                      line.send(sealed.ciphertext + sealed.tag, 60) else { break }
                counter += 1
            }
            end()
            sendingEnded.signal()
        }
        Thread.detachNewThread {
            var counter = heard
            // No timeout: an idle core says nothing for as long as its programs do.
            while let message = line.receive(nil), message.count >= 16,
                  let box = try? ChaChaPoly.SealedBox(nonce: nonce(counter), ciphertext: message.dropLast(16), tag: message.suffix(16)),
                  let plain = try? ChaChaPoly.open(box, using: opening), writeAll(plain, to: inner) {
                counter += 1
            }
            end()
            // Closed only once the other thread let go of them: a number may be another
            // descriptor's by then, and its `shutdown` would hit that one.
            sendingEnded.wait()
            close(inner)
            line.dispose()
        }
        let both = sealing.withUnsafeBytes { Data($0) } + opening.withUnsafeBytes { Data($0) }
        channelKeys.lock.withLock { channelKeys.byChannel[pair[0]] = SymmetricKey(data: both) }
        return pair[0]
    }

    /// The bus session key of the channel `fd` is (docs/bus.md "Session"), derived from the channel's
    /// keys as the host derives it; once, for the bus that takes the channel.
    static func sessionKey(of fd: Int32) -> SymmetricKey? {
        channelKeys.lock.withLock { channelKeys.byChannel.removeValue(forKey: fd) }.map { BusSession.key(channelKey: $0) }
    }

    private final class ChannelKeys: @unchecked Sendable {
        let lock = NSLock()
        // shortcut: a channel that never carries `bus` leaves its entry until its descriptor number is reused.
        var byChannel: [Int32: SymmetricKey] = [:]
    }

    private static let channelKeys = ChannelKeys()

    // MARK: Lines

    /// A WebSocket on the account server's relay, which pairs it with one the host opens.
    static func relayed(server: URL, token: String, host: UUID) -> Line? {
        guard var components = URLComponents(url: server.appendingPathComponent("v1/hosts/\(host.uuidString)/connect"),
                                             resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let task = URLSession.shared.webSocketTask(with: request)
        task.resume()
        return Line(send: { send($0, on: task, timeout: $1) }, receive: { receive(on: task, timeout: $0) },
                    close: { task.cancel(with: .goingAway, reason: nil) }, dispose: {})
    }

    /// A pass for one connection, which the server also tells the host. Nil when the host is
    /// offline or the server is slow.
    static func ticket(server: URL, token: String, host: UUID) -> Data? {
        var request = URLRequest(url: server.appendingPathComponent("v1/hosts/\(host.uuidString)/ticket"), timeoutInterval: 2)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let done = DispatchSemaphore(value: 0)
        let ticket = Box<Data?>(nil)
        URLSession.shared.dataTask(with: request) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200, let data,
               let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let text = reply["ticket"] as? String {
                ticket.value = Data(base64Encoded: text)
            }
            done.signal()
        }.resume()
        done.wait()
        return ticket.value?.count == 32 ? ticket.value : nil
    }

    /// Connects to every one of `addresses` ("address:port") at once and gives the first that
    /// answers within `seconds`, closing the others.
    /// `numeric` false lets a name be looked up (a transport's DNS name).
    static func reach(_ addresses: [String], within seconds: Double = 1, numeric: Bool = true) -> Int32? {
        var pending: [pollfd] = []
        for address in addresses.prefix(8) {
            guard let colon = address.lastIndex(of: ":") else { continue }
            let name = address[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            // Numbers only unless asked: a lookup can take long.
            var hints = addrinfo()
            hints.ai_flags = (numeric ? AI_NUMERICHOST : 0) | AI_NUMERICSERV
            hints.ai_socktype = SOCK_STREAM
            var found: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(name, String(address[address.index(after: colon)...]), &hints, &found) == 0, let found else { continue }
            defer { freeaddrinfo(found) }
            let fd = socket(found.pointee.ai_family, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            if connect(fd, found.pointee.ai_addr, found.pointee.ai_addrlen) == 0 || errno == EINPROGRESS {
                pending.append(pollfd(fd: fd, events: Int16(POLLOUT), revents: 0))
            } else {
                close(fd)
            }
        }
        let deadline = Date().addingTimeInterval(seconds)
        var winner: Int32?
        while winner == nil, !pending.isEmpty {
            let left = Int32(deadline.timeIntervalSinceNow * 1000)
            guard left > 0 else { break }
            let ready = poll(&pending, nfds_t(pending.count), left)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { break }
            for entry in pending where entry.revents != 0 {
                var failure: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(entry.fd, SOL_SOCKET, SO_ERROR, &failure, &size)
                if winner == nil, failure == 0, entry.revents & Int16(POLLOUT) != 0 { winner = entry.fd } else { close(entry.fd) }
            }
            pending.removeAll { $0.revents != 0 }
        }
        for entry in pending { close(entry.fd) }
        guard let winner else { return nil }
        _ = fcntl(winner, F_SETFL, fcntl(winner, F_GETFL) & ~O_NONBLOCK)
        var one: Int32 = 1
        // Keystrokes travel here: nothing waits for a fuller packet. And a host that left is
        // an error to handle, not a signal.
        setsockopt(winner, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(winner, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // A path that died without a word (a network left, a relay that dropped it) closes in
        // about 35 seconds, and whoever reads it reconnects: 20 idle, then 3 probes 5 apart.
        setsockopt(winner, SOL_SOCKET, SO_KEEPALIVE, &one, socklen_t(MemoryLayout<Int32>.size))
        for (option, value) in [(TCP_KEEPALIVE, Int32(20)), (TCP_KEEPINTVL, 5), (TCP_KEEPCNT, 3)] {
            var value = value
            setsockopt(winner, IPPROTO_TCP, option, &value, socklen_t(MemoryLayout<Int32>.size))
        }
        return winner
    }

    /// A TCP connection to the host as a line: each message behind its length, 4 bytes big-endian.
    static func framed(_ fd: Int32) -> Line {
        @Sendable func patience(_ option: Int32, _ seconds: Double) {
            var time = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - seconds.rounded(.down)) * 1_000_000))
            setsockopt(fd, SOL_SOCKET, option, &time, socklen_t(MemoryLayout<timeval>.size))
        }
        // Set only when it changes: once for the handshake, once for the stream.
        let waiting = Box<Double?>(-1), sending = Box<Double>(-1)
        @Sendable func fill(_ count: Int) -> Data? {
            var data = Data(count: count)
            var filled = 0
            while filled < count {
                let got = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + filled, count - filled) }
                if got < 0 && errno == EINTR { continue }
                guard got > 0 else { return nil }
                filled += got
            }
            return data
        }
        return Line(
            send: { message, timeout in
                if sending.value != timeout {
                    sending.value = timeout
                    patience(SO_SNDTIMEO, timeout)
                }
                var frame = Data(capacity: 4 + message.count)
                withUnsafeBytes(of: UInt32(message.count).bigEndian) { frame.append(contentsOf: $0) }
                frame.append(message)
                return writeAll(frame, to: fd)
            },
            receive: { timeout in
                if waiting.value != timeout {
                    waiting.value = timeout
                    patience(SO_RCVTIMEO, timeout ?? 0)
                }
                guard let header = fill(4) else { return nil }
                let length = header.reduce(0) { $0 << 8 | Int($1) }
                return length <= chunk + 16 ? fill(length) : nil
            },
            close: { shutdown(fd, SHUT_RDWR) },
            dispose: { Darwin.close(fd) }
        )
    }

    /// The message counter as a nonce: 12 bytes, little-endian.
    static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(count: 12)
        withUnsafeBytes(of: counter.littleEndian) { bytes.replaceSubrange(0..<8, with: $0) }
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    private static func send(_ data: Data, on task: URLSessionWebSocketTask, timeout: Double) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let sent = Box(false)
        task.send(.data(data)) { error in
            sent.value = error == nil
            done.signal()
        }
        return done.wait(timeout: .now() + timeout) == .success && sent.value
    }

    private static func receive(on task: URLSessionWebSocketTask, timeout: Double?) -> Data? {
        let done = DispatchSemaphore(value: 0)
        let received = Box<Data?>(nil)
        task.receive { result in
            if case .success(.data(let data)) = result { received.value = data }
            done.signal()
        }
        if let timeout {
            guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        } else {
            done.wait()
        }
        return received.value
    }

    private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }

    private final class Box<Value>: @unchecked Sendable {
        var value: Value
        init(_ value: Value) { self.value = value }
    }
}
