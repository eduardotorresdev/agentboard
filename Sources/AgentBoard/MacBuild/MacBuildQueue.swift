import Foundation

/// What this Mac lets other machines do with its Xcode (Settings → Mac build), in `AppDefaults`.
struct MacBuildSettings: Equatable {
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

    static func load(_ defaults: UserDefaults = AppDefaults.shared) -> MacBuildSettings {
        MacBuildSettings(acceptRemote: defaults.bool(forKey: acceptKey), perRepository: defaults.bool(forKey: perRepositoryKey),
                         parallel: max(1, defaults.integer(forKey: parallelKey)), allowSigning: defaults.bool(forKey: signingKey))
    }

    /// Builds at once on the whole machine and per repository.
    var machineLimit: Int { perRepository ? Self.machineCap : min(max(parallel, 1), Self.machineCap) }
    var repositoryLimit: Int { perRepository ? min(max(parallel, 1), Self.repositoryCap) : Self.machineCap }

    /// The refusal for a call, or nil when it may queue. `remote`: the call comes from another host.
    func refusal(sign: Bool, remote: Bool) -> String? {
        if remote, !acceptRemote { return "Builds from other machines are off on this Mac." }
        if sign, !allowSigning { return "Signing is off on this Mac." }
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
