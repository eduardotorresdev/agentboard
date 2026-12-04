import Foundation
import Orchestration

/// Intents (docs/bus.md): the store asks its core, this Mac's or a host's, to do the work where
/// the files are, and the core answers once.
extension AgentStore {
    /// Whether the store's core takes intents; an older one gets today's requests (`run`).
    var speaksIntents: Bool { (core?.version ?? 0) >= 11 }

    /// Asks the core to do `intent` and waits for its answer, giving a core that is still
    /// connecting a few seconds; throws the core's words, or that it can't be reached or took
    /// longer than `patience` seconds without an answer or a step heard by `progress`.
    func ask(_ intent: String, _ args: IntentArgs, patience: Double = 120,
             progress: @escaping @MainActor (IntentProgress) -> Void = { _ in }) async throws -> IntentResult {
        let deadline = Date().addingTimeInterval(8)
        while core == nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        guard core != nil else { throw IntentError(code: "unreachable", message: unreachable) }
        let id = UUID()
        intentWaits[id] = (progress, patience, nil)
        wait(for: id)
        defer { intentWaits.removeValue(forKey: id)?.timeout?.cancel() }
        let result = await withCheckedContinuation { done in
            pendingIntents[id] = done
            askedIntents[id] = .intent(id: id, intent: intent, args: args)
            send(.intent(id: id, intent: intent, args: args))
        }
        return try result.get()
    }

    /// `ask`, as a result; nil when the core predates intents, so the caller does it the old way.
    func intent(_ intent: String, _ args: IntentArgs, patience: Double = 120) async -> Result<IntentResult, IntentError>? {
        guard speaksIntents else { return nil }
        do { return .success(try await ask(intent, args, patience: patience)) } catch let error as IntentError { return .failure(error) } catch {
            return .failure(IntentError(code: "failed", message: error.localizedDescription))
        }
    }

    private var unreachable: String {
        host.map { L("Couldn't reach \($0.name). It may be offline.") } ?? L("Couldn't reach the process that runs the agents.")
    }

    /// (Re)starts the patience of the intent `id`.
    func wait(for id: UUID) {
        guard let patience = intentWaits[id]?.patience else { return }
        intentWaits[id]?.timeout?.cancel()
        intentWaits[id]?.timeout = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(patience))) != nil else { return }
            self?.settle(id, .failure(IntentError(code: "timeout", message: L("No answer in time. Try again."))))
        }
    }

    /// Answers the intent `id` waits for, once.
    func settle(_ id: UUID, _ result: Result<IntentResult, IntentError>) {
        askedIntents[id] = nil
        pendingIntents.removeValue(forKey: id)?.resume(returning: result)
    }

    /// The line resumed: intents asked on the lost one may never have arrived, so they go
    /// again; the core answers each id once.
    func resendIntents() {
        askedIntents.values.forEach(send)
    }

    /// The core went away: nothing it was asked will be answered.
    func dropIntents() {
        for id in Array(pendingIntents.keys) { settle(id, .failure(IntentError(code: "unreachable", message: unreachable))) }
    }
}
