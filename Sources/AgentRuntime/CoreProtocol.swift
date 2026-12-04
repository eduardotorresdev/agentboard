import Foundation

// What the board and the core say to each other over the core's Unix socket.
//
// The core is a separate process that owns the agents' PTYs, so they keep running while the
// board quits, crashes or is rebuilt. The board mirrors each session's terminal: on attaching it
// gets a snapshot, then the same output the core's terminal parses, in the same order.
//
// Frames: a 4-byte big-endian length, then a kind byte, then the payload.
// - `control`: a JSON `CoreRequest` (board → core) or `CoreEvent` (core → board).
// - `data`: a 16-byte session id, then bytes: program output (core → board) or keyboard input
//   (board → core).
// - `snapshot`: a 16-byte session id, then `Terminal.snapshot()` bytes (core → board).
// - `service`: bytes for the core's service (the board's cards, lines and tools; see
//   `CoreService`), both ways. The sessions layer doesn't read them.

public enum CoreProtocol {
    /// What a build speaks: `version`, and every one back to `oldest`. A board and a core use
    /// the newest version both speak (the core picks it, in its welcome); with none in common
    /// they don't talk, and the board says what to do.
    public struct Versions: Sendable, Equatable {
        public var version: Int
        public var oldest: Int

        public init(version: Int, oldest: Int) {
            self.version = version
            self.oldest = oldest
        }

        /// The newest version both speak, if any.
        public func agreed(with other: Versions) -> Int? {
            let version = min(self.version, other.version)
            return version >= max(oldest, other.oldest) ? version : nil
        }
    }

    /// Bumped whenever a message changes. Older peers must keep working one version back, so a
    /// change only adds: optional fields, and requests or events an older peer can ignore
    /// (unknown ones are dropped). Anything else raises `oldest` past the versions it breaks.
    /// 3: `takeOver`, and both sides say the oldest version they speak.
    /// 4: the attention queue (`BoardEvent.attention`, `BoardRequest.dismissAttention`).
    /// 5: an agent's questions in its attention request, answered with `answerQuestions`.
    /// 6: the composer's `prompt`, and messages `held` behind the user's terminal line (`deliverHeld`).
    /// 7: `subscribeStatuses`, a board hearing every session's status.
    /// 8: hosts: `run` (a program on the core's machine, answered with `ran`) and `subscribeHost`.
    /// 9: decisions (`BoardEvent.decisions`, `BoardRequest.answerDecision`).
    /// 10: nothing new on the wire: the tools changed (removing board elements, decisions as one
    /// run of questions, `image_read` with the user's marks), so an older core is replaced; `deliver` may name one agent (`to`).
    /// 11: intents (`BoardRequest.intent`, answered with `answer`) and the pushed `worktrees` and `git` events (docs/bus.md).
    /// 12: list events as deltas after the first full one (`BoardDeltas`), `runners` stats at most once a second
    /// and only for the runners a board watches (`watchRunners`), terminal output in frames of a few milliseconds;
    ///     liveness and resuming (docs/bus.md step 4): `status` pings, `sequenced` events, `hello`'s `resume`, `terminalResume`.
    /// 13: lines and lanes (docs/bus.md step 3): after a welcome with `lineKey` both sides speak bus frames; a background
    ///     line opens with `join` and carries everything on `bulk`, with credit.
    ///     also content-addressed media pushed to boards that ask (`wantMedia`, `image` with preview and BlurHash, `mediaFile`); `worktrees` and `git` watched.
    public static let version = 13
    public static let oldest = 2
    public static let versions = Versions(version: version, oldest: oldest)

    /// `AGENTBOARD_CORE_SOCKET`, or `core.sock` in the data folder. A data folder too deep for
    /// a socket path (104 bytes) gets one in this user's temporary folder, named after it.
    public static var socketPath: String {
        if let path = ProcessInfo.processInfo.environment["AGENTBOARD_CORE_SOCKET"], !path.isEmpty { return path }
        let folder = DataFolder.url.path
        let path = (folder as NSString).appendingPathComponent("core.sock")
        guard path.utf8.count >= 104 else { return path }
        // FNV-1a: stable across launches, unlike `hashValue`.
        let hash = folder.utf8.reduce(UInt64(0xcbf2_9ce4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        return (NSTemporaryDirectory() as NSString).appendingPathComponent("agentboard-\(String(hash, radix: 16)).sock")
    }

    /// Frames larger than this are refused: a corrupt length must not allocate gigabytes.
    static let maximumFrame = 256 * 1024 * 1024
}

enum FrameKind: UInt8 {
    case control = 1
    case data = 2
    case snapshot = 3
    case service = 4
    /// From 12, core → board: a `control` or `service` frame with its sequence number first (see `Journal.wrap`).
    case sequenced = 5
    /// From 12, both ways: `{"ping":ms}`, answered `{"pong":ms}` (see `Liveness`).
    case status = 6
}

/// What a session is doing, as the core reports it.
public struct SessionStatus: Codable, Equatable, Sendable {
    public var state: AgentSession.State
    public var processID: Int32?
    public var exitCode: Int32?

    public init(state: AgentSession.State, processID: Int32?, exitCode: Int32?) {
        self.state = state
        self.processID = processID
        self.exitCode = exitCode
    }
}

enum CoreRequest: Codable {
    /// `oldest`: since 3; a board that doesn't say speaks only `version`. `answersQuestions`:
    /// it shows agents' questions and answers them (a Mac or phone board); nil from one that
    /// predates saying it.
    /// `resume`: since 12, a board picking up the session it had (only the events it missed come back).
    case hello(version: Int, oldest: Int?, answersQuestions: Bool? = nil, resume: CoreResume? = nil)
    /// Starts (or restarts) the program of session `id`, creating the session if needed; the
    /// sender is attached to it.
    case start(id: UUID, spec: LaunchSpec, cols: Int, rows: Int)
    /// Subscribes to a session the core already has: a status and a snapshot come back.
    case attach(id: UUID)
    case resize(id: UUID, cols: Int, rows: Int)
    /// Whether a board shows the session; the core reads output sooner while any does.
    case observe(id: UUID, observed: Bool)
    /// From a board: every session's status, of every organization, from now on, as `status`
    /// events; the sessions it attaches to get theirs anyway. Since 7.
    case subscribeStatuses
    /// SIGTERM to the program's group, SIGKILL after `grace` seconds.
    case terminate(id: UUID, grace: Double)
    /// SIGHUP, as when a terminal window closes.
    case stop(id: UUID)
    /// Writes `text` into the session's terminal as if the program printed it (on a fresh
    /// line when `freshLine`), for every board that mirrors it.
    case annotate(id: UUID, text: String, freshLine: Bool)
    /// Ends the program (`grace` as in `terminate`, or SIGHUP when nil) and forgets the session.
    case close(id: UUID, grace: Double?)
    /// Ends every program and exits.
    case shutdown
    /// From a newer core: hand it every session without ending them (see `CoreHandoff`). The
    /// connection leaves frames for the handoff.
    case takeOver
    /// From a board going for good (since 12): the core forgets it when its connection ends,
    /// instead of keeping it away to resume. Older cores ignore it.
    case leave
    /// Runs a program on the core's machine and answers with `ran`: how a board runs git on
    /// another host. An `executable` without a slash is looked up in the PATH the core launches
    /// agents with; `input` is what the program reads (nothing when nil). Since 8; an older
    /// core never answers.
    case run(call: UUID, executable: String, arguments: [String], directory: String?, input: Data?)
    /// The machine's stats from now on, as `host` events. Since 8.
    case subscribeHost
    /// `attach` for a board that has session `session`'s output up to `offset`: what came
    /// after, or `terminalOffset` and a snapshot when that is no longer kept. Since 12.
    case terminalResume(session: UUID, offset: UInt64)
    /// Since 13, a background line's first message: it joins the board whose welcome gave `session`, `proof`
    /// being `BusSession.proof` of the session id with the key derived from its `lineKey`.
    case join(session: String, proof: String)
}

enum CoreEvent: Codable {
    /// The answer to `hello`: every session the core has, running or not, and the service's
    /// state for this board.
    /// `version` is the one agreed on, or the core's own when there is none (nothing else
    /// follows then, and the board hangs up). `oldest`: since 3.
    /// `session`: since 12, what the board names to resume; `resumed`: it did, and only the
    /// events it missed follow (`service` is then nil).
    /// `lineKey`: since 13, base64 of 32 random bytes a background line's join proof derives from; bus frames follow.
    case welcome(version: Int, oldest: Int?, sessions: [UUID: SessionStatus], service: Data?, session: UUID? = nil, resumed: Bool? = nil, lineKey: String? = nil)
    case status(id: UUID, status: SessionStatus)
    /// The answer to `run`: `status` is the exit code, or -1 when the program couldn't start
    /// (`error` then says why).
    case ran(call: UUID, status: Int32, output: Data, error: Data)
    case host(HostStats)
    /// Since 12, right before a snapshot: the session's output offset it was taken at.
    /// `bulk`: the snapshot is over 64 KiB and comes on the background line instead (protocol 13);
    /// the board keeps its screen and holds the session's output until it arrives.
    case terminalOffset(session: UUID, offset: UInt64, bulk: Bool? = nil)
}

/// What the core's machine is using, as it reports it every couple of seconds.
public struct HostStats: Codable, Equatable, Sendable {
    /// Of every processor together, 0 to 1.
    public var cpu: Double
    public var memoryUsed: UInt64
    public var memoryTotal: UInt64
    /// Of the volume the home folder is on.
    public var diskUsed: UInt64
    public var diskTotal: UInt64
    /// The 1-minute load average.
    public var load: Double
    public var cores: Int

    public init(cpu: Double, memoryUsed: UInt64, memoryTotal: UInt64, diskUsed: UInt64, diskTotal: UInt64, load: Double, cores: Int) {
        self.cpu = cpu
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.diskUsed = diskUsed
        self.diskTotal = diskTotal
        self.load = load
        self.cores = cores
    }
}

extension LaunchSpec: Codable {
    enum CodingKeys: String, CodingKey { case executable, arguments, environment, directory }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(executable: try container.decode(String.self, forKey: .executable),
                  arguments: try container.decode([String].self, forKey: .arguments),
                  environment: try container.decode([String: String].self, forKey: .environment),
                  directory: try container.decode(String.self, forKey: .directory))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(executable, forKey: .executable)
        try container.encode(arguments, forKey: .arguments)
        try container.encode(environment, forKey: .environment)
        try container.encode(directory, forKey: .directory)
    }
}

extension UUID {
    var bytes: [UInt8] { withUnsafeBytes(of: uuid) { Array($0) } }

    init?(bytes: ArraySlice<UInt8>) {
        guard bytes.count >= 16 else { return nil }
        var value: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &value) { $0.copyBytes(from: bytes.prefix(16)) }
        self.init(uuid: value)
    }
}
