import AgentRuntime
import Foundation

/// A board's line to the core: connects, and when the core goes away (it crashed, was killed,
/// or a new build replaced it) connects again on its own, launching one if none answers.
/// Requests sent meanwhile wait and go out once it is back, after the new state arrived.
@MainActor
public final class CoreLink {
    public private(set) var client: CoreClient?
    private let connect: @Sendable () -> Result<CoreClient, CoreClient.Failure>
    /// The versions of the incompatible core last reported, so each is reported once.
    private var reportedIncompatible: CoreProtocol.Versions?
    private(set) var pending: [BoardRequest] = []
    private var connecting = false
    private var closed = false
    private var lostSince: Date?
    private var reportedDown = false
    /// The client lost last, while it may still resume (protocol 12): `onLost` waits until it doesn't.
    private var resumable: CoreClient?
    private var backoff: Double?
    private var wake: CheckedContinuation<Void, Never>?

    /// Called on each connection, the first and every one after a loss, with the core's state
    /// and the requests still waiting to go (sent right after this returns).
    public var onConnect: ((CoreClient, BoardState, [BoardRequest]) -> Void)?
    public var onEvent: ((BoardEvent) -> Void)?
    /// Called once when the core has been gone for `patience` seconds; connecting goes on.
    public var onDown: (() -> Void)?
    /// Called at once on each loss: what was asked on the lost connection will never be answered.
    public var onLost: (() -> Void)?
    /// Called instead of `onConnect` when the line came back and picked up where it was: only
    /// what it missed came over, and the requests sent on the lost line that got no answer
    /// should go again (the core answers each request id once).
    public var onResumed: ((CoreClient) -> Void)?
    /// Called when the core answering speaks no protocol version this build does (another
    /// build's), with the ones it speaks; connecting goes on, for when it is replaced.
    public var onIncompatible: ((CoreProtocol.Versions) -> Void)?
    /// How long a loss may last before `onDown`.
    public var patience: Double = 10
    /// How long before the first attempt to reconnect; each failed one doubles it, up to `retryLimit`.
    public var retryInterval: Double = 0.5
    public var retryLimit: Double = 30
    /// How long a lost session is kept for resuming while no core answers. 0: a core that
    /// doesn't answer is gone, its session with it (this Mac's own). Another host's may only be
    /// out of reach for a moment; giving its session up then makes the board come back as a new
    /// one and leaves its old self waiting there, where tool calls may still go.
    public var resumeWindow: Double = 0

    /// `connect` finds or launches a core; it blocks, and runs off the main thread.
    public init(connect: @escaping @Sendable () -> Result<CoreClient, CoreClient.Failure>) {
        self.connect = connect
    }

    public var isConnected: Bool { client != nil }

    /// Connects; false if it couldn't, in which case nothing retries. When no core answers,
    /// `fallback` may start one and give its socket (a core inside this process). A core of
    /// another build is reported, and retried. `retrying` keeps trying when none answers either
    /// (another host's core, which may come online later).
    public func start(retrying: Bool = false, fallback: (() -> String?)? = nil) async -> Bool {
        let connect = self.connect
        switch await Task.detached(priority: .userInitiated, operation: { connect() }).value {
        case .success(let client):
            adopt(client)
            return true
        case .failure(.incompatible(let core)):
            incompatible(core)
            lostSince = Date()
            reconnect()
            return true
        case .failure(.noCore):
            guard !retrying else {
                lostSince = Date()
                reconnect()
                return true
            }
        }
        guard let path = fallback?() else { return false }
        guard let client = await Task.detached(priority: .userInitiated, operation: { CoreClient.connect(socketPath: path) }).value else {
            return false
        }
        adopt(client)
        return true
    }

    /// Hangs up and connects again right away: for when `connect` now has a better way there.
    public func reconnectNow() {
        guard let old = client, !closed else { return }
        client = nil
        lostSince = Date()
        old.disconnect()
        onLost?()
        reconnect()
    }

    /// The network changed or the Mac woke: tries again at once, from the shortest wait.
    public func networkChanged() {
        backoff = nil
        // The line may be dead without knowing it yet: drop it and resume on the new network.
        if let client, client.canResume { return client.dropLine() }
        if let wake {
            self.wake = nil
            wake.resume()
        } else if client == nil {
            reconnect()
        }
    }

    /// Hangs up for good, as a board that quits.
    public func close() {
        closed = true
        pending.removeAll()
        let client = self.client
        self.client = nil
        client?.disconnect()
    }

    public func send(_ request: BoardRequest) {
        guard !closed else { return }
        if let client { client.send(request) } else { pending.append(request) }
    }

    private func adopt(_ client: CoreClient) {
        guard !closed else { return client.disconnect() }
        let state = client.serviceState.flatMap(BoardState.init) ?? BoardState(cards: [], connections: [], runners: RunnerReport())
        self.client = client
        lostSince = nil
        backoff = nil
        reportedDown = false
        reportedIncompatible = nil
        client.onDisconnect = { [weak self, weak client] in
            guard let self, let client, self.client === client else { return }
            self.lost()
        }
        let waiting = pending
        pending.removeAll()
        let lostOne = resumable
        resumable = nil
        if let lostOne, lostOne === client, client.resumed {
            onResumed?(client)
        } else {
            if let lostOne {
                if lostOne !== client { lostOne.giveUpResuming() }
                onLost?()
            }
            onConnect?(client, state, waiting)
            // A resumed client keeps its handler: a new one would forget the lists its deltas build on.
            client.onBoardEvent { [weak self] event in DispatchQueue.main.async { self?.onEvent?(event) } }
        }
        waiting.forEach(client.send)
    }

    private func incompatible(_ core: CoreProtocol.Versions) {
        guard reportedIncompatible != core else { return }
        reportedIncompatible = core
        // Said already, more plainly than "gone".
        reportedDown = true
        onIncompatible?(core)
    }

    private func lost() {
        let old = client
        client = nil
        lostSince = lostSince ?? Date()
        if let old, old.canResume { resumable = old } else { onLost?() }
        reconnect()
    }

    private func reconnect() {
        guard !connecting, client == nil, !closed else { return }
        connecting = true
        let connect = self.connect
        let old = resumable
        Task {
            let found = await Task.detached(priority: .userInitiated, operation: { CoreClient.$resuming.withValue(old) { connect() } }).value
            connecting = false
            switch found {
            case .success(let client): return adopt(client)
            case .failure(.incompatible(let core)): incompatible(core)
            case .failure(.noCore):
                // No core answered: past the resume window the session is gone with it, so what
                // was asked on it ends now.
                if let lostOne = resumable, Date().timeIntervalSince(lostSince ?? .distantPast) >= resumeWindow {
                    resumable = nil
                    lostOne.giveUpResuming()
                    onLost?()
                }
            }
            if !reportedDown, let lostSince, Date().timeIntervalSince(lostSince) >= patience {
                reportedDown = true
                onDown?()
            }
            let wait = min(backoff ?? retryInterval, retryLimit)
            backoff = wait * 2
            await withCheckedContinuation { woken in
                wake = woken
                Task {
                    try? await Task.sleep(for: .seconds(wait))
                    if let woken = self.wake { self.wake = nil; woken.resume() }
                }
            }
            reconnect()
        }
    }
}

extension BoardState {
    /// The cards and lines with `requests` applied, as a board that sent them sees them before
    /// the core has.
    public func applying(_ requests: [BoardRequest]) -> BoardState {
        var state = self
        for request in requests {
            switch request {
            case .addCard(let record) where !state.cards.contains { $0.id == record.id }:
                state.cards.append(record)
            case .updateCard(let record):
                if let index = state.cards.firstIndex(where: { $0.id == record.id }) { state.cards[index] = record }
            case .removeCard(let id), .removePostIt(let id), .removeImage(let id), .removeFileTree(let id), .removeChat(let id):
                state.cards.removeAll { $0.id == id }
                state.postIts?.removeAll { $0.id == id }
                state.images?.removeAll { $0.id == id }
                state.fileTrees?.removeAll { $0.id == id }
                state.chats?.removeAll { $0.id == id }
                state.chatMessages?.removeAll { $0.chat == id }
                state.connections.removeAll { $0.touches(id) }
            case .addPostIt(let record) where state.postIts?.contains { $0.id == record.id } != true:
                state.postIts = (state.postIts ?? []) + [record]
            case .updatePostIt(let record):
                if let index = state.postIts?.firstIndex(where: { $0.id == record.id }) {
                    state.postIts?[index].name = record.name
                    state.postIts?[index].frame = record.frame
                }
            case .addImage(let record) where state.images?.contains { $0.id == record.id } != true:
                state.images = (state.images ?? []) + [record]
            case .updateImage(let record):
                if let index = state.images?.firstIndex(where: { $0.id == record.id }) {
                    state.images?[index].name = record.name
                    state.images?[index].frame = record.frame
                }
            // Only on a core that keeps file trees: an older one drops these requests.
            case .addFileTree(let record) where state.fileTrees?.contains { $0.id == record.id } == false:
                state.fileTrees?.append(record)
            case .updateFileTree(let record):
                if let index = state.fileTrees?.firstIndex(where: { $0.id == record.id }) { state.fileTrees?[index] = record }
            case .addChat(let record) where state.chats?.contains { $0.id == record.id } == false:
                state.chats?.append(record)
            case .updateChat(let record):
                if let index = state.chats?.firstIndex(where: { $0.id == record.id }) { state.chats?[index] = record }
            case .writePostIt(let id, let text):
                if let index = state.postIts?.firstIndex(where: { $0.id == id }) { state.postIts?[index].write(text, by: nil) }
            case .setSketch(let item):
                var sketches = state.sketches ?? []
                if let index = sketches.firstIndex(where: { $0.id == item.id }) { sketches[index] = item } else { sketches.append(item) }
                state.sketches = sketches
            case .removeSketches(let ids):
                state.sketches?.removeAll { ids.contains($0.id) }
            case .connect(let connection) where !state.connections.contains { $0.joins(connection.a, connection.b) }:
                state.connections.append(connection)
            case .disconnect(let id):
                state.connections.removeAll { $0.id == id }
            case .setTie(let tie, let lines):
                state.connections.setTie(tie, lines: Set(lines)) { _ in nil }
            default:
                break
            }
        }
        return state
    }
}
