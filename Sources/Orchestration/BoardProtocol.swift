import AgentRuntime
import Connections
import Foundation

// What the board and the core's `Orchestrator` say to each other, in the core socket's
// `service` frames (JSON). The core owns the cards and the lines; a board mirrors them, sends
// the user's changes, and runs the tools only it can (browsers).

/// Board → core.
public enum BoardRequest: Codable, Sendable {
    case addCard(AgentRecord)
    /// Its name, frame or runner changed.
    case updateCard(AgentRecord)
    /// Ends its program and forgets it.
    case removeCard(UUID)
    case connect(Connection)
    case disconnect(UUID)
    /// Puts a cable tie on the board, or changes it: it holds exactly `lines`, and with none it is
    /// gone. Every board hears `connections`.
    case setTie(tie: CableTie, lines: [UUID])
    /// Every other element the board has (browsers): lines to any it no longer lists go.
    case elements([ElementInfo])
    /// Attaches the board to the card's session (status, snapshot, output). A session the core
    /// doesn't have yet is created at `cols`×`rows`, and its program started when `start`
    /// (shown as stopped otherwise); one it has is left as it is.
    case open(id: UUID, cols: Int, rows: Int, start: Bool)
    /// Runs the card's program again: an agent that ended, or a runner (stopped first), with
    /// `command` from now on when given.
    case restart(id: UUID, command: String?)
    case startRunner(UUID)
    case stopRunner(UUID)
    case toolResult(call: UUID, result: WireToolResult)
    case addPostIt(PostItRecord)
    /// Its name or frame changed; the core keeps its text.
    case updatePostIt(PostItRecord)
    case removePostIt(UUID)
    /// The user rewrote its text.
    case writePostIt(id: UUID, text: String)
    /// A picture the user pasted, picked or dropped: the board stored its file with `ImageFiles`
    /// first. One whose file isn't there is ignored.
    case addImage(ImageRecord)
    /// Its name or frame changed; the core keeps its picture.
    case updateImage(ImageRecord)
    /// Forgets it and deletes its file.
    case removeImage(UUID)
    /// Makes or changes an organizational group of images and videos: the core lays its members
    /// out and answers every board with `imageGroups`. Nil `origin` or `extent` are the core's to fill.
    case setImageGroup(ImageGroup)
    /// Forgets the group; its pictures stay where they are.
    case removeImageGroup(UUID)
    /// Adds a sketch item or replaces the one with its id.
    case setSketch(SketchItem)
    case removeSketches([UUID])
    case addFileTree(FileTreeRecord)
    /// Its name or frame changed.
    case updateFileTree(FileTreeRecord)
    case removeFileTree(UUID)
    case addChat(ChatRecord)
    /// Its name or frame changed.
    case updateChat(ChatRecord)
    /// Forgets it and its messages.
    case removeChat(UUID)
    /// The user wrote `text` to `agent` in chat card `chat`: the core keeps it and types it into
    /// the agent's terminal. One the agent can't take comes back as `promptReturned` with the chat's id.
    /// `files` are paths on the core's machine the board copied the user's attachments to.
    /// `group`: the card shows as a group, so the core sends it to the agents it names with `@`,
    /// else to every agent joined to the card (`agent` is for a core from before groups).
    /// `replyTo`: the agent's message it answers; the core sends it to that message's author alone.
    case sendChat(chat: UUID, agent: UUID, text: String, files: [String]? = nil, group: Bool? = nil, replyTo: UUID? = nil, now: Bool? = nil)
    /// Forgets the chat's messages with `agent`.
    case clearChat(chat: UUID, agent: UUID)
    /// Chats and messages a board kept before the core did: the core keeps those it lacks (by id)
    /// and tells every board, the sender too, which then drops its own copy.
    case importChats(chats: [ChatRecord], messages: [ChatMessage])
    /// A new event source; the core makes its secret and sends it back with `eventSourceAdded`.
    case addEventSource(EventSourceRecord)
    /// Its name or frame changed.
    case updateEventSource(EventSourceRecord)
    /// Deletes it: its URL answers 410 from then on.
    case removeEventSource(UUID)
    /// A new secret; the old one stops working at once.
    case regenerateEventSecret(UUID)
    /// The rule of the line from a source's channel to an agent.
    case setEventRule(source: UUID, channel: UUID, agent: UUID, rule: EventRule)
    /// The developer dealt with the agent's attention request.
    case dismissAttention(UUID)
    /// The developer answered the questions the agent asked, keyed by question text; nil
    /// leaves them to the agent's terminal.
    case answerQuestions(id: UUID, answers: [String: String]?)
    /// The user sent `text` from one of the board's elements (a file tree's annotations) to
    /// every agent connected to it, or only to the connected agent `to` (an image's marks).
    case deliver(from: UUID, text: String, to: UUID? = nil)
    /// The user sent `text` from the agent card's composer: typed into its terminal as a
    /// prompt, queued behind messages so neither interrupts the other. `now`, while the agent
    /// works: it is interrupted first, with its program's keys, so it reads this now.
    case prompt(id: UUID, text: String, now: Bool? = nil)
    /// Delivers the messages held while the user had text on the agent's terminal line.
    case deliverHeld(UUID)
    /// The developer answered the agent's decision (after the board's undo window).
    case answerDecision(id: UUID, answer: Decision.Answer)
    /// From a board that can't run git itself (the phone): makes project `name` in the host's
    /// projects folder, a clone of `clone` (https or ssh) or a new repository. `created` answers.
    case createProject(request: UUID, name: String?, clone: String?)
    /// The same for a worktree on `branch` of the project at `project` (its folder).
    case createWorktree(request: UUID, project: String, branch: String)
    /// This board serves card streams on the host's loopback (docs/streams.md); the core keeps
    /// it in memory, while the board stays, to answer `streamTicket`.
    case servesStreams(port: Int, token: String)
    /// Asks how to reach a card's stream: answered to this board alone with `streamTicket`.
    case streamTicket(card: UUID)
    /// Asks the core to do `intent` (docs/bus.md, "Intents") where the files are: answered to
    /// this board alone with `answer`, with `progress` on the way for long work. Version 11.
    case intent(id: UUID, intent: String, args: IntentArgs)
    /// The runners this board shows: from then on `runners` carries stats for these alone, at
    /// most once a second. Version 12.
    case watchRunners([UUID])
    /// From a board that keeps its own copy of the pictures (another machine's): the files it
    /// lacks come as `image` then `mediaFile`, and from then on so does every picture added.
    /// Version 13.
    case wantMedia([String])
}

/// Core → board.
public enum BoardEvent: Codable, Sendable {
    case cardAdded(AgentRecord)
    case cardUpdated(AgentRecord)
    case cardRemoved(UUID)
    /// Every line, after any change.
    case connections([Connection])
    /// A message travelled along a line.
    case message(Message)
    case runners(RunnerReport)
    /// A tool only the board can run (the browser tools): answer with `toolResult`.
    case toolCall(call: UUID, name: String, arguments: Data, caller: UUID)
    /// The answer to a `streamTicket` request: the loopback port to open with the channel's
    /// `tcp:<port>` and the token to say first; nil when no board serves streams.
    case streamTicket(card: UUID, port: Int?, token: String?)
    case postItAdded(PostItRecord)
    /// Its name, frame or text changed.
    case postItUpdated(PostItRecord)
    case postItRemoved(UUID)
    case imageAdded(ImageRecord)
    /// Its name, frame or picture (`file`, `pixelSize`) changed.
    case imageUpdated(ImageRecord)
    case imageRemoved(UUID)
    /// Every organizational group, after any change.
    case imageGroups([ImageGroup])
    /// A sketch item was added or changed.
    case sketch(SketchItem)
    case sketchesRemoved([UUID])
    case fileTreeAdded(FileTreeRecord)
    case fileTreeUpdated(FileTreeRecord)
    case fileTreeRemoved(UUID)
    case chatAdded(ChatRecord)
    case chatUpdated(ChatRecord)
    case chatRemoved(UUID)
    /// New chat messages, to every board, the one that sent them too; oldest first.
    case chatMessages([ChatMessage])
    /// The chat's messages with `agent` are gone.
    case chatCleared(chat: UUID, agent: UUID)
    /// Every agent writing an answer in a chat now, whole.
    case chatTyping([ChatTyping])
    /// Sent to every board, the one that added it too: only the core knows its secret.
    case eventSourceAdded(EventSourceRecord)
    /// Its name, frame, channels, rules, history or secret changed.
    case eventSourceUpdated(EventSourceRecord)
    case eventSourceRemoved(UUID)
    /// Every attention request, oldest first, after any change.
    case attention([AttentionRequest])
    /// How many messages wait for the user to finish the line they typed in agent `id`'s terminal.
    case held(id: UUID, count: Int)
    /// Agent `id` took a prompt (`working`) or ended its turn.
    case working(id: UUID, working: Bool)
    /// A composer prompt agent `id` couldn't take (it stopped, or waits on the developer):
    /// back to the composer with why.
    case promptReturned(id: UUID, text: String, reason: String)
    /// Every decision, oldest first, after any change. One that closed comes once more, as
    /// `closed` with the agent's echo, and is gone from the next list.
    case decisions([Decision])
    /// The boards' other elements (browsers, simulators), after a board said which it has: how
    /// a board that can't run them (a phone) learns of them. Not sent back to that board.
    case elements([ElementInfo])
    /// The answer to `createProject` or `createWorktree`, to the board that asked: the folder
    /// made, or why not.
    case created(request: UUID, path: String?, error: String?)
    /// How far intent `id` got, to the board that asked.
    case progress(id: UUID, progress: IntentProgress)
    /// The answer to intent `id`, to the board that asked: what it gave, or why not.
    case answer(id: UUID, ok: IntentResult?, error: IntentError?)
    /// The worktrees of the project at `project` changed: all of them, as the core lists them.
    case worktrees(project: String, worktrees: [IntentWorktree])
    /// A worktree's branch, ahead/behind or changed count moved.
    case git(worktree: String, status: IntentResult)
    /// A picture on its way to a board that said `wantMedia`: its preview (a JPEG at most
    /// `ImageFiles.previewSide` px; a video's first frame) and its BlurHash (4×3). `mediaFile`
    /// follows. Version 13.
    case image(file: String, preview: Data?, blurHash: String?)
    /// The whole file named by its content; nil when it is too large to push or gone.
    case mediaFile(file: String, data: Data?)
}

/// What a board gets with its welcome.
public struct BoardState: Codable, Sendable {
    public var cards: [AgentRecord]
    public var connections: [Connection]
    public var runners: RunnerReport
    /// The post-its; nil from a core that predates them.
    public var postIts: [PostItRecord]?
    /// The agents waiting on the developer; nil from a core that predates them.
    public var attention: [AttentionRequest]?
    /// The images; nil from a core that predates them.
    public var images: [ImageRecord]?
    /// The decisions waiting on the developer; nil when there are none or from a core that predates them.
    public var decisions: [Decision]?
    /// The boards' other elements; nil from a core that predates sending them.
    public var elements: [ElementInfo]?
    /// The file tree cards; nil from a core that predates them (the board then keeps its own).
    public var fileTrees: [FileTreeRecord]?
    /// The chat cards; nil from a core that predates them (the board then keeps its own).
    public var chats: [ChatRecord]?
    /// Every chat's messages, oldest first; nil from a core that predates them.
    public var chatMessages: [ChatMessage]?
    /// The agents writing an answer in a chat now; nil from a core that predates it.
    public var chatTyping: [ChatTyping]?
    /// The event sources; nil from a core that predates them.
    public var eventSources: [EventSourceRecord]?
    /// The organizational groups; nil when there are none or from a core that predates them.
    public var imageGroups: [ImageGroup]?
    /// The sketch items; nil when there are none or from a core that predates them.
    public var sketches: [SketchItem]?

    public init(cards: [AgentRecord], connections: [Connection], runners: RunnerReport, postIts: [PostItRecord] = [],
                attention: [AttentionRequest] = [], images: [ImageRecord] = [], decisions: [Decision] = [],
                elements: [ElementInfo]? = nil, fileTrees: [FileTreeRecord] = [], eventSources: [EventSourceRecord] = [],
                imageGroups: [ImageGroup] = [], sketches: [SketchItem] = [], chats: [ChatRecord]? = nil, chatMessages: [ChatMessage]? = nil) {
        self.chats = chats
        self.chatMessages = chatMessages
        self.cards = cards
        self.connections = connections
        self.runners = runners
        self.postIts = postIts
        self.attention = attention
        self.images = images
        self.decisions = decisions.isEmpty ? nil : decisions
        self.elements = elements
        self.fileTrees = fileTrees
        self.eventSources = eventSources
        self.imageGroups = imageGroups.isEmpty ? nil : imageGroups
        self.sketches = sketches.isEmpty ? nil : sketches
    }
}

/// What the running runners serve and cost, and when each started.
public struct RunnerReport: Codable, Equatable, Sendable {
    public var stats: [UUID: RunnerStats] = [:]
    public var starts: [UUID: Date] = [:]
    /// This Mac's address on the local network, for ports other devices can reach.
    public var networkAddress: String?

    public init() {}
}

/// A `ToolResult` on the wire.
public struct WireToolResult: Codable, Sendable {
    enum Item: Codable {
        case text(String)
        case image(Data, mimeType: String)
    }

    var items: [Item]
    var isError: Bool

    public init(_ result: ToolResult) {
        items = result.content.map {
            switch $0 {
            case .text(let text): .text(text)
            case .image(let data, let mimeType): .image(data, mimeType: mimeType)
            }
        }
        isError = result.isError
    }

    public var result: ToolResult {
        ToolResult(items.map {
            switch $0 {
            case .text(let text): .text(text)
            case .image(let data, let mimeType): .image(data, mimeType: mimeType)
            }
        }, isError: isError)
    }
}

extension BoardRequest {
    public var encoded: Data { (try? JSONEncoder().encode(self)) ?? Data() }
    public init?(_ data: Data) {
        guard let value = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        self = value
    }
}

extension BoardEvent {
    public var encoded: Data { (try? JSONEncoder().encode(self)) ?? Data() }
    public init?(_ data: Data) {
        guard let value = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        self = value
    }
}

extension BoardState {
    public var encoded: Data { (try? JSONEncoder().encode(self)) ?? Data() }
    public init?(_ data: Data) {
        guard let value = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        self = value
    }
}

extension CoreClient {
    public func send(_ request: BoardRequest) { send(service: request.encoded) }
}

extension BoardRequest {
    /// The request with every name it carries made a valid one: one line of visible text, never
    /// an id. A rename to an invalid name becomes empty, which keeps the old name. The one place
    /// names from a board are cleaned on their way in.
    var withCleanNames: BoardRequest {
        func named(_ name: String, _ fallback: String) -> String { BoardName.named(name, else: fallback) }
        switch self {
        case .addCard(var record):
            record.name = named(record.name, record.runner == nil ? "Agent" : "Runner")
            return .addCard(record)
        case .updateCard(var record):
            record.name = named(record.name, "")
            return .updateCard(record)
        case .addPostIt(var record):
            record.name = named(record.name, "Post-it")
            return .addPostIt(record)
        case .updatePostIt(var record):
            record.name = named(record.name, "")
            return .updatePostIt(record)
        case .addImage(var record):
            record.name = named(record.name, record.isVideo ? "Video" : "Image")
            return .addImage(record)
        case .updateImage(var record):
            record.name = named(record.name, "")
            return .updateImage(record)
        case .addFileTree(var record):
            record.name = named(record.name, "Files")
            return .addFileTree(record)
        case .updateFileTree(var record):
            record.name = named(record.name, "")
            return .updateFileTree(record)
        case .addChat(var record):
            record.name = named(record.name, "Chat")
            return .addChat(record)
        case .updateChat(var record):
            record.name = named(record.name, "")
            return .updateChat(record)
        case .importChats(let chats, let messages):
            return .importChats(chats: chats.map { var chat = $0; chat.name = named(chat.name, "Chat"); return chat }, messages: messages)
        case .addEventSource(var record):
            record.name = named(record.name, "Events")
            return .addEventSource(record)
        case .updateEventSource(var record):
            record.name = named(record.name, "")
            return .updateEventSource(record)
        case .elements(let list):
            return .elements(list.map { var info = $0; info.name = named(info.name, info.kind); return info })
        default:
            return self
        }
    }
}
