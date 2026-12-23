import AgentRuntime
import Connections
import Foundation

// The parts of BoardProtocol (Sources/Orchestration/BoardProtocol.swift) the phone reads, decoded
// from the same JSON. Unknown events and keys are dropped. Cards keep their raw JSON too, so a
// change the phone sends back (a card moved) carries every field the phone doesn't know.
// shortcut: mirrors instead of the real types until Orchestration builds for iOS.

struct Card: Codable, Identifiable, Equatable {
    struct Runner: Codable, Equatable { let command: String }
    let id: UUID
    let worktree: String
    let providerID: String
    var name: String
    var frame: CGRect
    let runner: Runner?
    /// Coordinates the agents connected to it: their finished turns go to it, not to Needs you.
    var orchestrates: Bool? = nil
}

/// An element only a Mac board runs (a browser, a simulator, a chat...), as `ElementInfo` says.
struct Element: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    /// `ElementKind`'s text: `browser`, `simulator`, `filetree`, `chat`, `eventchannel`...
    let kind: String
    let detail: String?
    let worktree: String
    var frame: CGRect
    /// The organization it belongs to; nil is on the worktree's board in every organization.
    var organization: UUID? = nil
    /// It stands for an agent elsewhere (kind `agent`), reached through the Mac's board.
    var relay: Bool? = nil
    var unavailable: String? = nil
    /// Browsers and simulators: what the Mac streams (docs/streams.md).
    var streams: Bool { ["browser", "simulator"].contains(kind) }
    /// What the canvas shows a tile for: the streamed ones, chats, file trees, event channels and relays.
    var tiled: Bool { streams || ["chat", "filetree", "eventchannel"].contains(kind) || relay == true }
    /// On the board of the worktree's organization (nil: the default one), as the Mac filters.
    func isOn(organization board: UUID?) -> Bool { organization.map { $0 == (board ?? OrganizationHome.defaultID) } ?? true }
}

/// A group of pictures kept in a column or a row on a light panel (`ImageGroup`,
/// Sources/Orchestration/ImageGroup.swift); the core lays the members out.
struct ImageGroup: Codable, Identifiable, Equatable {
    enum Direction: String, Codable { case vertical, horizontal }
    let id: UUID
    var name: String
    var direction: Direction
    /// One of `Theme.Hex.group`'s names.
    var color: String
    var origin: CGPoint?
    var extent: CGFloat?
    var members: [UUID]
    /// The panel around the members.
    static let padding: CGFloat = 16
}

/// A file tree card (`FileTreeRecord`): the phone keeps and moves it, its contents stay on the Mac.
struct FileTreeRecord: Codable, Identifiable, Hashable {
    let id: UUID
    let worktree: String
    var name: String
    var frame: CGRect
    var organization: UUID? = nil

    /// Its tile on the canvas: the core lists file trees (and chats, which share the shape) only here, never among the elements.
    var tile: Element { tile(kind: "filetree") }
    func tile(kind: String) -> Element { Element(id: id, name: name, kind: kind, detail: nil, worktree: worktree, frame: frame, organization: organization) }
    /// None is the default organization.
    var organizationID: UUID { organization ?? OrganizationHome.defaultID }
}

/// An event source (a local webhook), as the Mac writes it (`EventSourceRecord`,
/// Sources/Orchestration/EventSource.swift); the lines' rules are left out. Dates are Swift's own
/// (seconds since the reference date), which `JSONDecoder` reads by default.
struct EventSourceRecord: Codable, Identifiable, Hashable {
    let id: UUID
    let worktree: String
    var name: String
    var frame: CGRect
    var organization: UUID? = nil
    /// `whsec_` and the base64 of 32 random bytes, which signs the events.
    var secret: String? = nil
    /// Where events are posted.
    var url: String? = nil
    var channels: [EventChannel]? = nil
    /// The last events, newest first.
    var history: [EventLogEntry]? = nil
    /// Events received on `countDay` (`yyyy-MM-dd`, local).
    var todayCount: Int? = nil
    var countDay: String? = nil
    var lastEvent: Date? = nil
    var lastError: String? = nil
    /// None is the default organization.
    var organizationID: UUID { organization ?? OrganizationHome.defaultID }
    /// Its tile: the core lists a source only here; a channel's element is the same card.
    var tile: Element { Element(id: id, name: name, kind: "eventchannel", detail: nil, worktree: worktree, frame: frame, organization: organization) }
}

/// One channel of an event source.
struct EventChannel: Codable, Identifiable, Hashable {
    let id: UUID
    let key: String
    var title: String
}

/// One event in a source's history.
struct EventLogEntry: Codable, Hashable {
    var date: Date
    var channel: String
    var summary: String
    /// The agents it went to (or waits for).
    var deliveredTo: [String]
    var error: String?
}

struct Line: Codable, Identifiable, Equatable {
    let id: UUID
    let a: UUID
    let b: UUID
    /// The card sides the line was drawn between, when it was drawn by hand.
    var aSide: Side?
    var bSide: Side?

    func joins(_ x: UUID, _ y: UUID) -> Bool { (a == x && b == y) || (a == y && b == x) }
}

struct PostIt: Codable, Identifiable, Equatable {
    let id: UUID
    let worktree: String
    var name: String
    var frame: CGRect
    var text: String
}

/// A picture or a video; its file lives in the host's data folder, under `images/`.
struct Media: Codable, Identifiable, Equatable {
    let id: UUID
    let worktree: String
    var name: String
    var frame: CGRect
    var file: String
    /// The picture's size in pixels, which the core needs back in an `updateImage`.
    var pixelSize: CGSize? = nil
    /// Seconds of video.
    var duration: Double? = nil
    /// A gallery's pictures under the top one, in the order it shows them.
    var stack: [Picture]? = nil
    var isVideo: Bool { ["mp4", "mov", "m4v"].contains((file as NSString).pathExtension.lowercased()) }
}

extension Media {
    /// One picture of a gallery.
    struct Picture: Codable, Equatable {
        var file: String
        var pixelSize: CGSize?
    }

    /// Every picture, the top one first: the gallery's slides in order.
    var pictures: [Picture] { [Picture(file: file, pixelSize: pixelSize)] + (stack ?? []) }
}

struct Attention: Decodable, Identifiable, Equatable {
    enum Reason: Decodable, Equatable { case turnEnded, waiting, said(String) }
    let id: UUID
    let reason: Reason
    let context: String?
    /// What the agent is asking with its question tool, while the core holds the call for an answer.
    var questions: [AgentQuestion]? = nil

    /// Blocked on the user (a prompt, a permission, its questions), not only done with its turn.
    var needsUser: Bool { reason != .turnEnded || questions?.isEmpty == false }
}

/// One question an agent asks (AskUserQuestion), as the core sends it.
struct AgentQuestion: Decodable, Equatable {
    struct Option: Decodable, Equatable { let label: String; var description: String? = nil }
    let question: String
    var header: String? = nil
    let options: [Option]
    var multiSelect = false

    /// The answer the Mac sends for it: the option picked; the options checked (in the order
    /// shown, then what was written) joined by commas; or what was written. Nil when empty.
    func answer(picked: Set<String>, written: String) -> String? {
        let own = written.trimmingCharacters(in: .whitespacesAndNewlines)
        let checked = options.map(\.label).filter(picked.contains)
        let answer = multiSelect ? (checked + (own.isEmpty ? [] : [own])).joined(separator: ", ") : own.isEmpty ? checked.first ?? "" : own
        return answer.isEmpty ? nil : answer
    }
}

struct Decision: Decodable, Identifiable, Equatable {
    struct Variant: Decodable, Equatable {
        let letter: String
        let name: String
        var detail: String? = nil
        var title: String { "\(letter) - \(name)" }
    }
    enum Ask: Decodable, Equatable {
        case validation(question: String)
        case choice(question: String, variants: [Variant])
        var question: String { switch self { case .validation(let q), .choice(let q, _): q } }
        var variants: [Variant] { if case .choice(_, let v) = self { v } else { [] } }
    }
    enum State: String, Decodable { case open, awaitingEcho, closed }
    /// As Swift's synthesized Codable writes `Decision.Answer`, so it is sent back as it decodes.
    enum Answer: Codable, Equatable {
        case ok
        case option(String)
        case useRecommended
        case redirect(String)
    }
    /// What a card shows: an image on the board or a diagram the agent drew; a browser or a
    /// video is looked at on its own card.
    struct Evidence: Decodable, Equatable {
        struct Picture: Decodable, Equatable { var before: UUID?; let after: UUID }
        struct Drawing: Decodable, Equatable { let svg: String; var before: String? }
        struct Element: Decodable, Equatable { let id: UUID }
        var image: Picture?
        var diagram: Drawing?
        var browser: Element?
        var video: Element?
    }
    /// A doubt at an exact place of the evidence, `x` and `y` from 0 to 1 from its top left.
    struct Pin: Decodable, Equatable { let x: Double; let y: Double; let question: String }
    struct Card: Decodable, Equatable {
        let claim: String
        let evidence: Evidence
        var reference: String?
        var pins: [Pin] = []

        private enum CodingKeys: String, CodingKey { case claim, evidence, reference, pins }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            (claim, evidence) = (try c.decode(String.self, forKey: .claim), try c.decode(Evidence.self, forKey: .evidence))
            reference = try c.decodeIfPresent(String.self, forKey: .reference)
            pins = try c.decodeIfPresent([Pin].self, forKey: .pins) ?? []
        }
    }
    let id: UUID
    let agent: UUID
    let framing: String
    let ask: Ask
    var state: State
    var cards: [Card] = []
    /// The agent waits for the answer instead of carrying on with its own choice.
    var blocking = false
    /// `surface`, `flow` or `foundation`.
    var family = ""
    /// What the agent checked before asking.
    var verified: [String] = []
    /// It closes the worktree's work, showing how the feature ended up.
    var final = false
    /// The answer given; the core keeps the decision open until it reaches the agent.
    var answer: Answer?
    /// What the agent understood from the answer, in one line.
    var echo: String?
    var answered: Bool { answer != nil }

    init(id: UUID, agent: UUID, framing: String, ask: Ask, state: State, cards: [Card] = [], blocking: Bool = false,
         family: String = "", answer: Answer? = nil, echo: String? = nil) {
        (self.id, self.agent, self.framing, self.ask, self.state, self.cards) = (id, agent, framing, ask, state, cards)
        (self.blocking, self.family, self.answer, self.echo) = (blocking, family, answer, echo)
    }

    private enum CodingKeys: String, CodingKey { case id, agent, framing, ask, state, cards, blocking, family, verified, final, answer, echo }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(UUID.self, forKey: .id), agent: try c.decode(UUID.self, forKey: .agent),
                  framing: try c.decode(String.self, forKey: .framing), ask: try c.decode(Ask.self, forKey: .ask),
                  state: try c.decode(State.self, forKey: .state), cards: try c.decodeIfPresent([Card].self, forKey: .cards) ?? [],
                  blocking: try c.decodeIfPresent(Bool.self, forKey: .blocking) ?? false,
                  family: try c.decodeIfPresent(String.self, forKey: .family) ?? "",
                  answer: try c.decodeIfPresent(Answer.self, forKey: .answer), echo: try c.decodeIfPresent(String.self, forKey: .echo))
        verified = try c.decodeIfPresent([String].self, forKey: .verified) ?? []
        final = try c.decodeIfPresent(Bool.self, forKey: .final) ?? false
    }

    /// The answer in words, as the Mac's `Decision.title(of:)`.
    func title(of answer: Answer) -> String {
        switch answer {
        case .ok: "OK"
        case .option(let letter): ask.variants.first { $0.letter == letter }?.title ?? letter
        case .useRecommended: "Use Recommended"
        case .redirect: "Redirect"
        }
    }
}

/// What the running runners serve and cost, and when each started (`RunnerReport`, `RunnerStats`).
struct RunnerReport: Decodable, Equatable {
    struct Stats: Decodable, Equatable {
        struct Port: Decodable, Equatable {
            let port: Int
            /// Listens on every interface, so other devices reach it too.
            let exposed: Bool
        }
        /// Percent of one core; nil until two samples exist.
        var cpu: Double?
        let memory: UInt64
        let ports: [Port]
    }
    var stats: [UUID: Stats] = [:]
    var starts: [UUID: Date] = [:]
    /// The host's address on the local network, for ports other devices can reach.
    var networkAddress: String?
}

struct BoardSnapshot: Decodable {
    let cards: [Card]
    let connections: [Line]
    let postIts: [PostIt]?
    let images: [Media]?
    let attention: [Attention]?
    let decisions: [Decision]?
    let elements: [Element]?
    let runners: RunnerReport?
    let fileTrees: [FileTreeRecord]?
    /// The chat cards (a file tree's shape) and their messages; nil from a core that predates them.
    let chats: [FileTreeRecord]?
    let chatMessages: [ChatMessage]?
    /// Who is writing an answer in a chat; nil from a core that predates it.
    let chatTyping: [ChatTyping]?
    let eventSources: [EventSourceRecord]?
    let imageGroups: [ImageGroup]?
    let sketches: [SketchItem]?
}

enum BoardUpdate: Decodable {
    case cardAdded(Card)
    case cardUpdated(Card)
    case cardRemoved(UUID)
    case connections([Line])
    case attention([Attention])
    case decisions([Decision])
    case postItAdded(PostIt)
    case postItUpdated(PostIt)
    case postItRemoved(UUID)
    case imageAdded(Media)
    case imageUpdated(Media)
    case imageRemoved(UUID)
    case elements([Element])
    case runners(RunnerReport)
    case imageGroups([ImageGroup])
    case sketch(SketchItem)
    case sketchesRemoved([UUID])
    case fileTreeAdded(FileTreeRecord)
    case fileTreeUpdated(FileTreeRecord)
    case fileTreeRemoved(UUID)
    case chatAdded(FileTreeRecord)
    case chatUpdated(FileTreeRecord)
    case chatRemoved(UUID)
    /// New chat messages, the phone's own too, oldest first.
    case chatMessages([ChatMessage])
    case chatCleared(chat: UUID, agent: UUID)
    /// Every agent writing an answer in a chat now, whole.
    case chatTyping([ChatTyping])
    /// How to reach a card's stream; nil while no Mac board serves them.
    case streamTicket(card: UUID, port: Int?, token: String?)
    /// The answer to a createProject or createWorktree: the new folder, or why not.
    case created(request: UUID, path: String?, error: String?)
    /// How far request `id` got: while a clone runs, each of git's lines.
    case progress(id: UUID, progress: CreateProgress)
    /// How many messages wait for the user to finish the line typed in agent `id`'s terminal.
    case held(id: UUID, count: Int)
    /// Agent `id` took a prompt (`working`) or ended its turn.
    case working(id: UUID, working: Bool)
    /// A composer prompt agent `id` couldn't take: back to the composer with why.
    case promptReturned(id: UUID, text: String, reason: String)
}

/// `IntentProgress`: a step and, while cloning, git's last line.
struct CreateProgress: Decodable, Equatable {
    let step: String
    var share: Double?
    var line: String?
}

/// `BoardEvent.message`: a message travelled along a line.
enum BoardHeard {
    private struct Event: Decodable { struct Body: Decodable { let _0: Message }; let message: Body }

    static func message(_ data: Data) -> Message? { (try? JSONDecoder().decode(Event.self, from: data))?.message._0 }
}

/// Board → core requests, written as Swift's synthesized Codable writes `BoardRequest`.
enum BoardSay {
    static func open(_ id: UUID, cols: Int, rows: Int, start: Bool = false) -> Data {
        json(["open": ["id": id.uuidString, "cols": cols, "rows": rows, "start": start]])
    }

    /// An agent card (`command` nil) or a runner card, as `AgentRecord` encodes.
    static func addCard(_ id: UUID, worktree: String, providerID: String, name: String, frame: CGRect,
                        command: String? = nil, directory: String? = nil, organization: String?) -> Data {
        var card: [String: Any] = ["id": id.uuidString, "worktree": worktree, "providerID": providerID, "name": name,
                                   "frame": rect(frame)]
        if let command { card["runner"] = ["command": command, "directory": directory ?? worktree] }
        if let organization { card["organization"] = organization }
        return json(["addCard": ["_0": card]])
    }

    static func addPostIt(_ id: UUID, worktree: String, name: String, frame: CGRect, text: String, organization: String?) -> Data {
        var record: [String: Any] = ["id": id.uuidString, "worktree": worktree, "name": name, "frame": rect(frame),
                                     "text": text, "editorName": ""]
        if let organization { record["organization"] = organization }
        return json(["addPostIt": ["_0": record]])
    }

    /// The user rewrote the post-it's text (`BoardRequest.writePostIt`).
    static func writePostIt(_ id: UUID, _ text: String) -> Data { json(["writePostIt": ["id": id.uuidString, "text": text]]) }

    /// `now`, while the agent works: the core interrupts it first so it reads this now.
    static func prompt(_ id: UUID, _ text: String, now: Bool = false) -> Data {
        var said: [String: Any] = ["id": id.uuidString, "text": text]
        if now { said["now"] = true }
        return json(["prompt": said])
    }

    /// The user's message to `agent` in a chat card: the core keeps it and types it into the agent's terminal.
    /// `files` are paths on the host the attachments were copied to. As a group, the core sends
    /// it to the agents it names with `@`, else to every agent joined to the card (`agent` is for
    /// a core from before groups). `replyTo`, an agent's message, sends it to that message's author alone.
    static func sendChat(_ chat: UUID, to agent: UUID, _ text: String, files: [String] = [], replyTo: UUID? = nil, now: Bool = false) -> Data {
        var said: [String: Any] = ["chat": chat.uuidString, "agent": agent.uuidString, "text": text, "group": true]
        if now { said["now"] = true }
        if !files.isEmpty { said["files"] = files }
        if let replyTo { said["replyTo"] = replyTo.uuidString }
        return json(["sendChat": said])
    }

    /// `text` from the board element `from` to the one agent `to` (an image's marks), or to every agent connected to it.
    static func deliver(from: UUID, text: String, to: UUID? = nil) -> Data {
        var body: [String: Any] = ["from": from.uuidString, "text": text]
        if let to { body["to"] = to.uuidString }
        return json(["deliver": body])
    }

    /// Forgets the chat's messages with `agent`.
    static func clearChat(_ chat: UUID, agent: UUID) -> Data { json(["clearChat": ["chat": chat.uuidString, "agent": agent.uuidString]]) }

    /// Delivers the messages held while the user had text on the agent's terminal line.
    static func deliverHeld(_ id: UUID) -> Data { json(["deliverHeld": ["_0": id.uuidString]]) }

    static func dismissAttention(_ id: UUID) -> Data { json(["dismissAttention": ["_0": id.uuidString]]) }

    /// The agent's questions answered, keyed by question text; nil leaves them to its terminal.
    static func answerQuestions(_ id: UUID, _ answers: [String: String]?) -> Data {
        var request: [String: Any] = ["id": id.uuidString]
        if let answers { request["answers"] = answers }
        return json(["answerQuestions": request])
    }

    /// Takes a card off the board.
    static func removeCard(_ id: UUID) -> Data {
        json(["removeCard": ["_0": id.uuidString]])
    }

    /// Starts a stopped agent again, or restarts a runner, as the Mac's restart does.
    static func streamTicket(_ card: UUID) -> Data { json(["streamTicket": ["card": card.uuidString]]) }

    static func restart(_ id: UUID) -> Data {
        json(["restart": ["id": id.uuidString]])
    }

    static func startRunner(_ id: UUID) -> Data { json(["startRunner": ["_0": id.uuidString]]) }

    /// Stops a runner and everything it started.
    static func stopRunner(_ id: UUID) -> Data { json(["stopRunner": ["_0": id.uuidString]]) }

    /// A new repository named `name`, or a clone of `clone` (named after it when `name` is nil).
    static func createProject(_ request: UUID, name: String?, clone: String?) -> Data {
        var body: [String: Any] = ["request": request.uuidString]
        if let name { body["name"] = name }
        if let clone { body["clone"] = clone }
        return json(["createProject": body])
    }

    /// A new branch of the repository at `project`, in its own folder.
    static func createWorktree(_ request: UUID, project: String, branch: String) -> Data {
        json(["createWorktree": ["request": request.uuidString, "project": project, "branch": branch]])
    }

    static func answerDecision(_ id: UUID, _ answer: Decision.Answer) -> Data {
        let value = (try? JSONEncoder().encode(answer)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [:]
        return json(["answerDecision": ["id": id.uuidString, "answer": value]])
    }

    /// The card as the core sent it, with `frame` replaced: nothing the phone doesn't know is lost.
    static func move(_ raw: [String: Any], to frame: CGRect) -> Data {
        var card = raw
        card["frame"] = rect(frame)
        return updateCard(card)
    }

    /// The whole card record, as the core sent it with the user's change: the core replaces it.
    static func updateCard(_ raw: [String: Any]) -> Data { json(["updateCard": ["_0": raw]]) }

    /// Its name or frame changed; the core keeps its text, and its writer (`editorName`, required).
    static func updatePostIt(_ note: PostIt) -> Data {
        var record = object(note)
        record["editorName"] = ""
        return json(["updatePostIt": ["_0": record]])
    }

    static func removePostIt(_ id: UUID) -> Data { json(["removePostIt": ["_0": id.uuidString]]) }

    /// Its name or frame changed; the core keeps its picture (`pixelSize` is required, not read).
    static func updateImage(_ item: Media) -> Data {
        var record = object(item)
        if item.pixelSize == nil { record["pixelSize"] = [item.frame.width, item.frame.height] }
        return json(["updateImage": ["_0": record]])
    }

    static func removeImage(_ id: UUID) -> Data { json(["removeImage": ["_0": id.uuidString]]) }

    /// Its name or frame changed (a file tree has nothing else).
    static func updateFileTree(_ tree: FileTreeRecord) -> Data { json(["updateFileTree": ["_0": object(tree)]]) }

    static func removeFileTree(_ id: UUID) -> Data { json(["removeFileTree": ["_0": id.uuidString]]) }

    static func addChat(_ chat: FileTreeRecord) -> Data { json(["addChat": ["_0": object(chat)]]) }

    static func updateChat(_ chat: FileTreeRecord) -> Data { json(["updateChat": ["_0": object(chat)]]) }

    static func removeChat(_ id: UUID) -> Data { json(["removeChat": ["_0": id.uuidString]]) }

    /// Adds a sketch item or replaces the one with its id; every field the core reads is in the record.
    static func setSketch(_ item: SketchItem) -> Data { json(["setSketch": ["_0": object(item)]]) }

    static func removeSketches(_ ids: [UUID]) -> Data { json(["removeSketches": ["_0": ids.map(\.uuidString)]]) }

    static func connect(_ line: Line) -> Data { json(["connect": ["_0": object(line)]]) }

    static func disconnect(_ id: UUID) -> Data { json(["disconnect": ["_0": id.uuidString]]) }

    private static func object(_ value: some Encodable) -> [String: Any] {
        (try? JSONEncoder().encode(value)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    static func rect(_ r: CGRect) -> [[Double]] { [[r.origin.x, r.origin.y], [r.width, r.height]] }

    static func json(_ object: Any) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data() }
}

extension SketchItem {
    /// The organization it was drawn in; none belongs to the default one.
    var organizationID: UUID { organization ?? OrganizationHome.defaultID }
}
