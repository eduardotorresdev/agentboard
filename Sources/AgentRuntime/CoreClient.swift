import CryptoKit
import Darwin
import Foundation

/// The board's connection to the core: sends requests, and hands each session's output,
/// snapshots and status to the `AgentSession` that mirrors it.
public final class CoreClient: @unchecked Sendable {
    private var _socket: CoreSocket
    private var socket: CoreSocket { lock.withLock { _socket } }
    private let queue = DispatchQueue(label: "agentboard.core-client", qos: .userInitiated)
    private let lock = NSLock()
    private var mirrors: [UUID: Weak] = [:]
    private var _known: [UUID: SessionStatus] = [:]
    private var _welcomed = DispatchSemaphore(value: 0)
    private var welcomed: DispatchSemaphore { lock.withLock { _welcomed } }
    private var welcome: CoreProtocol.Versions?
    private var _connected = true
    private var _service: Data?
    private var serviceHandler: ((Data) -> Void)?
    /// Service frames that came before anyone listened for them.
    private var serviceBacklog: [Data] = []
    /// Programs run on the core's machine, waiting for their `ran`.
    private var runs: [UUID: CheckedContinuation<Ran?, Never>] = [:]
    private var _onHost: ((HostStats) -> Void)?
    /// From protocol 12 (docs/bus.md step 4): the session the core gave this board, the last
    /// event applied, whether the last welcome resumed it, each mirrored session's output offset,
    /// and the `run`s to send again after resuming.
    private var session: UUID?
    /// From protocol 13: the welcome's `lineKey`, which a background line's join proof derives from.
    private var lineKey: Data?
    private var lastSeq: UInt64 = 0
    private var _resumed = false
    private var offsets: [UUID: UInt64] = [:]
    private var runRequests: [UUID: CoreRequest] = [:]
    /// From 13: its background lines, paced by this line's round trip; and on a background line, the
    /// board's line it carries big snapshots for.
    private var lines: [CoreClient] = []
    private weak var parent: CoreClient?
    /// Sessions whose snapshot comes on a background line: their output, held until it arrives.
    private var awaitingSnapshot: [UUID: [Data]] = [:]
    private var liveness = Liveness(now: MonotonicClock.now())
    /// The time liveness is measured in, in seconds; tests set their own.
    var clock: @Sendable () -> Double = { MonotonicClock.now() }

    /// The client a reconnect may resume (`CoreLink`): `open` then reuses it instead of starting afresh.
    @TaskLocal public static var resuming: CoreClient?

    /// Called on the main queue if the core goes away.
    public var onDisconnect: (() -> Void)?
    private var _onStatus: ((UUID, SessionStatus) -> Void)?
    /// Called on the client's queue with every session status the core sends.
    public var onStatus: ((UUID, SessionStatus) -> Void)? {
        get { lock.withLock { _onStatus } }
        set { lock.withLock { _onStatus = newValue } }
    }

    /// Whether `session` mirrors one of this core's.
    public func mirrors(_ session: AgentSession, id: UUID) -> Bool { lock.withLock { mirrors[id]?.session === session } }

    private struct Weak { weak var session: AgentSession? }

    private init(fd: Int32) {
        _socket = CoreSocket(fd: fd, queue: queue)
        bind(_socket)
        scheduleLiveness()
    }

    private func bind(_ socket: CoreSocket) {
        socket.onFrame = { [weak self, weak socket] kind, payload in
            guard let self, self.socket === socket else { return }
            self.received(kind, payload)
        }
        socket.onClose = { [weak self, weak socket] in
            guard let self, self.socket === socket else { return }
            self.lost()
        }
    }

    /// Why `open` gave no connection.
    public enum Failure: Error, Equatable {
        /// No core answered, and none could be launched.
        case noCore
        /// The core speaks no version this build does: `core` is what it speaks.
        case incompatible(core: CoreProtocol.Versions)
    }

    /// The protocol version agreed on with the core.
    public var version: Int { lock.withLock { welcome?.version ?? 0 } }

    /// `open`, without saying why it failed.
    public static func connect(socketPath: String = CoreProtocol.socketPath, launching executable: URL? = nil,
                               environment: [String: String] = [:], timeout: Double = 3) -> CoreClient? {
        try? open(socketPath: socketPath, launching: executable, environment: environment, timeout: timeout).get()
    }

    /// Connects to the core at `socketPath`, launching `executable` (with `arguments`) first when
    /// none answers, with `environment` added to this process's. Blocks until the core said hello back (or
    /// `timeout` passed): call it off the main thread. `versions` are the protocol versions
    /// this side speaks (another build's, in tests).
    public static func open(socketPath: String = CoreProtocol.socketPath, launching executable: URL? = nil, arguments: [String] = [],
                            environment: [String: String] = [:], timeout: Double = 3,
                            versions: CoreProtocol.Versions = CoreProtocol.versions) -> Result<CoreClient, Failure> {
        let deadline = Date().addingTimeInterval(timeout)
        var fd = try? UnixSocket.connect(to: socketPath)
        if fd == nil, let executable {
            guard launch(executable, arguments: arguments, socketPath: socketPath, environment: environment) else { return .failure(.noCore) }
            while fd == nil, Date() < deadline {
                usleep(20_000)
                fd = try? UnixSocket.connect(to: socketPath)
            }
        }
        guard let fd else { return .failure(.noCore) }
        return open(on: fd, timeout: max(0.1, deadline.timeIntervalSinceNow), versions: versions)
    }

    /// Says hello over `fd`, a stream to a core however it was reached (its socket, or a
    /// channel to another host), which the client owns from here on.
    public static func open(on fd: Int32, timeout: Double = 10,
                            versions: CoreProtocol.Versions = CoreProtocol.versions) -> Result<CoreClient, Failure> {
        let deadline = Date().addingTimeInterval(timeout)
        var resume: CoreResume?
        let client: CoreClient
        if let old = resuming, let resumable = old.reopen(fd) {
            (client, resume) = (old, resumable)
        } else {
            client = CoreClient(fd: fd)
        }
        client.socket.start()
        // Every board this opens (the Mac's, the phone's) shows agents' questions and answers them.
        client.socket.send(CoreRequest.hello(version: versions.version, oldest: versions.oldest, answersQuestions: true, resume: resume))
        guard client.welcomed.wait(timeout: .now() + max(0.1, deadline.timeIntervalSinceNow)) == .success,
              let welcome = client.lock.withLock({ client.welcome }) else {
            client.socket.close()
            return .failure(.noCore)
        }
        // The core picked the version; one this side doesn't speak means there was none.
        guard (versions.oldest...versions.version).contains(welcome.version) else {
            client.socket.close()
            return .failure(.incompatible(core: welcome))
        }
        if client.resumed { client.queue.async { client.resend() } }
        return .success(client)
    }

    /// Takes `fd` as this client's new connection, if it has a session to resume; returns where it resumes from.
    private func reopen(_ fd: Int32) -> CoreResume? {
        lock.withLock {
            guard let session, !_connected else { return nil }
            _socket = CoreSocket(fd: fd, queue: queue)
            bind(_socket)
            _welcomed = DispatchSemaphore(value: 0)
            welcome = nil
            _connected = true
            liveness = Liveness(now: clock())
            return CoreResume(session: session, seq: lastSeq)
        }
    }

    /// Whether the last welcome picked up this board's session where it was: then only the
    /// events missed came after it, and the board keeps its state.
    public var resumed: Bool { lock.withLock { _resumed } }

    /// After resuming: the `run`s not answered go again (the core answers each once), and each
    /// mirrored terminal picks up from its offset.
    private func resend() {
        let (requests, terminals) = lock.withLock { (Array(runRequests.values), mirrors.keys.map { ($0, offsets[$0]) }) }
        requests.forEach(request)
        for (id, offset) in terminals { request(offset.map { .terminalResume(session: id, offset: $0) } ?? .attach(id: id)) }
    }

    /// Starts the core in its own session (setsid), so it outlives the board and isn't hit by
    /// signals sent to the board's process group (Ctrl+C in the terminal that launched it).
    private static func launch(_ executable: URL, arguments: [String], socketPath: String, environment extra: [String: String]) -> Bool {
        let folder = (socketPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        // The data folder's log for the board's own core; next to the socket for any other.
        let logFolder = extra["AGENTBOARD_HOME"] ?? (socketPath == CoreProtocol.socketPath ? DataFolder.url.path : folder)
        try? FileManager.default.createDirectory(atPath: logFolder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let log = (logFolder as NSString).appendingPathComponent("core.log")
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Nothing of the board's (PTYs, sockets) leaks into the core: only the three below.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        var environment = ProcessInfo.processInfo.environment.merging(extra) { $1 }
        environment["AGENTBOARD_CORE_SOCKET"] = socketPath
        let argv: [UnsafeMutablePointer<CChar>?] = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        guard posix_spawn(&pid, executable.path, &actions, &attributes, argv, envp) == 0 else { return false }
        // Reaped once it exits, so it doesn't linger as a zombie while this process runs.
        let child = pid
        Thread.detachNewThread { _ = waitpid(child, nil, 0) }
        return true
    }

    /// Every session's last status: those the core had when this board connected, and any it
    /// reported since.
    public var known: [UUID: SessionStatus] { lock.withLock { _known } }

    public var isConnected: Bool { lock.withLock { _connected } }

    /// The core service's state for this board, as it came with the welcome.
    public var serviceState: Data? { lock.withLock { _service } }

    /// Takes the core service's frames from now on, on the client's queue, starting with any
    /// that arrived since the welcome.
    public func onService(_ handler: @escaping (Data) -> Void) {
        let backlog = lock.withLock { () -> [Data] in
            serviceHandler = handler
            defer { serviceBacklog.removeAll() }
            return serviceBacklog
        }
        backlog.forEach(handler)
    }

    /// Sends the core service a frame.
    public func send(service payload: Data) {
        socket.send(.service, Array(payload))
    }

    /// Ends every program on the core and stops it. Returns once the request is on its way,
    /// so it can be sent while the board quits.
    public func shutdown() {
        request(.shutdown)
        queue.sync {}
    }

    /// Ends the program of a session no board mirrors and forgets it (see `AgentSession.close`).
    public func close(_ id: UUID, grace: Double?) {
        request(.close(id: id, grace: grace))
        unregister(id)
    }

    /// Leaves the core; its programs keep running.
    public func disconnect() {
        lock.withLock { session = nil }
        // So the core doesn't keep this board around to resume (protocol 12).
        if version >= 12 { request(.leave) }
        socket.close()
    }

    func register(_ session: AgentSession, id: UUID) {
        lock.withLock { mirrors[id] = Weak(session: session) }
    }

    /// Stops mirroring session `id` here; the core keeps it.
    public func unregister(_ id: UUID) {
        lock.withLock {
            mirrors[id] = nil
            _known[id] = nil
        }
    }

    /// Hears every session's status from now on (`onStatus`, `known`), not only the attached ones.
    public func subscribeToStatuses() {
        request(.subscribeStatuses)
    }

    func request(_ request: CoreRequest) {
        socket.send(request)
    }

    /// What a program run on the core's machine exited with and printed.
    public struct Ran: Sendable {
        public var status: Int32
        public var output: Data
        public var error: Data

        public init(status: Int32, output: Data = Data(), error: Data = Data()) {
            self.status = status
            self.output = output
            self.error = error
        }
    }

    /// Runs a program on the core's machine; nil when the core can't (older than protocol 8) or
    /// went away first.
    public func run(_ executable: String, _ arguments: [String], in directory: String? = nil, input: Data? = nil) async -> Ran? {
        guard version >= 8 else { return nil }
        let call = UUID()
        return await withCheckedContinuation { done in
            let run = CoreRequest.run(call: call, executable: executable, arguments: arguments, directory: directory, input: input)
            let connected = lock.withLock { () -> Bool in
                if _connected {
                    runs[call] = done
                    if session != nil { runRequests[call] = run }
                }
                return _connected
            }
            guard connected else { return done.resume(returning: nil) }
            request(run)
        }
    }

    /// Called on the client's queue with the machine's stats, once `subscribeToHost` asked for them.
    public var onHost: ((HostStats) -> Void)? {
        get { lock.withLock { _onHost } }
        set { lock.withLock { _onHost = newValue } }
    }

    public func subscribeToHost() {
        request(.subscribeHost)
    }

    func input(_ bytes: [UInt8], to id: UUID) {
        socket.send(.data, id: id, bytes)
    }

    // MARK: On `queue`

    private func mirror(_ id: UUID) -> AgentSession? { lock.withLock { mirrors[id]?.session } }

    private func received(_ kind: FrameKind, _ payload: ArraySlice<UInt8>) {
        lock.withLock { liveness.hear(clock()) }
        switch kind {
        case .sequenced:
            guard let (seq, inner, payload) = Journal.unwrap(payload) else { return }
            // Already applied: sent again on resuming.
            guard lock.withLock({ () -> Bool in
                guard seq > lastSeq else { return false }
                lastSeq = seq
                return true
            }) else { return }
            received(inner, payload)
        case .status:
            if let ms = Liveness.ping(in: payload) {
                socket.send(.status, Liveness.message("pong", ms))
            } else if let ms = Liveness.pong(in: payload) {
                let rtt = max(clock() - Double(ms) / 1000, 0)
                for line in openLines() { line.socket.noteRTT(rtt) }
            }
        case .control:
            guard let event = try? JSONDecoder().decode(CoreEvent.self, from: Data(payload)) else { return }
            switch event {
            case .welcome(let version, let oldest, let sessions, let service, let session, let resumed, let lineKey):
                // Bus frames follow this welcome, both ways; switched before anything else is read or sent.
                if lineKey != nil { socket.upgrade(background: false) }
                let failed = lock.withLock { () -> [CheckedContinuation<Ran?, Never>] in
                    welcome = CoreProtocol.Versions(version: version, oldest: oldest ?? version)
                    self.lineKey = lineKey.flatMap { Data(base64Encoded: $0) }
                    _known = sessions
                    _resumed = resumed == true
                    if _resumed { return [] }
                    _service = service
                    self.session = session
                    lastSeq = 0
                    offsets.removeAll()
                    serviceHandler = nil
                    serviceBacklog.removeAll()
                    runRequests.removeAll()
                    // Asked on a session the core no longer has: never answered.
                    defer { runs.removeAll() }
                    return Array(runs.values)
                }
                failed.forEach { $0.resume(returning: nil) }
                welcomed.signal()
            case .status(let id, let status):
                let notify = lock.withLock { () -> ((UUID, SessionStatus) -> Void)? in
                    _known[id] = status
                    return _onStatus
                }
                mirror(id)?.coreStatus(status)
                notify?(id, status)
            case .ran(let call, let status, let output, let error):
                lock.withLock { () -> CheckedContinuation<Ran?, Never>? in
                    runRequests[call] = nil
                    return runs.removeValue(forKey: call)
                }?.resume(returning: Ran(status: status, output: output, error: error))
            case .host(let stats):
                onHost?(stats)
            case .terminalOffset(let id, let offset, let bulk):
                lock.withLock {
                    offsets[id] = offset
                    // The screen stays as it was until the big snapshot comes on a background line.
                    if bulk == true { awaitingSnapshot[id] = [] }
                }
            }
        case .data:
            guard let id = UUID(bytes: payload) else { return }
            let bytes = payload.dropFirst(16)
            let held = lock.withLock { () -> Bool in
                if let offset = offsets[id] { offsets[id] = offset + UInt64(bytes.count) }
                guard awaitingSnapshot[id] != nil else { return false }
                awaitingSnapshot[id]!.append(Data(bytes))
                return true
            }
            guard !held, let session = mirror(id) else { return }
            bytes.withUnsafeBytes { session.coreReceived($0) }
        case .snapshot:
            guard let id = UUID(bytes: payload) else { return }
            if let parent = lock.withLock({ parent }) { return parent.bulkSnapshot(id, Array(payload.dropFirst(16))) }
            guard let session = mirror(id) else { return }
            session.coreSnapshot(Array(payload.dropFirst(16)))
        case .service:
            let data = Data(payload)
            let handler = lock.withLock { () -> ((Data) -> Void)? in
                if serviceHandler == nil { serviceBacklog.append(data) }
                return serviceHandler
            }
            handler?(data)
        }
    }

    /// A snapshot that came on a background line: shown, then the output held since its offset.
    private func bulkSnapshot(_ id: UUID, _ bytes: [UInt8]) {
        queue.async { [self] in
            let held = lock.withLock { awaitingSnapshot.removeValue(forKey: id) } ?? []
            guard let session = mirror(id) else { return }
            session.coreSnapshot(bytes)
            for data in held { data.withUnsafeBytes { session.coreReceived($0) } }
        }
    }

    /// A background line ended: sessions still waiting on its snapshot go on from the screen they kept.
    private func releaseHeld() {
        queue.async { [self] in
            let held = lock.withLock { () -> [UUID: [Data]] in
                defer { awaitingSnapshot.removeAll() }
                return awaitingSnapshot
            }
            for (id, chunks) in held {
                guard let session = mirror(id) else { continue }
                for data in chunks { data.withUnsafeBytes { session.coreReceived($0) } }
            }
        }
    }

    private func openLines() -> [CoreClient] {
        lock.withLock {
            lines.removeAll { line in !line.lock.withLock { line._connected } }
            return lines
        }
    }

    /// The sessions mirrored here keep what they last showed: whoever reconnects decides what
    /// becomes of them.
    private func lost() {
        lock.withLock { parent }?.releaseHeld()
        let waiting = lock.withLock { () -> [CheckedContinuation<Ran?, Never>] in
            _connected = false
            // A session to resume keeps its runs: they go again once it is back.
            if session != nil { return [] }
            defer { runs.removeAll() }
            return Array(runs.values)
        }
        waiting.forEach { $0.resume(returning: nil) }
        welcomed.signal()
        DispatchQueue.main.async { [weak self] in self?.onDisconnect?() }
    }

    /// Since 13: a second connection over `fd` (which it owns from here on) that joins this board's session
    /// and carries everything on `bulk`, within credit, so big payloads (a `run`'s output) never hold up this
    /// line. Nil when the core is older or gave no session.
    public func background(on fd: Int32) -> CoreClient? {
        let joining = lock.withLock { () -> (CoreProtocol.Versions, UUID, Data)? in
            guard let welcome, welcome.version >= 13, let session, let lineKey else { return nil }
            return (welcome, session, lineKey)
        }
        guard let (versions, session, lineKey) = joining else {
            Darwin.close(fd)
            return nil
        }
        let line = CoreClient(fd: fd)
        line.lock.withLock {
            line.welcome = versions
            line.parent = self
        }
        lock.withLock { lines.append(line) }
        line.socket.upgrade(background: true)
        line.socket.start()
        let key = BusSession.key(channelKey: SymmetricKey(data: lineKey))
        line.socket.sendLineControl(BusSession.joinMessage(sessionKey: key, session: session.uuidString))
        return line
    }

    /// Hangs up but keeps the session, to resume it on a new connection.
    public func dropLine() { socket.close() }

    /// Whether a lost connection may be resumed (the core gave a session, protocol 12).
    public var canResume: Bool { lock.withLock { session != nil } }

    /// Fails the runs a lost connection kept for resuming, once it starts afresh instead.
    public func giveUpResuming() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Ran?, Never>] in
            session = nil
            runRequests.removeAll()
            defer { runs.removeAll() }
            return Array(runs.values)
        }
        waiting.forEach { $0.resume(returning: nil) }
    }

    private func scheduleLiveness() {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.checkLiveness()
            self.scheduleLiveness()
        }
    }

    /// Pings a quiet core and hangs up on a silent one (protocol 12; `lost` follows). Every second.
    func checkLiveness() {
        let now = clock()
        let action = lock.withLock { () -> Liveness.Action in
            guard _connected, session != nil, welcome != nil else { return .none }
            return liveness.tick(now)
        }
        switch action {
        // With background lines the round trip is measured every second, not only when quiet.
        case .none: if !openLines().isEmpty { socket.send(.status, Liveness.message("ping", Int64(now * 1000))) }
        case .ping: socket.send(.status, Liveness.message("ping", Int64(now * 1000)))
        case .dead: socket.close()
        }
    }
}
