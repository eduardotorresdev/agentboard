import Foundation

/// What the core pushes about worktrees (docs/bus.md, "Pushed events"): the projects boards
/// listed are watched once a second by the modification times of what git touches, and git
/// runs only for one that moved.
// shortcut: a file edited but not staged moves no stamp, so `changed` catches up within 10 s
// (every 10th look runs git anyway); watch the worktree's files (FSEvents) if that lag matters.
final class Watching: @unchecked Sendable {
    /// What finds each watched project, by `key`.
    var projects: [String: IntentArgs] = [:]
    var lists: [String: [IntentWorktree]] = [:]
    var statuses: [String: IntentResult] = [:]
    var stamps: [String: [Date?]] = [:]
    var timer: Timer?
    var busy = false
    var ticks = 0

    static func key(_ args: IntentArgs) -> String { (args.project ?? "") + "\n" + (args.origin ?? "") }

    /// An event the core sent on its own (after `worktree.create`, `git.pull`): not sent again.
    func heard(_ event: BoardEvent, args: IntentArgs) {
        switch event {
        case .worktrees(_, let listed): lists[Self.key(args)] = listed
        case .git(let worktree, let status): statuses[worktree] = status
        default: break
        }
    }

    /// The modification times that move when git changes `folder`'s worktrees or branch.
    static func stamp(repository folder: String) -> [Date?] {
        ["/.git/worktrees", "/worktrees", "/.git/HEAD", "/HEAD"].map { modified(folder + $0) }
    }

    /// The same for a worktree's branch, index and upstream.
    static func stamp(worktree: String) -> [Date?] {
        let dotGit = worktree + "/.git"
        var gitDir = dotGit
        if let text = try? String(contentsOfFile: dotGit, encoding: .utf8), text.hasPrefix("gitdir:") {
            let path = text.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
            gitDir = path.hasPrefix("/") ? path : worktree + "/" + path
        }
        let common = (try? String(contentsOfFile: gitDir + "/commondir", encoding: .utf8))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .map { $0.hasPrefix("/") ? $0 : gitDir + "/" + $0 } ?? gitDir
        return [gitDir + "/HEAD", gitDir + "/index", gitDir + "/logs/HEAD", common + "/packed-refs", common + "/FETCH_HEAD",
                common + "/refs/heads", common + "/refs/remotes"].map(modified)
    }

    private static func modified(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }
}

extension Orchestrator {
    /// A board listed the project `args` finds: from now on its changes are pushed.
    func watch(_ args: IntentArgs, listed: [IntentWorktree]?) {
        let key = Watching.key(args)
        watching.projects[key] = args
        if let listed { watching.lists[key] = listed }
        guard watching.timer == nil else { return }
        watching.timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.lookAtWorktrees() }
        }
    }

    private func lookAtWorktrees() {
        let watching = watching
        guard !watching.busy, !boards.isEmpty else { return }
        watching.busy = true
        watching.ticks += 1
        let home = home, dataFolder = dataFolder, everything = watching.ticks % 10 == 0
        Task {
            let events = await Task.detached { () -> [BoardEvent] in
                var events: [BoardEvent] = []
                for (key, args) in watching.projects {
                    guard let repository = try? Intents.repository(args, home: home, making: false) else { continue }
                    let stamp = Watching.stamp(repository: repository)
                    if watching.stamps[repository] != stamp {
                        watching.stamps[repository] = stamp
                        if let listed = try? Intents.perform("worktree.list", args, home: home, dataFolder: dataFolder).worktrees,
                           listed != watching.lists[key], let project = args.project {
                            watching.lists[key] = listed
                            events.append(.worktrees(project: project, worktrees: listed))
                        }
                    }
                    for worktree in watching.lists[key] ?? [] {
                        let stamp = Watching.stamp(worktree: worktree.path)
                        guard everything || watching.stamps[worktree.path] != stamp else { continue }
                        watching.stamps[worktree.path] = stamp
                        let status = Intents.status(of: worktree.path)
                        guard status != watching.statuses[worktree.path] else { continue }
                        // The first look only learns where it starts.
                        if watching.statuses[worktree.path] != nil { events.append(.git(worktree: worktree.path, status: status)) }
                        watching.statuses[worktree.path] = status
                    }
                }
                return events
            }.value
            watching.busy = false
            events.forEach { broadcast($0) }
        }
    }
}
