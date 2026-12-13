import AgentRuntime
import Connections
import Foundation
import Orchestration

/// The Mac build tools (docs/mac-build.md): the core relays `mac_build`, `mac_sign`,
/// `mac_build_status` and `mac_build_cancel` to the board, which checks the settings, queues the
/// call and has this Mac's own core run it as a `build.*` intent.
@MainActor
final class MacBuildTools {
    /// One queue for the whole Mac, shared by the tools of every store (this Mac's and each host's).
    static let queue = MacBuildQueue()
    private static var starts: [String: CheckedContinuation<Bool, Never>] = [:]

    /// The store whose agents call (decides whether the call comes from another machine).
    private unowned let agents: AgentStore
    /// This Mac's store: its core runs the build.
    private unowned let local: AgentStore

    init(agents: AgentStore, local: AgentStore) {
        self.agents = agents
        self.local = local
    }

    func call(_ name: String, arguments: [String: Any], caller: UUID) async -> ToolResult {
        let text = { (key: String) in (arguments[key] as? String)?.trimmingCharacters(in: .whitespaces).nonEmpty }
        switch name {
        case "mac_build_status": return status(text("id"), caller: caller)
        case "mac_build_cancel":
            guard let id = text("id") else { return .error("mac_build_cancel needs `id`.") }
            guard Self.queue.isQueued(id) else { return .error("No build “\(id)” is queued or running.") }
            await cancel(id)
            return .text("Cancelled \(id).")
        case "mac_build", "mac_sign":
            let sign = name == "mac_sign"
            if let refusal = MacBuildSettings.load().refusal(sign: sign, remote: agents.host != nil) { return .error(refusal) }
            // The core names the stage (it tells the caller the result under that id); an older core doesn't.
            let id = text("id") ?? UUID().uuidString.lowercased()
            let args: IntentArgs
            let lane: MacBuildQueue.Lane
            if sign {
                guard let archive = text("archive") else { return .error("mac_sign needs `archive` (an archive id).") }
                guard let key = AppStoreConnectKey.load() else { return .error("Add an App Store Connect key in Settings.") }
                args = Self.signArguments(arguments, id: id, archive: archive, key: key, host: agents.host?.id)
                lane = .sign
            } else {
                guard let remote = text("remote"), let state = text("state") else { return .error("This core sent no source with the build.") }
                guard let scheme = text("scheme") else { return .error("mac_build needs `scheme`.") }
                args = Self.arguments(arguments, id: id, remote: remote, state: state, scheme: scheme, host: agents.host?.id)
                lane = .build(remote: remote)
            }
            return await run(id, lane: lane, args: args, intent: sign ? "build.sign" : "build.run", caller: caller)
        default:
            return .error("Unknown tool “\(name)”.")
        }
    }

    /// `build.run`'s arguments (contract B2): only the build's own fields come from the tool's
    /// arguments; `owner` is always the calling store's, `slot` the queue's.
    static func arguments(_ arguments: [String: Any], id: String, remote: String, state: String, scheme: String, host: UUID?) -> IntentArgs {
        let text = { (key: String) in (arguments[key] as? String)?.trimmingCharacters(in: .whitespaces).nonEmpty }
        let action = text("action") ?? "build"
        return IntentArgs(project: text("project"), base: text("base"), id: id, remote: remote, state: state, action: action,
                          scheme: scheme, workspace: text("workspace"), destination: text("destination") ?? "device",
                          configuration: text("configuration") ?? (action == "archive" ? "Release" : "Debug"),
                          patch: Data((arguments["patch"] as? String ?? "").utf8), owner: owner(host))
    }

    /// `build.sign`'s arguments: like `build.run`'s, `owner` is always the calling store's.
    static func signArguments(_ arguments: [String: Any], id: String, archive: String, key: AppStoreKey?, host: UUID?) -> IntentArgs {
        let method = (arguments["method"] as? String)?.trimmingCharacters(in: .whitespaces).nonEmpty ?? "app-store"
        return IntentArgs(id: id, archive: archive, method: method, owner: owner(host), appStoreKey: key)
    }

    /// Who asks for a build, as the Mac core keys its mirrors and archives by: a host's id, or `local`.
    static func owner(_ host: UUID?) -> String { host?.uuidString.lowercased() ?? "local" }

    private func run(_ id: String, lane: MacBuildQueue.Lane, args: IntentArgs, intent: String, caller: UUID) async -> ToolResult {
        // A call whose agent goes away is cancelled.
        let watcher = Task { [weak self] in
            while !Task.isCancelled, (try? await Task.sleep(for: .seconds(2))) != nil {
                guard let self, self.agents.record(caller) == nil else { continue }
                await self.cancel(id)
                return
            }
        }
        defer { watcher.cancel() }
        let started = await withCheckedContinuation { done in
            Self.starts[id] = done
            Self.resume(Self.queue.enqueue(id, lane: lane, caller: caller))
        }
        guard started else { return .error("\(id): cancelled before it started.") }
        var args = args
        args.slot = Self.queue.entry(id)?.slot
        defer { Self.resume(Self.queue.finish(id)) }
        do {
            // shortcut: progress lines land in the queue's log (mac_build_status), not on the caller's card; the relay has no progress frame yet.
            // Patience restarts with every log line: a long archive or UI test runs as long as it
            // talks; ten silent minutes end it. The host core's relay waits for this answer with
            // no clock of its own.
            let result = try await local.ask(intent, args, patience: Self.silence) { progress in
                if let line = progress.line { Self.queue.append(line, to: id) }
            }
            guard let worktree = agents.record(caller)?.worktree else { return .text(Self.answer(id, result)) }
            let agents = agents
            let fetched = await Self.fetch(result, into: worktree) { data, path in
                await agents.write(data, to: path, piece: AgentStore.attachmentPiece)
            }
            return .text(Self.answer(id, fetched))
        } catch let error as IntentError where error.code == "timeout" {
            _ = await local.intent("build.cancel", IntentArgs(id: id), patience: 30)
            return .error("\(id): no log line for \(Int(Self.silence / 60)) minutes; cancelled.")
        } catch {
            return .error("\(id): \(error.localizedDescription)")
        }
    }

    /// Seconds without a log line before a build is given up on.
    static let silence: Double = 600

    /// Copies the answer's file artifacts (the .ipa, failure screenshots) from this Mac into the
    /// caller's worktree under `.build-mac/<artifact id>`, on whatever machine it lives, and points
    /// the answer at them, so `app_store_upload` on the host finds the .ipa by its id. Folders
    /// (.xcresult, .xcarchive) stay on the Mac: mac_sign reads the archive there, and the
    /// result bundle's findings are already in the answer.
    static func fetch(_ result: IntentResult, into worktree: String, outputs: URL = DataFolder.url.appendingPathComponent("build-outputs"),
                      write: (Data, String) async -> Bool) async -> IntentResult {
        var result = result
        for (index, artifact) in (result.artifacts ?? []).enumerated() where ["ipa", "screenshot"].contains(artifact.kind) {
            let target = worktree + "/.build-mac/" + artifact.id
            guard !artifact.id.contains(".."),
                  let file = artifactFile(artifact.path, outputs: outputs),
                  let data = try? Data(contentsOf: URL(fileURLWithPath: file)),
                  await write(data, target) else { continue }
            result.artifacts?[index].path = target
        }
        return result
    }

    /// `path` with every symlink resolved, when that lies under `outputs` (resolved too); nil
    /// otherwise: the finished build could have left a link to any file of this Mac in its output.
    nonisolated static func artifactFile(_ path: String, outputs: URL) -> String? {
        let resolve = { (path: String) -> String? in
            guard let resolved = realpath(path, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        guard let file = resolve(path), let root = resolve(outputs.path), file.hasPrefix(root + "/") else { return nil }
        return file
    }

    /// Wakes the calls whose entries just started.
    private static func resume(_ started: [MacBuildQueue.Entry]) {
        for entry in started { starts.removeValue(forKey: entry.id)?.resume(returning: true) }
    }

    private func cancel(_ id: String) async {
        if Self.queue.isRunning(id) {
            _ = await local.intent("build.cancel", IntentArgs(id: id), patience: 30)
        } else {
            Self.starts.removeValue(forKey: id)?.resume(returning: false)
        }
        Self.resume(Self.queue.finish(id))
    }

    private func status(_ id: String?, caller: UUID) -> ToolResult {
        let queue = Self.queue
        guard let id = id ?? queue.ids(of: caller).first else { return .text("Nothing of yours is queued or running.") }
        if let position = queue.position(of: id) { return .text("\(id): waiting, number \(position) in the queue.") }
        guard let entry = queue.entry(id) else { return .error("No build “\(id)” is queued or running.") }
        return .text("\(id): running.\n" + Self.tail(entry.log.suffix(MacBuildQueue.logLines)))
    }

    /// Characters of log `mac_build_status` shows at most: xcodebuild's lines run to thousands each.
    static let statusCharacters = 8000

    /// The end of `lines`, joined, at most `statusCharacters` long.
    static func tail<Lines: Collection<String>>(_ lines: Lines) -> String {
        let joined = lines.joined(separator: "\n")
        return joined.count <= statusCharacters ? joined : "…" + joined.suffix(statusCharacters)
    }

    /// The core's answer as JSON, with the id the later stages take it by.
    private static func answer(_ id: String, _ result: IntentResult) -> String {
        var result = result
        if result.id == nil { result.id = id }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(result)).flatMap { String(data: $0, encoding: .utf8) } ?? id
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
