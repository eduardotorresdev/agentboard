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
            let id = UUID().uuidString.lowercased()
            let args: IntentArgs
            let lane: MacBuildQueue.Lane
            if sign {
                guard let archive = text("archive") else { return .error("mac_sign needs `archive` (an archive id).") }
                args = IntentArgs(id: id, archive: archive, method: text("method") ?? "app-store")
                lane = .sign
            } else {
                guard let remote = text("remote"), let state = text("state") else { return .error("This core sent no source with the build.") }
                guard let scheme = text("scheme") else { return .error("mac_build needs `scheme`.") }
                let action = text("action") ?? "build"
                args = IntentArgs(project: text("project"), base: text("base"), id: id, remote: remote, state: state, action: action,
                                  scheme: scheme, workspace: text("workspace"), destination: text("destination") ?? "device",
                                  configuration: text("configuration") ?? (action == "archive" ? "Release" : "Debug"),
                                  patch: Data((arguments["patch"] as? String ?? "").utf8))
                lane = .build(remote: remote)
            }
            return await run(id, lane: lane, args: args, intent: sign ? "build.sign" : "build.run", caller: caller)
        default:
            return .error("Unknown tool “\(name)”.")
        }
    }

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
            let result = try await local.ask(intent, args, patience: 600) { progress in
                if let line = progress.line { Self.queue.append(line, to: id) }
            }
            return .text(Self.answer(id, result))
        } catch {
            return .error("\(id): \(error.localizedDescription)")
        }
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
        return .text("\(id): running.\n" + entry.log.suffix(MacBuildQueue.logLines).joined(separator: "\n"))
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
