import CryptoKit
import Darwin
import Foundation

/// What the core does beyond running sessions: the board's cards, the lines between them and
/// the agents' tools (see `Orchestrator`). Called on the server's queue, which must then be the
/// main queue.
public protocol CoreService: AnyObject {
    /// A board said hello; the answer is the state it gets with its welcome.
    @MainActor func boardConnected(_ board: CoreBoard) -> Data?
    @MainActor func received(_ payload: Data, from board: CoreBoard)
    @MainActor func boardDisconnected(_ board: CoreBoard)
    /// A newer core is taking over: finish what can't be handed over half done. The sessions
    /// and boards are served meanwhile.
    @MainActor func prepareHandOff() async
    /// What the newer core needs to carry on, given to it as `Inheritance.service`, with
    /// descriptors of its own (duplicates; the receiver gets them as `serviceDescriptors`).
    @MainActor func handOffState() -> (state: Data?, descriptors: [Int32])
    /// Everything was handed to a newer core: stop serving, without ending any program.
    @MainActor func handedOff()
    /// The newer core didn't take it: carry on as before `prepareHandOff`.
    @MainActor func handOffFailed()
    /// Session `id`'s program sent desktop notifications (OSC 9 or 777).
    @MainActor func sessionNotified(_ id: UUID, _ notifications: [String])
    /// What a board typed into session `id`: returns what to pass to it now (all of it by default).
    @MainActor func input(_ bytes: [UInt8], to id: UUID) -> [UInt8]
}

extension CoreService {
    @MainActor public func prepareHandOff() async {}
    @MainActor public func handOffState() -> (state: Data?, descriptors: [Int32]) { (nil, []) }
    @MainActor public func handedOff() {}
    @MainActor public func handOffFailed() {}
    @MainActor public func sessionNotified(_ id: UUID, _ notifications: [String]) {}
    @MainActor public func input(_ bytes: [UInt8], to id: UUID) -> [UInt8] { bytes }
}

/// The core: owns the agents' sessions and serves them to boards over a Unix socket. Programs
/// keep running while no board is connected; a board that connects later attaches to them.
public final class CoreServer: @unchecked Sendable {
    private let path: String
    private let queue: DispatchQueue
    private var listener: DispatchSourceRead?
    private var listenerFD: Int32 = -1
    private var handingOff = false
    private var sessions: [UUID: Hosted] = [:]
    /// Sessions being closed, kept until their program has exited.
    private var closing: [UUID: Hosted] = [:]
    private var clients: [ObjectIdentifier: CoreBoard] = [:]
    private var boardsAccepted = 0
    /// Logs each session a board attaches to as well (`AGENTBOARD_CORE_VERBOSE=1`).
    private let verbose = ProcessInfo.processInfo.environment["AGENTBOARD_CORE_VERBOSE"] == "1"
    private var idleChecks = 0
    private var hostSampler = HostSampler()
    private var sendsHostStats = false
    /// The answers to the last `run`s, for a board that resends one after resuming.
    private var answered = Answers<CoreEvent>()
    /// How long a board on protocol 12 that went away is kept, events and all, for it to resume.
    public var resumeWindow = Journal.age
    /// How long the core lingers with no board connected and no program running.
    private let idleTimeout: Double

    /// Called on the server's queue when the core should exit: asked to, or idle for too long.
    public var onExit: (() -> Void)?
    /// Called on the server's queue once a newer core took everything over: exit without
    /// removing the socket, which is the new core's now.
    public var onHandedOff: (() -> Void)?
    /// Called with what's worth a line in the core's log.
    public var onLog: ((String) -> Void)?
    /// Every session's status change, on the server's queue (the service's view of it).
    public var onSessionStatus: ((UUID, SessionStatus) -> Void)?
    /// The protocol versions this core speaks (another build's, in tests).
    public var versions = CoreProtocol.versions
    /// Sent in protocol 13 welcomes: a background line proves it belongs to a board with a key derived from it.
    private let lineKey = SymmetricKey(size: .bits256)
    private func welcomeLineKey(_ agreed: Int) -> String? {
        agreed >= 13 ? lineKey.withUnsafeBytes { Data($0) }.base64EncodedString() : nil
    }
    /// The lock file that makes this the only core on the socket, handed to a newer core with
    /// the rest. None, and no handing over.
    public var lock: Int32 = -1
    /// Set before `start`. Its frames are handled in order with the sessions' requests, so the
    /// server then runs on the main queue (`queue: .main`).
    public weak var service: CoreService?

    public init(socketPath: String = CoreProtocol.socketPath, idleTimeout: Double = 60,
                queue: DispatchQueue = DispatchQueue(label: "agentboard.core", qos: .userInitiated)) {
        path = socketPath
        self.idleTimeout = idleTimeout
        self.queue = queue
    }

    /// Serves on the socket, or on `fd` when it was inherited already listening.
    public func start(listening fd: Int32? = nil) throws {
        let fd = try fd ?? UnixSocket.listen(at: path)
        listenerFD = fd
        let listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        listener.setEventHandler { [weak self] in self?.acceptAll(fd) }
        listener.setCancelHandler { close(fd) }
        listener.resume()
        self.listener = listener
        scheduleIdleCheck()
        scheduleLiveness()
    }

    public func stop() {
        onQueue {
            listener?.cancel()
            listener = nil
            clients.values.forEach { $0.socket?.close() }
            clients.removeAll()
        }
    }

    private func onQueue(_ body: () -> Void) {
        if queue === DispatchQueue.main, Thread.isMainThread { body() } else { queue.sync(execute: body) }
    }

    /// Carries on the sessions an older core handed over. Call before `start`.
    public func adopt(_ sessions: [(id: UUID, handoff: AgentSession.Handoff)]) {
        onQueue {
            for (id, handoff) in sessions { self.sessions[id] = hosted(id, AgentSession(adopting: handoff)) }
        }
    }

    /// Wraps a session for serving; its notifications go to the service, on `queue`.
    private func hosted(_ id: UUID, _ session: AgentSession) -> Hosted {
        session.onNotify = { [weak self] notifications in
            guard let self else { return }
            queue.async {
                guard let service = self.service else { return }
                MainActor.assumeIsolated { service.sessionNotified(id, notifications) }
            }
        }
        let hosted = Hosted(id: id, session: session)
        // Subscribed boards hear every status, not only those mirroring the session: a board
        // lists the states of cards it hasn't opened (its sidebar).
        hosted.onStatusForOthers = { [weak self, weak hosted] status in
            self?.queue.async {
                guard let self, let hosted else { return }
                self.onSessionStatus?(id, status)
                let event = CoreEvent.status(id: id, status: status)
                for client in self.clients.values where client.hearsAllStatuses && !hosted.has(client) { client.send(event) }
            }
        }
        return hosted
    }

    // MARK: For the service (on `queue`)

    public var boards: [CoreBoard] { Array(clients.values) }

    public func session(_ id: UUID) -> AgentSession? { sessions[id]?.session }

    /// Session `id`, created at `cols`×`rows` when the core doesn't have it. `board`, when
    /// given, is attached to it (status, then snapshot, then output) unless it already is.
    @discardableResult
    public func openSession(_ id: UUID, cols: Int, rows: Int, for board: CoreBoard?) -> AgentSession {
        if let hosted = sessions[id] {
            if let board, !hosted.has(board) { attach(board, to: hosted) }
            return hosted.session
        }
        let hosted = self.hosted(id, AgentSession(cols: cols, rows: rows))
        sessions[id] = hosted
        if let board { attach(board, to: hosted) }
        return hosted.session
    }

    /// Ends the program of session `id` (`grace` as in `AgentSession.terminate`, or SIGHUP
    /// when nil) and forgets the session.
    public func closeSession(_ id: UUID, grace: Double?) {
        guard let hosted = sessions.removeValue(forKey: id) else { return }
        hosted.removeAll()
        guard hosted.session.processID != nil else { return }
        closing[id] = hosted
        let forget: () -> Void = { [weak self] in
            guard let self else { return }
            self.queue.async { self.closing[id] = nil }
        }
        if let grace {
            hosted.session.terminate(grace: grace, then: forget)
        } else {
            hosted.onEnded = forget
            hosted.session.stop()
        }
    }

    // MARK: On `queue`

    private func acceptAll(_ fd: Int32) {
        while true {
            let connection = accept(fd, nil, nil)
            guard connection >= 0 else { return }
            boardsAccepted += 1
            let socket = CoreSocket(fd: connection, queue: queue)
            let client = CoreBoard(socket: socket, number: boardsAccepted)
            clients[ObjectIdentifier(client)] = client
            bind(socket, to: client)
            socket.start()
        }
    }

    /// Hands `socket`'s frames to `client`, and its end to `closed`.
    private func bind(_ socket: CoreSocket, to client: CoreBoard) {
        socket.onFrame = { [weak self, weak client] kind, payload in
            guard let self, let client else { return }
            self.received(kind, payload, from: client)
        }
        socket.onClose = { [weak self, weak client, weak socket] in
            guard let self, let client, let socket else { return }
            self.closed(socket, of: client)
        }
    }

    /// A board's connection ended. One on protocol 12 is kept away for `resumeWindow`, still
    /// hearing everything into its journal, so it can resume; any other is gone.
    private func closed(_ socket: CoreSocket, of client: CoreBoard) {
        let key = ObjectIdentifier(client)
        guard clients[key] === client, let away = client.detach(socket) else { return }
        guard away else { return disconnected(key) }
        let generation = client.generation
        queue.asyncAfter(deadline: .now() + resumeWindow) { [weak self, weak client] in
            guard let self, let client, client.socket == nil, client.generation == generation else { return }
            self.disconnected(key)
        }
    }

    private func disconnected(_ key: ObjectIdentifier) {
        guard let client = clients.removeValue(forKey: key) else { return }
        if client.version != nil { onLog?("board \(client.number) went away") }
        for hosted in sessions.values { hosted.remove(client) }
        if let service { MainActor.assumeIsolated { service.boardDisconnected(client) } }
    }

    private func received(_ kind: FrameKind, _ payload: ArraySlice<UInt8>, from client: CoreBoard) {
        client.heard(MonotonicClock.now())
        switch kind {
        case .control:
            guard let request = try? JSONDecoder().decode(CoreRequest.self, from: Data(payload)) else { return }
            handle(request, from: client)
        case .data:
            guard let id = UUID(bytes: payload) else { return }
            let bytes = Array(payload.dropFirst(16))
            let passed = service.map { service in MainActor.assumeIsolated { service.input(bytes, to: id) } } ?? bytes
            sessions[id]?.session.send(passed)
        case .service:
            guard let service else { return }
            MainActor.assumeIsolated { service.received(Data(payload), from: client) }
        case .status:
            if let ms = Liveness.ping(in: payload) {
                client.socket?.send(.status, Liveness.message("pong", ms))
            } else if let ms = Liveness.pong(in: payload) {
                client.roundTrip(MonotonicClock.now() - Double(ms) / 1000)
            }
        case .snapshot, .sequenced:
            break
        }
    }

    private func handle(_ request: CoreRequest, from client: CoreBoard) {
        switch request {
        case .hello(let version, let oldest, let answersQuestions, let resume):
            client.answersQuestions = answersQuestions
            guard let agreed = versions.agreed(with: .init(version: version, oldest: oldest ?? version)) else {
                // It hangs up on seeing the version; closing here could drop the welcome unsent.
                return client.socket?.send(CoreEvent.welcome(version: versions.version, oldest: versions.oldest, sessions: [:], service: nil)) ?? ()
            }
            if agreed >= 12, let resume, let away = clients.values.first(where: { $0 !== client && $0.session == resume.session }) {
                let welcome = CoreEvent.welcome(version: agreed, oldest: versions.oldest, sessions: sessions.mapValues(\.session.status),
                                                service: nil, session: resume.session, resumed: true, lineKey: welcomeLineKey(agreed))
                if away.version == agreed, let socket = client.socket, away.resume(on: socket, after: resume.seq, welcome: welcome) {
                    clients[ObjectIdentifier(client)] = nil
                    bind(socket, to: away)
                    away.answersQuestions = answersQuestions
                    onLog?("board \(away.number) resumed after event \(resume.seq)")
                    return
                }
                // What it missed is no longer kept: it starts over, as a new board.
                away.socket?.close()
                disconnected(ObjectIdentifier(away))
            }
            client.version = agreed
            onLog?("board \(client.number) connected, protocol \(agreed)")
            let state = service.flatMap { service in MainActor.assumeIsolated { service.boardConnected(client) } }
            let session = agreed >= 12 ? UUID() : nil
            client.welcome(CoreEvent.welcome(version: agreed, oldest: versions.oldest, sessions: sessions.mapValues(\.session.status),
                                             service: state, session: session, lineKey: welcomeLineKey(agreed)), session: session)
        case .start(let id, let spec, let cols, let rows):
            let hosted: Hosted
            if let existing = sessions[id] {
                hosted = existing
                if !hosted.has(client) { attach(client, to: hosted) }
            } else {
                hosted = self.hosted(id, AgentSession(cols: cols, rows: rows))
                sessions[id] = hosted
                hosted.add(client)
                client.resynced(id)
            }
            hosted.session.resize(cols: cols, rows: rows)
            hosted.session.start(spec)
        case .subscribeStatuses:
            client.hearsAllStatuses = true
        case .attach(let id):
            guard let hosted = sessions[id] else {
                return client.send(CoreEvent.status(id: id, status: SessionStatus(state: .stopped, processID: nil, exitCode: nil)))
            }
            attach(client, to: hosted)
        case .terminalResume(let id, let offset):
            guard let hosted = sessions[id] else {
                return client.send(CoreEvent.status(id: id, status: SessionStatus(state: .stopped, processID: nil, exitCode: nil)))
            }
            client.send(CoreEvent.status(id: id, status: hosted.session.status))
            hosted.session.withTerminal { terminal in
                if let gap = hosted.output(since: offset) {
                    client.resynced(id)
                    gap.withUnsafeBytes { client.sendOutput(id, $0) }
                } else {
                    client.sendScreen(id, offset: hosted.outputEnd, terminal.snapshot())
                    client.resynced(id)
                }
                hosted.add(client)
            }
        case .resize(let id, let cols, let rows):
            sessions[id]?.session.resize(cols: cols, rows: rows)
        case .observe(let id, let observed):
            sessions[id]?.observe(observed, by: client)
        case .terminate(let id, let grace):
            guard let hosted = sessions[id] else { return }
            // An exit already reported changes no status; send one anyway so the board's wait ends.
            hosted.session.terminate(grace: grace) { [weak hosted] in hosted?.broadcastStatus() }
        case .stop(let id):
            sessions[id]?.session.stop()
        case .annotate(let id, let text, let freshLine):
            sessions[id]?.session.annotate(text, freshLine: freshLine)
        case .close(let id, let grace):
            closeSession(id, grace: grace)
        case .shutdown:
            shutDown()
        case .takeOver:
            handOff(to: client)
        case .leave:
            client.leave()
        case .join(let session, let proof):
            let key = BusSession.key(channelKey: lineKey)
            guard let id = UUID(uuidString: session), clients.values.contains(where: { $0.session == id }),
                  BusSession.verify(proof: proof, sessionKey: key, session: session) else { return client.socket?.close() ?? () }
            // A background line: it runs programs for its board and is answered on itself, and carries
            // the board's big snapshots, paced by its interactive line's round trip.
            client.version = CoreProtocol.version
            if let socket = client.socket { clients.values.first { $0.session == id }?.addBackground(socket) }
        case .run(let call, let executable, let arguments, let directory, let input):
            switch answered.begin(call) {
            case .running: return
            case .answered(let event): return client.send(event)
            case .new: break
            }
            let answer = { [weak self, weak client] (event: CoreEvent) in
                guard let self else { return }
                self.queue.async {
                    self.answered.finish(call, event)
                    client?.send(event)
                }
            }
            #if os(macOS)
            // Off the queue: the program may take as long as it likes.
            Thread.detachNewThread {
                let process = Process()
                // A bare name is looked up in the PATH, as the protocol says.
                let named = !executable.contains("/")
                process.executableURL = URL(fileURLWithPath: named ? "/usr/bin/env" : executable)
                process.arguments = named ? [executable] + arguments : arguments
                if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
                let output = Pipe(), errors = Pipe()
                process.standardOutput = output
                process.standardError = errors
                let typed = input.map { _ in Pipe() }
                process.standardInput = typed ?? FileHandle.nullDevice
                do { try process.run() } catch {
                    return answer(CoreEvent.ran(call: call, status: -1, output: Data(), error: Data("\(error.localizedDescription)".utf8)))
                }
                if let typed, let input {
                    Thread.detachNewThread {
                        try? typed.fileHandleForWriting.write(contentsOf: input)
                        try? typed.fileHandleForWriting.close()
                    }
                }
                // Read on a thread of its own, so a program filling one pipe can't block on the other.
                var printed = Data()
                let reading = DispatchGroup()
                reading.enter()
                Thread.detachNewThread {
                    printed = output.fileHandleForReading.readDataToEndOfFile()
                    reading.leave()
                }
                let failed = errors.fileHandleForReading.readDataToEndOfFile()
                reading.wait()
                process.waitUntilExit()
                answer(CoreEvent.ran(call: call, status: process.terminationStatus, output: printed, error: failed))
            }
            #else
            answer(CoreEvent.ran(call: call, status: -1, output: Data(), error: Data("Running programs needs a Mac.".utf8)))
            #endif
        case .subscribeHost:
            // Asked by a board reaching this Mac as a host (`agentboard relay`).
            client.hearsHost = true
            client.send(CoreEvent.host(hostSampler.sample()))
            scheduleHostStats()
        }
    }

    /// Gives every session, the lock and the listening socket to the newer core on `client`
    /// (see `CoreHandoff`), then exits; carries on as before if that fails. Once the service is
    /// ready, blocks the queue throughout, so no board request falls in between.
    private func handOff(to client: CoreBoard) {
        guard lock >= 0, listener != nil, !handingOff, let connection = client.socket?.detach() else {
            onLog?("refused to hand over: lock \(lock), listening \(listener != nil), handing over already \(handingOff)")
            return client.socket?.close() ?? ()
        }
        clients[ObjectIdentifier(client)] = nil
        handingOff = true
        var accepted = CoreHandoff.accepted
        guard write(connection, &accepted, 1) == 1 else {
            handingOff = false
            close(connection)
            return
        }
        guard let service else { return transfer(on: connection) }
        Task { @MainActor in
            await service.prepareHandOff()
            self.transfer(on: connection)
        }
    }

    private func transfer(on connection: Int32) {
        defer {
            close(connection)
            handingOff = false
        }
        let listening = dup(listenerFD)
        guard listening >= 0 else { return }
        listener?.cancel()
        listener = nil
        // Being closed: the old core would have ended them anyway.
        for hosted in closing.values {
            if let pid = hosted.session.processID { kill(-pid, SIGKILL) }
        }
        let ordered = Array(sessions)
        let handoffs = ordered.map { $0.value.session.handOff() }
        let state: (state: Data?, descriptors: [Int32]) = service.map { service in MainActor.assumeIsolated { service.handOffState() } } ?? (nil, [])
        let manifest = HandoffManifest(
            processID: getpid(),
            sessions: zip(ordered, handoffs).compactMap { entry, handoff in
                handoff.map {
                    .init(id: entry.key, running: $0.master >= 0, processID: $0.processID, status: $0.status, snapshot: Data($0.snapshot),
                          input: Data($0.input))
                }
            },
            service: state.state, serviceDescriptors: state.descriptors.count)
        let masters = handoffs.compactMap { $0?.master }.filter { $0 >= 0 }
        let sent = CoreHandoff.send(manifest, fds: [lock, listening] + masters + state.descriptors, on: connection) { [weak self] in
            self?.onLog?("handing over: \($0)")
        }
        onLog?(sent ? "handed \(manifest.sessions.count) sessions over" : "the newer core didn't take the handoff; carrying on")
        if sent {
            // Duplicates: the new core has its own now, and here they'd only keep it all open.
            ([listening] + masters + state.descriptors).forEach { _ = close($0) }
            if let service { MainActor.assumeIsolated { service.handedOff() } }
            clients.values.forEach { $0.socket?.close() }
            clients.removeAll()
            onExit = nil
            onHandedOff?()
            return
        }
        // The new core didn't take it: carry on here, with what it would have had.
        if let service { MainActor.assumeIsolated { service.handOffFailed() } }
        for (entry, handoff) in zip(ordered, handoffs) {
            guard let handoff else { continue }
            let hosted = hosted(entry.key, AgentSession(adopting: handoff))
            entry.value.subscribers.forEach(hosted.add)
            sessions[entry.key] = hosted
        }
        try? start(listening: listening)
    }

    /// Sends `client` the session's status and then its screen, and from then on its output.
    /// The snapshot is taken with the terminal locked and the client subscribed in the same
    /// step, so no output falls between them or arrives twice.
    private func attach(_ client: CoreBoard, to hosted: Hosted) {
        if verbose { onLog?("board \(client.number) attached to \(hosted.id)") }
        client.send(CoreEvent.status(id: hosted.id, status: hosted.session.status))
        hosted.session.withTerminal { terminal in
            // Where the snapshot stands in the output, for resuming from it later.
            if client.session != nil {
                client.sendScreen(hosted.id, offset: hosted.outputEnd, terminal.snapshot())
            } else {
                client.sendSnapshot(hosted.id, terminal.snapshot())
            }
            client.resynced(hosted.id)
            hosted.add(client)
        }
    }

    /// Every second: pings boards on protocol 12 that went quiet, and hangs up on the silent ones.
    private func scheduleLiveness() {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.listener != nil else { return }
            let now = MonotonicClock.now()
            for client in self.clients.values where client.session != nil {
                switch client.tick(now) {
                // With background lines the round trip is measured every second, not only when quiet.
                case .none: if client.measuring { client.socket?.send(.status, Liveness.message("ping", Int64(now * 1000))) }
                case .ping: client.socket?.send(.status, Liveness.message("ping", Int64(now * 1000)))
                case .dead: client.socket?.close()
                }
            }
            self.scheduleLiveness()
        }
    }

    private func shutDown() {
        let running = (Array(sessions.values) + Array(closing.values)).filter { $0.session.processID != nil }
        // Held until they exit: a session released earlier would never reap its program.
        for hosted in sessions.values { closing[hosted.id] = hosted }
        sessions.removeAll()
        guard !running.isEmpty else { return exit() }
        var remaining = running.count
        for hosted in running {
            hosted.removeAll()
            hosted.session.terminate(grace: 2) { [weak self] in
                self?.queue.async {
                    remaining -= 1
                    if remaining == 0 { self?.exit() }
                }
            }
        }
        // Whatever ignores even SIGKILL's aftermath must not keep the core alive.
        queue.asyncAfter(deadline: .now() + 4) { [weak self] in self?.exit() }
    }

    private func exit() {
        guard let onExit else { return }
        self.onExit = nil
        listener?.cancel()
        listener = nil
        onExit()
    }

    /// Every 2 s, while a board connected asked for them: one timer for all of them.
    private func scheduleHostStats() {
        guard !sendsHostStats else { return }
        sendsHostStats = true
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.sendsHostStats = false
            let hearing = self.clients.values.filter(\.hearsHost)
            guard self.listener != nil, !hearing.isEmpty else { return }
            let stats = self.hostSampler.sample()
            for client in hearing { client.send(CoreEvent.host(stats)) }
            self.scheduleHostStats()
        }
    }

    /// Exits after `idleTimeout` with no board connected and nothing running. Programs that
    /// ended are then lost, which is what a relaunch without a core would do anyway.
    private func scheduleIdleCheck() {
        let interval = max(0.05, idleTimeout / 4)
        queue.asyncAfter(deadline: .now() + interval) { [weak self] in
            guard let self, self.listener != nil else { return }
            let idle = self.clients.isEmpty && self.closing.isEmpty && self.sessions.values.allSatisfy { $0.session.processID == nil }
            self.idleChecks = idle ? self.idleChecks + 1 : 0
            if self.idleChecks >= 4 { return self.exit() }
            self.scheduleIdleCheck()
        }
    }
}

/// A board connected to the core. From protocol 12 it outlives its connection for a while
/// (`CoreServer.resumeWindow`): what is sent meanwhile is kept in its journal for it to resume.
public final class CoreBoard: Hashable, @unchecked Sendable {
    private let lock = NSLock()
    private var _socket: CoreSocket?
    /// From 12: the session it names to resume, and the events kept for it.
    private var _session: UUID?
    private var journal: Journal?
    /// The sessions whose output goes to it; nil: all. Emptied while it is away, filled again as
    /// it resumes each terminal, so no output lands past a gap.
    private var synced: Set<UUID>?
    private var liveness = Liveness(now: MonotonicClock.now())
    private var _generation = 0
    /// The protocol version agreed on with it, once it said hello.
    public internal(set) var version: Int?
    /// Whether its hello said it answers agents' questions; nil from a board that predates saying it.
    public internal(set) var answersQuestions: Bool?
    /// Set by `subscribeStatuses`: it then hears every session's status. Other clients (an
    /// agent's own connection) never get events they didn't ask for.
    var hearsAllStatuses = false
    /// Set by `subscribeHost`: it then hears this machine's stats every 2 s.
    var hearsHost = false
    /// In the order the core accepted boards, for its log.
    let number: Int
    init(socket: CoreSocket, number: Int) {
        _socket = socket
        self.number = number
    }

    /// Its connection; nil while it is away.
    var socket: CoreSocket? { lock.withLock { _socket } }
    var session: UUID? { lock.withLock { _session } }
    /// Counts its connections, to tell a late close or expiry from a current one.
    var generation: Int { lock.withLock { _generation } }

    /// Sends the board a frame for its side of the service.
    public func send(_ payload: Data) { sequenced(.service, Array(payload)) }

    func send(_ event: CoreEvent) {
        guard let json = try? JSONEncoder().encode(event) else { return }
        sequenced(.control, Array(json))
    }

    /// Sends a frame, and from 12 keeps it in the journal and numbers it.
    private func sequenced(_ kind: FrameKind, _ payload: [UInt8]) {
        lock.withLock {
            guard journal != nil else { return _socket?.send(kind, payload) ?? () }
            let seq = journal!.append(kind, payload, now: MonotonicClock.now())
            _socket?.send(.sequenced, Journal.wrap(seq, kind, payload))
        }
    }

    func sendOutput(_ id: UUID, _ bytes: UnsafeRawBufferPointer) {
        lock.withLock { if synced?.contains(id) != false { _socket?.send(.data, id: id, bytes) } }
    }

    func sendSnapshot(_ id: UUID, _ bytes: [UInt8]) {
        lock.withLock { _socket?.send(.snapshot, id: id, bytes) }
    }

    func resynced(_ id: UUID) { lock.withLock { _ = synced?.insert(id) } }

    /// Its background lines (protocol 13): big snapshots go there, paced by this line's round trip.
    private var background: [CoreSocket] = []

    func addBackground(_ socket: CoreSocket) { lock.withLock { background.append(socket) } }

    private func openBackground() -> [CoreSocket] {
        lock.withLock {
            background.removeAll { $0.isClosed }
            return background
        }
    }

    var measuring: Bool { !openBackground().isEmpty }

    /// A snapshot and the output offset it was taken at (protocol 12). One over 64 KiB goes on a
    /// background line when the board has one, so it never holds up keys on this one.
    func sendScreen(_ id: UUID, offset: UInt64, _ bytes: [UInt8]) {
        if bytes.count > BusFrame.maxPayload, let line = openBackground().first {
            send(CoreEvent.terminalOffset(session: id, offset: offset, bulk: true))
            line.send(.snapshot, id: id, bytes)
        } else {
            send(CoreEvent.terminalOffset(session: id, offset: offset))
            sendSnapshot(id, bytes)
        }
    }

    /// The interactive round trip, from a pong: background lines slow while it is high.
    func roundTrip(_ seconds: Double) {
        for line in openBackground() { line.noteRTT(max(seconds, 0)) }
    }

    /// Sends its welcome, then keeps every event for `session` (protocol 12) from there on.
    func welcome(_ event: CoreEvent, session: UUID?) {
        lock.withLock {
            _socket?.send(event)
            if let _socket { Self.upgradeAfter(event, on: _socket) }
            _session = session
            if session != nil { journal = Journal() }
        }
    }

    /// A welcome with `lineKey` is the last old frame: bus frames follow, both ways.
    private static func upgradeAfter(_ welcome: CoreEvent, on socket: CoreSocket) {
        if case .welcome(_, _, _, _, _, _, .some) = welcome { socket.upgrade(background: false) }
    }

    /// The board is going for good: its connection's end is its end.
    func leave() { lock.withLock { _session = nil; journal = nil } }

    /// `socket` ended: nil when it is no longer this board's; else whether the board waits to resume.
    func detach(_ socket: CoreSocket) -> Bool? {
        lock.withLock {
            guard _socket === socket else { return nil }
            _socket = nil
            synced = []
            return _session != nil
        }
    }

    /// Takes the board's new connection, if its journal still holds every event after `seq`:
    /// sends `welcome` and those events on it, and hangs up the old one if it was still open.
    func resume(on socket: CoreSocket, after seq: UInt64, welcome: CoreEvent) -> Bool {
        lock.withLock {
            guard let missed = journal?.since(seq, now: MonotonicClock.now()) else { return false }
            let old = _socket
            _socket = socket
            _generation += 1
            synced = []
            liveness = Liveness(now: MonotonicClock.now())
            socket.send(welcome)
            Self.upgradeAfter(welcome, on: socket)
            for event in missed { socket.send(.sequenced, Journal.wrap(event.seq, event.kind, event.payload)) }
            old?.close()
            return true
        }
    }

    func heard(_ now: Double) { lock.withLock { liveness.hear(now) } }

    func tick(_ now: Double) -> Liveness.Action { lock.withLock { _socket == nil ? .none : liveness.tick(now) } }

    public static func == (a: CoreBoard, b: CoreBoard) -> Bool { a === b }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// A session on the core and the boards mirroring it. Output is fanned out from the session's
/// queue, so the subscriber list has its own lock.
private final class Hosted {
    let id: UUID
    let session: AgentSession
    private let lock = NSLock()
    private var subscribersByID: [ObjectIdentifier: CoreBoard] = [:]
    private var observers: Set<ObjectIdentifier> = []
    private var tail = OutputTail()
    /// Called once the program has ended (set by `close`).
    var onEnded: (() -> Void)?
    /// Sends a status event to the boards that don't mirror this session.
    var onStatusForOthers: ((SessionStatus) -> Void)? {
        get { lock.withLock { _onStatusForOthers } }
        set { lock.withLock { _onStatusForOthers = newValue } }
    }
    private var _onStatusForOthers: ((SessionStatus) -> Void)?

    init(id: UUID, session: AgentSession) {
        self.id = id
        self.session = session
        session.onOutput = { [weak self] bytes in self?.broadcast(bytes) }
        session.onStatus = { [weak self] status in
            guard let self else { return }
            self.send(CoreEvent.status(id: id, status: status))
            self.onStatusForOthers?(status)
            if status.processID == nil, status.state != .starting, let ended = self.lock.withLock({ self.onEnded }) {
                self.lock.withLock { self.onEnded = nil }
                ended()
            }
        }
    }

    var subscribers: [CoreBoard] { lock.withLock { Array(subscribersByID.values) } }

    func has(_ client: CoreBoard) -> Bool { lock.withLock { subscribersByID[ObjectIdentifier(client)] != nil } }

    func add(_ client: CoreBoard) { lock.withLock { subscribersByID[ObjectIdentifier(client)] = client } }

    func remove(_ client: CoreBoard) {
        let key = ObjectIdentifier(client)
        let observed = lock.withLock { () -> Bool in
            subscribersByID[key] = nil
            pending[key] = nil
            observers.remove(key)
            return !observers.isEmpty
        }
        session.isObserved = observed
    }

    func removeAll() {
        lock.withLock {
            subscribersByID.removeAll()
            pending.removeAll()
            observers.removeAll()
        }
        session.isObserved = false
    }

    /// Output is read sooner while any board shows the session.
    func observe(_ observed: Bool, by client: CoreBoard) {
        let key = ObjectIdentifier(client)
        let any = lock.withLock { () -> Bool in
            if observed { observers.insert(key) } else { observers.remove(key) }
            return !observers.isEmpty
        }
        session.isObserved = any
    }

    func broadcastStatus() { send(CoreEvent.status(id: id, status: session.status)) }

    /// Boards of protocol 12 get output in frames of this many milliseconds: fewer messages, the same feel.
    static let frame = 5
    /// Output waiting for the frame, per board of protocol 12.
    private var pending: [ObjectIdentifier: [UInt8]] = [:]
    private var flushing = false

    /// The offset past the session's last output. Read with the terminal locked, to match a snapshot.
    var outputEnd: UInt64 { lock.withLock { tail.end } }

    /// The output after `offset`, if still kept. Read with the terminal locked.
    func output(since offset: UInt64) -> [UInt8]? { lock.withLock { tail.since(offset) } }

    private func broadcast(_ bytes: UnsafeRawBufferPointer) {
        let schedule = lock.withLock { () -> Bool in
            tail.append(bytes)
            for (key, client) in subscribersByID {
                if (client.version ?? 0) >= 12 { pending[key, default: []].append(contentsOf: bytes) } else { client.sendOutput(id, bytes) }
            }
            guard !pending.isEmpty, !flushing else { return false }
            flushing = true
            return true
        }
        if schedule {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Self.frame)) { [weak self] in self?.flush() }
        }
    }

    /// Sends the output waiting; under the lock, so nothing sent after can overtake it.
    private func flush() {
        lock.withLock {
            flushing = false
            for (key, bytes) in pending {
                bytes.withUnsafeBytes { subscribersByID[key]?.sendOutput(id, $0) }
            }
            pending.removeAll()
        }
    }

    private func send(_ event: CoreEvent) {
        // A status after output (an exit) must not overtake it.
        flush()
        for client in lock.withLock({ Array(subscribersByID.values) }) { client.send(event) }
    }
}
