import AgentRuntime
import Foundation

/// What this Mac lets other machines do with its Xcode (Settings → Mac build), in a file of the
/// data folder: a build can write `UserDefaults` through the preferences daemon, and so could
/// turn on signing for itself, but its sandbox can't reach the data folder.
struct MacBuildSettings: Codable, Equatable {
    /// The keys the settings had in `AppDefaults`, read once to fill the file.
    static let acceptKey = "macBuild.acceptRemote"
    static let perRepositoryKey = "macBuild.perRepository"
    static let parallelKey = "macBuild.parallel"
    static let signingKey = "macBuild.allowSigning"
    /// However the limit is set, the machine never runs more builds than this at once.
    static let machineCap = 5
    static let repositoryCap = 3

    var acceptRemote = false
    var perRepository = false
    var parallel = 1
    var allowSigning = false

    static var file: URL { DataFolder.url.appendingPathComponent("mac-build.json") }

    /// The saved settings; with no file yet, the old `defaults`, moved into it. A file that exists
    /// but doesn't read or decode is everything off, and is left as it is.
    static func load(file: URL = file, defaults: UserDefaults = AppDefaults.shared) -> MacBuildSettings {
        if FileManager.default.fileExists(atPath: file.path) {
            return (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? MacBuildSettings()
        }
        let old = MacBuildSettings(acceptRemote: defaults.bool(forKey: acceptKey), perRepository: defaults.bool(forKey: perRepositoryKey),
                                   parallel: max(1, defaults.integer(forKey: parallelKey)), allowSigning: defaults.bool(forKey: signingKey))
        old.save(to: file)
        return old
    }

    @discardableResult
    func save(to file: URL = Self.file) -> Bool {
        guard let data = try? JSONEncoder().encode(self) else { return false }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? data.write(to: file, options: .atomic)) != nil
    }

    /// Builds at once on the whole machine and per repository.
    var machineLimit: Int { perRepository ? Self.machineCap : min(max(parallel, 1), Self.machineCap) }
    var repositoryLimit: Int { perRepository ? min(max(parallel, 1), Self.repositoryCap) : Self.machineCap }

    /// The tools an agent on another machine calls only with `acceptRemote` on (B6), besides
    /// `simulator_open` for iOS: each builds or runs that machine's code here.
    static let consentTools: Set<String> = ["mac_build", "mac_sign", "simulator_forward", "simulator_app"]

    /// B6's one refusal for every call from another machine while consent is off.
    static let noConsent = "This Mac doesn't accept code from other machines. The user turns it on in Settings → Mac build."

    /// The refusal for a call of `tool`, or nil when it may go on. `remote`: the call comes through
    /// a host's store; `ios`: it opens an iOS simulator.
    func refusal(tool: String, ios: Bool = false, remote: Bool) -> String? {
        if remote, !acceptRemote, Self.consentTools.contains(tool) || (tool == "simulator_open" && ios) { return Self.noConsent }
        if tool == "mac_sign", !allowSigning { return "Signing is off on this Mac." }
        return nil
    }
}

/// The Mac's build queue (docs/mac-build.md, "Queue"): FIFO; a build waits while its machine or
/// repository limit is full, gets the lowest free slot of its repository (one mirror worktree
/// each), and signing has a lane of its own.
final class MacBuildQueue {
    enum Lane: Equatable {
        case build(remote: String)
        case sign
    }

    struct Entry: Equatable {
        let id: String
        let lane: Lane
        let caller: UUID
        var slot: Int?
        var log: [String] = []
    }

    static let logLines = 200

    private(set) var waiting: [Entry] = []
    private(set) var running: [Entry] = []
    var settings: () -> MacBuildSettings

    init(settings: @escaping () -> MacBuildSettings = { .load() }) {
        self.settings = settings
    }

    /// Queues `id` and starts what fits; the entries started now come back.
    @discardableResult
    func enqueue(_ id: String, lane: Lane, caller: UUID) -> [Entry] {
        waiting.append(Entry(id: id, lane: lane, caller: caller))
        return admit()
    }

    /// Starts every waiting entry that fits, oldest first; the ones started come back.
    func admit() -> [Entry] {
        let settings = settings()
        var started: [Entry] = []
        var index = 0
        while index < waiting.count {
            var entry = waiting[index]
            let fits: Bool
            switch entry.lane {
            case .sign:
                fits = !running.contains { $0.lane == .sign }
            case .build:
                let builds = running.filter { $0.lane != .sign }
                let same = builds.filter { $0.lane == entry.lane }
                fits = builds.count < settings.machineLimit && same.count < settings.repositoryLimit
                if fits {
                    let taken = Set(same.compactMap(\.slot))
                    entry.slot = (0...).first { !taken.contains($0) }
                }
            }
            if fits {
                waiting.remove(at: index)
                running.append(entry)
                started.append(entry)
            } else {
                index += 1
            }
        }
        return started
    }

    /// Takes `id` out (done or cancelled) and starts what now fits.
    @discardableResult
    func finish(_ id: String) -> [Entry] {
        waiting.removeAll { $0.id == id }
        running.removeAll { $0.id == id }
        return admit()
    }

    func isRunning(_ id: String) -> Bool { running.contains { $0.id == id } }
    func isQueued(_ id: String) -> Bool { waiting.contains { $0.id == id } || isRunning(id) }

    /// 1 for the next to start; nil when not waiting.
    func position(of id: String) -> Int? { waiting.firstIndex { $0.id == id }.map { $0 + 1 } }

    func entry(_ id: String) -> Entry? { (running + waiting).first { $0.id == id } }

    /// The ids `caller` has queued or running, for cancelling when it goes away.
    func ids(of caller: UUID) -> [String] { (running + waiting).filter { $0.caller == caller }.map(\.id) }

    /// Keeps the last `logLines` lines of `id`'s output.
    func append(_ line: String, to id: String) {
        guard let index = running.firstIndex(where: { $0.id == id }) else { return }
        running[index].log.append(line)
        if running[index].log.count > Self.logLines { running[index].log.removeFirst(running[index].log.count - Self.logLines) }
    }
}
