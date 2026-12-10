import AgentRuntime
import Foundation

/// An agent waiting on the developer, across every organization and worktree: one per card,
/// kept until the developer dismisses it or the agent is working again.
public struct AttentionRequest: Codable, Equatable, Identifiable, Sendable {
    public enum Reason: Codable, Equatable, Sendable {
        /// It ended its turn.
        case turnEnded
        /// It is waiting without saying on what.
        case waiting
        /// What it said.
        case said(String)
    }

    /// Whether the agent is blocked on the user (a prompt, a permission, its questions), not
    /// only done with its turn.
    public var needsUser: Bool { reason != .turnEnded || questions?.isEmpty == false }

    /// The card's id.
    public let id: UUID
    public var reason: Reason
    /// When it started waiting; a newer signal while it waits doesn't move it.
    public var since: Date
    /// What the developer is asked to decide on: the agent's last words, the question it asked,
    /// or the command it wants to run. Nil when its conversation can't be read.
    public var context: String?
    /// Questions the agent asked (AskUserQuestion) that wait on the board's answers; nil when
    /// it waits in its terminal.
    public var questions: [AgentQuestion]?
    /// The orchestrators coordinating the agent, when it waits on what only the developer can
    /// give (a permission prompt); nil for an agent no orchestrator coordinates.
    public var orchestrators: [String]?

    public init(id: UUID, reason: Reason, since: Date = Date(), context: String? = nil, questions: [AgentQuestion]? = nil,
                orchestrators: [String]? = nil) {
        self.id = id
        self.reason = reason
        self.since = since
        self.context = context
        self.questions = questions
        self.orchestrators = orchestrators
    }
}

/// One question an agent asks with AskUserQuestion: options to pick one of, or several of, and
/// always room for an answer of the developer's own.
public struct AgentQuestion: Codable, Equatable, Sendable {
    public struct Option: Codable, Equatable, Sendable {
        public var label: String
        /// What picking it means.
        public var description: String?

        public init(label: String, description: String? = nil) {
            self.label = label
            self.description = description
        }
    }

    public var question: String
    /// A short tag for it, e.g. `Layout`.
    public var header: String?
    public var options: [Option]
    public var multiSelect: Bool

    public init(question: String, header: String? = nil, options: [Option], multiSelect: Bool = false) {
        self.question = question
        self.header = header
        self.options = options
        self.multiSelect = multiSelect
    }

    /// The questions of an AskUserQuestion call's input.
    static func parse(_ input: [String: Any]) -> [AgentQuestion] {
        (input["questions"] as? [[String: Any]] ?? []).compactMap { question in
            guard let text = question["question"] as? String, !text.isEmpty else { return nil }
            let options = (question["options"] as? [[String: Any]] ?? []).compactMap { option in
                (option["label"] as? String).map { Option(label: $0, description: option["description"] as? String) }
            }
            return AgentQuestion(question: text, header: question["header"] as? String, options: options,
                                 multiSelect: question["multiSelect"] as? Bool ?? false)
        }
    }
}
