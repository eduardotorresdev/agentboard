import Foundation

/// Intents (docs/bus.md, "Intents"): the core does git and file work where the files are and
/// answers this board alone. `BoardRequest.intent` goes out; `BoardEvent.answer` (and `progress`)
/// come back with the same id.
struct IntentFailure: LocalizedError {
    let code: String
    let message: String
    var errorDescription: String? { message }
}

extension HostLink {
    /// Asks the host's core to do `intent` with `args` (`IntentArgs`' keys: project, worktree,
    /// path, force, message...); its result's fields, or why not.
    func ask(_ intent: String, _ args: [String: Any], timeout: TimeInterval = 120) async throws -> [String: Any] {
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            IntentWaiters.waiting[id] = continuation
            send(BoardSay.json(["intent": ["id": id.uuidString, "intent": intent, "args": args]]))
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                IntentWaiters.waiting.removeValue(forKey: id)?.resume(throwing: IntentFailure(code: "timeout", message: "The host didn't answer."))
            }
        }
    }

    /// Takes an intent's answer off the service frames; false for any other frame.
    func intentAnswered(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answer = object["answer"] as? [String: Any],
              let id = (answer["id"] as? String).flatMap(UUID.init(uuidString:)) else { return false }
        guard let waiter = IntentWaiters.waiting.removeValue(forKey: id) else { return true }
        if let error = answer["error"] as? [String: Any] {
            waiter.resume(throwing: IntentFailure(code: error["code"] as? String ?? "failed", message: error["message"] as? String ?? "It didn't work."))
        } else {
            waiter.resume(returning: answer["ok"] as? [String: Any] ?? [:])
        }
        return true
    }
}

@MainActor enum IntentWaiters {
    static var waiting: [UUID: CheckedContinuation<[String: Any], Error>] = [:]
}
