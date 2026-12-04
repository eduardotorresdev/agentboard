import Darwin
import Foundation

/// One end of a core connection: reads frames as they arrive and writes them without blocking,
/// queueing what the socket can't take yet. Sends are safe from any thread.
final class CoreSocket: @unchecked Sendable {
    private let fd: Int32
    private let queue: DispatchQueue
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private let lock = NSLock()
    private var outbox: [UInt8] = []
    private var outboxStart = 0
    private var closed = false
    private var inbox: [UInt8] = []
    private var inboxStart = 0
    private let readBuffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 256 * 1024, alignment: 16)
    /// A peer that stops reading is dropped once this much is waiting for it.
    private static let outboxLimit = 64 * 1024 * 1024

    /// What the line speaks: old frames, or bus frames (docs/bus.md "Framing") from protocol 13.
    private enum Mode { case old, interactive, background }
    private var mode = Mode.old
    /// Writing side of bus mode, under `lock`.
    private let zstdOut = BusZstd()
    private var scheduler = BusScheduler()
    private var nextStream: UInt32 = 0
    /// Reading side of bus mode, on `queue`.
    private let zstdIn = BusZstd()
    private var busInbox = Data()
    private var partial: [BusLane: Data] = [:]
    private var assembler = BusStream.Assembler()
    private var sniffed = false

    /// Called on `queue` with each frame.
    var onFrame: ((FrameKind, ArraySlice<UInt8>) -> Void)?
    /// Called on `queue` once, when the connection ends for any reason.
    var onClose: (() -> Void)?

    /// A peer gone mid-write ends this process with SIGPIPE unless it is ignored; the sockets set
    /// SO_NOSIGPIPE, but the pipes and PTYs next to them can't.
    private static let ignoresSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

    init(fd: Int32, queue: DispatchQueue) {
        Self.ignoresSIGPIPE
        self.fd = fd
        self.queue = queue
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    deinit { readBuffer.deallocate() }

    func start() {
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        reader.setEventHandler { [weak self] in self?.readAvailable() }
        reader.resume()
        self.reader = reader
    }

    func send(_ kind: FrameKind, _ payload: [UInt8]) {
        send(kind, prefix: [], payload)
    }

    func send(_ kind: FrameKind, id: UUID, _ payload: UnsafeRawBufferPointer) {
        send(kind, prefix: id.bytes, payload)
    }

    func send(_ kind: FrameKind, id: UUID, _ payload: [UInt8]) {
        payload.withUnsafeBytes { send(kind, prefix: id.bytes, $0) }
    }

    func send<Message: Encodable>(_ message: Message) {
        guard let json = try? JSONEncoder().encode(message) else { return }
        send(.control, Array(json))
    }

    private func send<Payload: Collection>(_ kind: FrameKind, prefix: [UInt8], _ payload: Payload) where Payload.Element == UInt8 {
        let length = UInt32(1 + prefix.count + payload.count)
        let flush = lock.withLock { () -> Bool in
            guard !closed else { return false }
            let wasEmpty = outbox.count == outboxStart
            if mode != .old {
                busMessage(Data([kind.rawValue]) + Data(prefix) + Data(payload))
                return wasEmpty
            }
            outbox.append(contentsOf: [UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF), kind.rawValue])
            outbox.append(contentsOf: prefix)
            outbox.append(contentsOf: payload)
            return wasEmpty
        }
        if flush { queue.async { [self] in self.flush() } }
    }

    /// From now on this side writes and reads bus frames: right after a welcome with `lineKey`, or on a
    /// background line from its first byte.
    func upgrade(background: Bool) {
        lock.withLock { mode = background ? .background : .interactive }
    }

    /// A bus-level JSON message on `control` (`join`, `credit`), as it is.
    func sendLineControl(_ json: Data) {
        withOutbox { appendFrame(BusFrame(lane: .control, flags: .last, payload: json)) }
    }

    /// The interactive line's round trip, from its ping and pong: a background line holds its chunks while
    /// it is over 25 ms above its minimum, and sends what waited once it falls back.
    func noteRTT(_ seconds: Double) {
        withOutbox {
            scheduler.noteRTT(seconds)
            pump()
        }
    }

    var isClosed: Bool { lock.withLock { closed } }

    private func withOutbox(_ body: () -> Void) {
        let flush = lock.withLock { () -> Bool in
            guard !closed else { return false }
            let wasEmpty = outbox.count == outboxStart
            body()
            return wasEmpty && outbox.count > outboxStart
        }
        if flush { queue.async { [self] in self.flush() } }
    }

    /// Under `lock`. A message is its kind byte, then its payload. Interactive: on its kind's lane in frames
    /// of at most 64 KiB, the last flagged, in the order sent (no reordering across lanes: a `terminalOffset`
    /// must stay before its snapshot). Background: a stream on `bulk`, within the credit its receiver grants.
    private func busMessage(_ message: Data) {
        if mode == .background {
            nextStream &+= 1
            BusStream.chunks(stream: nextStream, lane: .bulk, data: message, chunkSize: scheduler.chunkSize).forEach { scheduler.enqueue($0) }
            return pump()
        }
        let lane: BusLane = switch FrameKind(rawValue: message[message.startIndex]) {
        case .data, .snapshot: .terminal
        case .status: .status
        default: .control
        }
        var offset = message.startIndex
        repeat {
            let end = min(offset + BusFrame.maxPayload, message.endIndex)
            appendFrame(BusFrame(lane: lane, flags: end == message.endIndex ? .last : [], payload: Data(message[offset..<end])))
            offset = end
        } while offset < message.endIndex
    }

    /// Under `lock`: writes out the chunks the credit allows.
    private func pump() {
        while let frame = scheduler.next() {
            if frame.flags.contains(.last), let id = BusStream.id(of: frame) { scheduler.close(stream: id) }
            appendFrame(frame)
        }
    }

    private func appendFrame(_ frame: BusFrame) {
        outbox.append(contentsOf: zstdOut.compress(frame).encoded())
    }

    func close() {
        queue.async { [self] in shutDown() }
    }

    /// Stops reading and writing frames and gives the connection itself (a duplicate, blocking),
    /// for a conversation that doesn't fit frames: a core handing itself over. Must be called on
    /// `queue`; unsent frames are dropped.
    func detach() -> Int32? {
        let copy = dup(fd)
        guard copy >= 0 else { return nil }
        _ = fcntl(copy, F_SETFL, fcntl(copy, F_GETFL) & ~O_NONBLOCK)
        shutDown()
        return copy
    }

    // MARK: On `queue`

    private func flush() {
        let overflow = lock.withLock { () -> Bool? in
            guard !closed else { return nil }
            while outboxStart < outbox.count {
                let written = outbox.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + outboxStart, $0.count - outboxStart) }
                if written > 0 {
                    outboxStart += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else if written < 0 && errno == EAGAIN {
                    break
                } else {
                    return true
                }
            }
            if outboxStart == outbox.count {
                outbox.removeAll(keepingCapacity: outbox.count < 1024 * 1024)
                outboxStart = 0
                return false
            }
            if outboxStart > 1024 * 1024 {
                outbox.removeFirst(outboxStart)
                outboxStart = 0
            }
            return outbox.count - outboxStart > Self.outboxLimit
        }
        guard let overflow else { return }
        if overflow { return shutDown() }
        let pending = lock.withLock { outbox.count > outboxStart }
        if pending, writer == nil {
            let writer = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            writer.setEventHandler { [weak self] in self?.flush() }
            writer.resume()
            self.writer = writer
        } else if !pending {
            writer?.cancel()
            writer = nil
        }
    }

    private func readAvailable() {
        while true {
            let count = read(fd, readBuffer.baseAddress, readBuffer.count)
            if count > 0 {
                inbox.append(contentsOf: UnsafeRawBufferPointer(rebasing: readBuffer[0..<count]))
                if count < readBuffer.count { break }
            } else if count < 0 && (errno == EAGAIN || errno == EINTR) {
                break
            } else {
                parseFrames()
                return shutDown()
            }
        }
        parseFrames()
    }

    private func parseFrames() {
        // An old frame starts with its length's high byte, 0; a background line with a `control` frame, its `join`.
        if !sniffed, inboxStart < inbox.count {
            sniffed = true
            if inbox[inboxStart] == BusLane.control.rawValue, lock.withLock({ mode == .old }) { upgrade(background: true) }
        }
        if lock.withLock({ mode != .old }) { return parseBus() }
        while inbox.count - inboxStart >= 5 {
            let length = Int(inbox[inboxStart]) << 24 | Int(inbox[inboxStart + 1]) << 16 | Int(inbox[inboxStart + 2]) << 8 | Int(inbox[inboxStart + 3])
            guard length >= 1, length <= CoreProtocol.maximumFrame else { return shutDown() }
            guard inbox.count - inboxStart >= 4 + length else { break }
            let kind = FrameKind(rawValue: inbox[inboxStart + 4])
            let payload = inbox[(inboxStart + 5)..<(inboxStart + 4 + length)]
            inboxStart += 4 + length
            if let kind { onFrame?(kind, payload) }
            if closed { return }
            // The welcome that switched the line: what follows it is bus frames.
            if lock.withLock({ mode != .old }) { return parseBus() }
        }
        if inboxStart == inbox.count {
            inbox.removeAll(keepingCapacity: inbox.count < 1024 * 1024)
            inboxStart = 0
        } else if inboxStart > 1024 * 1024 {
            inbox.removeFirst(inboxStart)
            inboxStart = 0
        }
    }

    private func parseBus() {
        if inboxStart < inbox.count { busInbox.append(contentsOf: inbox[inboxStart...]) }
        inbox.removeAll()
        inboxStart = 0
        let background = lock.withLock { mode == .background }
        do {
            while let raw = try BusFrame.next(in: &busInbox) {
                let frame = try zstdIn.decompress(raw)
                if !frame.lane.isInteractive {
                    guard let id = BusStream.id(of: frame) else { continue }
                    // shortcut: a stream's size is not capped while it arrives; the peer is the authenticated core or board.
                    if let (_, message) = assembler.receive(frame) {
                        deliver(message)
                    } else if !frame.flags.contains(.last) {
                        sendLineControl(BusStream.creditMessage(stream: id, bytes: frame.payload.count - BusStream.headerSize))
                    }
                } else if background, frame.lane == .control {
                    // Bus-level JSON: credit for this side's streams, or the `join` that opens the line.
                    if let object = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                       let credit = object["credit"] as? [String: Any], let stream = credit["stream"] as? Int, let bytes = credit["bytes"] as? Int {
                        withOutbox {
                            scheduler.grant(stream: UInt32(truncatingIfNeeded: stream), bytes: bytes)
                            scheduler.noteGranted(bytes, at: Double(DispatchTime.now().uptimeNanoseconds) / 1e9)
                            pump()
                        }
                    } else {
                        onFrame?(.control, Array(frame.payload)[...])
                    }
                } else {
                    partial[frame.lane, default: Data()].append(frame.payload)
                    guard partial[frame.lane]!.count <= CoreProtocol.maximumFrame else { return shutDown() }
                    if frame.flags.contains(.last) { deliver(partial.removeValue(forKey: frame.lane)!) }
                }
                if closed { return }
            }
        } catch {
            shutDown()
        }
    }

    private func deliver(_ message: Data) {
        guard let first = message.first, let kind = FrameKind(rawValue: first) else { return }
        onFrame?(kind, Array(message.dropFirst())[...])
    }

    private func shutDown() {
        let wasOpen = lock.withLock { () -> Bool in
            defer { closed = true }
            outbox.removeAll()
            outboxStart = 0
            return !closed
        }
        guard wasOpen else { return }
        // Closed only once both sources let go of it: cancelling is not immediate, and a
        // descriptor closed under a source still registered brings libdispatch down
        // (`_dispatch_bug_kevent_vanished`), whatever made the connection end.
        let released = DispatchGroup(), fd = fd
        for source in [reader as DispatchSourceProtocol?, writer].compactMap({ $0 }) {
            released.enter()
            source.setCancelHandler { released.leave() }
            source.cancel()
        }
        reader = nil
        writer = nil
        released.notify(queue: queue) { Darwin.close(fd) }
        let onClose = onClose
        self.onClose = nil
        onFrame = nil
        onClose?()
    }
}

// MARK: Unix sockets

enum UnixSocket {
    struct Failure: Error, CustomStringConvertible {
        let call: String
        let code: Int32
        var description: String { "\(call): \(String(cString: strerror(code)))" }
    }

    /// A socket connected to `path`.
    static func connect(to path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure(call: "socket", code: errno) }
        var address = try self.address(path)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(fd)
            throw Failure(call: "connect", code: code)
        }
        return fd
    }

    /// A socket listening at `path`, readable by this user only. Replaces a stale socket file.
    static func listen(at path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure(call: "socket", code: errno) }
        var address = try self.address(path)
        unlink(path)
        let previous = umask(0o077)
        defer { umask(previous) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 64) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw Failure(call: "bind", code: code)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }

    private static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { throw Failure(call: "socket path", code: ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }
}
