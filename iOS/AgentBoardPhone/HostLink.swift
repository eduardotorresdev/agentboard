import AgentRuntime
import CryptoKit
import Foundation
import TerminalCore
import UIKit

/// One host's core, reached over a sealed channel (`HostChannel`), and the board it serves: the
/// cards, the lines, who waits for the user, and the terminals the phone mirrors.
@MainActor @Observable final class HostLink {
    enum Phase: Equatable {
        case connecting
        case connected
        /// The host doesn't trust this phone yet; it trusts `trusted` other boards.
        case pending(trusted: Int)
        case failed(String)
    }

    let host: Host
    private(set) var phase: Phase = .connecting
    private(set) var path: String?
    private(set) var cards: [Card] = []
    private(set) var lines: [Line] = []
    private(set) var postIts: [PostIt] = []
    private(set) var media: [Media] = []
    private(set) var attention: [Attention] = []
    /// What agents asked the user, oldest first. One the agent closed with an echo stays a
    /// while as `closed`, so the echo can be read (the Mac's `AgentStore.decisions`).
    private(set) var decisions: [Decision] = []
    /// The last answer of an agent's questions, by agent, held for the undo window.
    private(set) var pendingAnswers: [UUID: PendingAnswer] = [:]
    /// Questions answered so far in each agent's current run, for "2 of 3".
    private var answeredInRun: [UUID: Int] = [:]
    /// One second of the undo window, in nanoseconds (shorter in the tests).
    @ObservationIgnored var undoTick: UInt64 = 1_000_000_000
    /// How long a closed decision's echo stays, in nanoseconds.
    @ObservationIgnored var echoLinger: UInt64 = 8_000_000_000
    static let undoSeconds = 5
    private(set) var elements: [Element] = []
    private(set) var sketches: [SketchItem] = []
    private(set) var imageGroups: [ImageGroup] = []
    /// The file tree cards, as the core sends them (never among `elements`); `tiles(in:organization:)` draws them.
    private(set) var fileTrees: [FileTreeRecord] = []
    private(set) var eventSources: [EventSourceRecord] = []
    /// The chat cards the core keeps (a file tree's shape), and every chat's messages, oldest first.
    private(set) var chats: [FileTreeRecord] = []
    private(set) var chatMessages: [ChatMessage] = []
    /// Who is writing an answer in a chat, as the core tells; nil from a core that predates it.
    private(set) var chatTyping: Set<ChatTyping>?
    /// What the running runners serve and cost; its stats change every second, so only runner cards read it.
    private(set) var runners = RunnerReport()
    /// Each card's last session status as the core reported it, as the Mac's `AgentStore.statuses`.
    private(set) var statuses: [UUID: SessionStatus] = [:]
    /// Unsent composer text by agent, kept while its page comes and goes.
    var drafts: [UUID: ComposerDraft] = [:]
    /// Why the agent's last prompt came back, shown until its draft changes.
    var composerNotices: [UUID: String] = [:]
    /// Messages waiting for the user to finish the line typed in the agent's terminal.
    private(set) var heldMessages: [UUID: Int] = [:]
    /// Agents in the middle of a turn: what is sent to them waits for it unless sent now.
    private(set) var workingAgents: Set<UUID> = []
    /// The board above is the core's live one; false while it is the one saved last time
    /// (`BoardCache`), shown until the welcome replaces it. Actions wait for the link meanwhile.
    private(set) var live = false
    /// The host machine's processor, memory and disk, every 2 s while connected; nil otherwise.
    private(set) var hostStats: HostStats?
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private var tickets: [UUID: [UUID: CheckedContinuation<(port: Int, token: String)?, Never>]] = [:]
    @ObservationIgnored private var making: [UUID: CheckedContinuation<(path: String?, error: String?), Never>] = [:]
    /// git's last line for the project being cloned, while `create` waits; nil otherwise.
    private(set) var makingLine: String?
    /// Pictures and videos brought from the host, by file name; nil while on their way or refused.
    private(set) var files: [String: Data] = [:]

    private var rawCards: [UUID: [String: Any]] = [:]
    /// The cards' sessions, mirroring the core's as the Mac's do (`AgentSession.host(on:id:)`).
    @ObservationIgnored private var sessions: [UUID: AgentSession] = [:]
    @ObservationIgnored private var client: CoreClient?
    /// How the channel lives through the app going away and back (internal for the tests).
    @ObservationIgnored private(set) var lifecycle = LinkLifecycle()
    /// Shows the failure once a quiet reconnect outlasts `LinkLifecycle.grace`.
    @ObservationIgnored private var grace: Task<Void, Never>?
    private var account: Account?
    private var fetching: Set<String> = []
    private var opening = false
    var dataFolder: String?
    /// The agent the picture marks last went to: the one Send picks next unless another is chosen.
    var lastMarkedAgent: UUID?
    /// The marks being drawn on each picture, kept while the board is open so a reopened picture is the same state.
    @ObservationIgnored var imageMarks: [UUID: ImageMarks] = [:]
    /// The same for a gallery's pictures under the top one, by image and place.
    @ObservationIgnored var slideMarks: [String: ImageMarks] = [:]
    /// Chat messages' pictures opened large, by message: not on the board.
    @ObservationIgnored var chatGalleries: [UUID: ChatGallery] = [:]

    init(host: Host) {
        self.host = host
        if let cached = BoardCache.load(host: host.id) {
            (cards, lines, postIts, media, elements, statuses) = (cached.cards, cached.lines, cached.postIts, cached.media, cached.elements, cached.statuses)
            (sketches, imageGroups, fileTrees, eventSources) = (cached.sketches, cached.imageGroups, cached.fileTrees, cached.eventSources)
        }
    }

    /// What the board shows now, as the next launch draws it before the welcome.
    var cache: BoardCache {
        BoardCache(cards: cards, lines: lines, postIts: postIts, media: media, elements: elements, statuses: statuses,
                   sketches: sketches, imageGroups: imageGroups, fileTrees: fileTrees, eventSources: eventSources)
    }

    /// Saved a moment after the last change, so a burst of updates writes once.
    private func saveSoon() {
        saving?.cancel()
        saving = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self, self.live else { return }
            BoardCache.save(self.cache, host: self.host.id)
        }
    }

    // MARK: Connection

    /// Opens the channel; on a drop it opens it again by itself, keeping what the board showed.
    func connect(account: Account) {
        self.account = account
        guard !opening, client == nil else { return }
        guard let id = host.uuid, let key = Data(base64Encoded: host.public_key), let token = account.token else {
            phase = .failed("This host has no valid identity.")
            return
        }
        // A reconnect behind a board shown connected keeps showing it so.
        if !lifecycle.shown { phase = .connecting }
        let board = HostChannel.Board(key: account.boardKey, name: UIDevice.current.name)
        let record = HostRecord(id: id, paths: host.paths ?? [:])
        opening = true
        Task.detached { [weak self] in
            var took: String?
            let opened = HostChannel.open(server: AccountServer.url, token: token, host: record, hostKey: key, board: board,
                                          took: { took = $0 })
            await self?.opened(opened, path: took)
        }
    }

    /// Going to the background: the channel stays open while iOS lends the app time.
    func background() { _ = lifecycle.background() }

    /// iOS stops lending background time: the channel closes quietly, and opens again on return.
    func expire() {
        guard lifecycle.expired() == .close, let client else { return }
        client.disconnect()
        dropped("Lost the connection to the host.")
    }

    /// Coming back to the foreground: a channel still open is kept; one that died while the
    /// app slept opens again behind the board it shows.
    func resume() {
        guard let account else { return }
        if case .pending = phase { return }
        if lifecycle.foreground(alive: client != nil || opening, at: Date()) == .reconnect { reconnect(account) }
    }

    /// Opens the channel again; while the board still shows it connected, the failure only
    /// shows once the grace passed without a channel.
    private func reconnect(_ account: Account, after delay: UInt64 = 0) {
        if lifecycle.shown, grace == nil {
            grace = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(LinkLifecycle.grace * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                self.grace = nil
                if self.client == nil, !self.lifecycle.asleep, self.lifecycle.check(at: Date()) == .showFailure { self.showFailure(self.whyUnreachable) }
            }
        }
        guard delay > 0 else { return connect(account: account) }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, self.client == nil, UIApplication.shared.applicationState == .active else { return }
            self.connect(account: account)
        }
    }

    private func opened(_ opened: HostChannel.Opened, path: String?) async {
        switch opened {
        case .pending(let trusted):
            opening = false
            lifecycle.lost()
            phase = .pending(trusted: trusted)
        case .failed:
            opening = false
            dropped(whyUnreachable)
        case .channel(let fd):
            if self.path != path { self.path = path }
            let result = await Task.detached { CoreClient.open(on: fd) }.value
            opening = false
            guard case .success(let client) = result else { return dropped("The host's core didn't answer.") }
            self.client = client
            lifecycle.opened()
            grace?.cancel()
            grace = nil
            client.onDisconnect = { [weak self, weak client] in
                guard let self, self.client === client else { return }
                self.dropped("Lost the connection to the host.")
            }
            if let state = client.serviceState { welcomed(state) }
            if statuses != client.known { statuses = client.known }
            client.onStatus = { [weak self] id, status in DispatchQueue.main.async { MainActor.assumeIsolated { self?.statuses[id] = status } } }
            client.subscribeToStatuses()
            client.onHost = { [weak self] stats in DispatchQueue.main.async { MainActor.assumeIsolated { self?.hostStats = stats } } }
            client.subscribeToHost()
            client.onService { [weak self] data in DispatchQueue.main.async { self?.serviced(data) } }
            if phase != .connected { phase = .connected }
            // After a reconnect: the sessions shown before attach again, and get a fresh snapshot.
            for (id, session) in sessions { attach(id, session, on: client) }
        }
    }

    // MARK: Streams

    /// Where a card's stream is served (docs/streams.md, "Finding it"); nil when no Mac board
    /// serves streams or the core doesn't answer within 5 s. The token is only kept in memory.
    func streamTicket(_ card: UUID) async -> (port: Int, token: String)? {
        guard client != nil else { return nil }
        return await withCheckedContinuation { continuation in
            let request = UUID()
            tickets[card, default: [:]][request] = continuation
            if tickets[card]?.count == 1 { send(BoardSay.streamTicket(card)) }
            // Only this request times out: a newer one for the same card keeps its own 5 s.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                self?.tickets[card]?.removeValue(forKey: request)?.resume(returning: nil)
                if self?.tickets[card]?.isEmpty == true { self?.tickets[card] = nil }
            }
        }
    }

    /// A card's stream: a ticket, then a second channel to that port on the host's loopback.
    func openStream(_ card: UUID) async -> StreamClient? {
        guard let ticket = await streamTicket(card), let port = UInt16(exactly: ticket.port),
              let id = host.uuid, let key = Data(base64Encoded: host.public_key), let account, let token = account.token else { return nil }
        let board = HostChannel.Board(key: account.boardKey, name: UIDevice.current.name)
        let record = HostRecord(id: id, paths: host.paths ?? [:])
        let opened = await Task.detached {
            HostChannel.open(server: AccountServer.url, token: token, host: record, hostKey: key, board: board, carrying: .tcp(port: port))
        }.value
        guard case .channel(let fd) = opened else { return nil }
        let stream = StreamClient(fd: fd)
        stream.start(token: ticket.token, card: card)
        return stream
    }

    /// What the last try said of why no transport reached the host (HostChannel's `failure`: a transport
    /// that isn't ready, or one that found nothing), else the plain words.
    var whyUnreachable: String { host.uuid.flatMap(HostChannel.failure(for:)) ?? "The host didn't answer." }

    private func dropped(_ why: String) {
        client = nil
        for waiting in tickets.values { waiting.values.forEach { $0.resume(returning: nil) } }
        tickets = [:]
        making.values.forEach { $0.resume(returning: (nil, why)) }
        making = [:]
        makingLine = nil
        live = false
        fetching.removeAll()
        switch lifecycle.dropped(at: Date()) {
        case .reconnect: if let account { reconnect(account, after: 1_000_000_000) }
        case .showFailure: showFailure(why)
        case .keep, .close: break
        }
    }

    private func showFailure(_ why: String) {
        phase = .failed(why)
        hostStats = nil
        // Tries again in a moment, while anyone still holds this link.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, case .failed = self.phase, let account = self.account,
                  UIApplication.shared.applicationState == .active else { return }
            self.connect(account: account)
        }
    }

    func disconnect() {
        account = nil
        lifecycle.lost()
        client?.disconnect()
    }

    // MARK: Board

    /// Every worktree with something on its board: cards, post-its, pictures or other elements.
    var worktrees: [String] {
        Array(Set(cards.map(\.worktree) + postIts.map(\.worktree) + media.map(\.worktree) + elements.map(\.worktree))).sorted()
    }

    func cards(in worktree: String) -> [Card] { cards.filter { $0.worktree == worktree } }

    /// What the canvas draws a tile for in `worktree`'s board of `organization` (nil: the default one): the Mac's
    /// browsers, chats and the like, and the file trees and event sources the core keeps.
    func tiles(in worktree: String, organization: UUID?) -> [Element] {
        Self.tiles(elements: elements, fileTrees: fileTrees, eventSources: eventSources, chats: chats, in: worktree, organization: organization)
    }

    nonisolated static func tiles(elements: [Element], fileTrees: [FileTreeRecord], eventSources: [EventSourceRecord], chats: [FileTreeRecord] = [],
                      in worktree: String, organization: UUID?) -> [Element] {
        // A record wins over an element of the same id: its frame and name are the newer ones. An event
        // source's elements are its own id and its channels'.
        let recorded = Set(fileTrees.map(\.id) + chats.map(\.id) + eventSources.flatMap { [$0.id] + ($0.channels ?? []).map(\.id) })
        let listed = elements.filter { $0.worktree == worktree && $0.tiled && $0.isOn(organization: organization) && !(["filetree", "eventchannel", "chat"].contains($0.kind) && recorded.contains($0.id)) }
        let board = organization ?? OrganizationHome.defaultID
        let trees = fileTrees.filter { $0.worktree == worktree && $0.organizationID == board }
        let sources = eventSources.filter { $0.worktree == worktree && $0.organizationID == board }
        let chatTiles = chats.filter { $0.worktree == worktree && $0.organizationID == board }.map { $0.tile(kind: "chat") }
        return listed + trees.map(\.tile) + chatTiles + sources.map(\.tile)
    }

    func move(_ id: UUID, to frame: CGRect) {
        guard let index = cards.firstIndex(where: { $0.id == id }), let raw = rawCards[id] else { return }
        cards[index].frame = frame
        send(BoardSay.move(raw, to: frame))
    }

    func send(_ request: Data) { client?.send(service: request) }

    /// Sends an add, and shows it at once: the core tells every board but the sender.
    private func add(_ request: Data, as event: String) {
        send(request)
        guard let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any], let body = object.values.first,
              let echoed = try? JSONSerialization.data(withJSONObject: [event: body]) else { return }
        serviced(echoed)
    }

    /// The organization the worktree's cards belong to, so a new one lands on the same board.
    private func organization(in worktree: String) -> String? {
        rawCards.values.first { $0["worktree"] as? String == worktree }?["organization"] as? String
    }

    /// Right of everything already in the worktree.
    private func freeSpot(in worktree: String) -> CGPoint {
        let frames = cards(in: worktree).map(\.frame) + postIts.filter { $0.worktree == worktree }.map(\.frame)
            + media.filter { $0.worktree == worktree }.map(\.frame) + elements.filter { $0.worktree == worktree }.map(\.frame)
        let right = frames.map(\.maxX).max().map { $0 + 40 } ?? 0
        return CGPoint(x: right, y: frames.map(\.minY).min() ?? 0)
    }

    func addAgent(_ provider: any AgentProvider, to worktree: String) {
        let name = Self.unique(provider.title, among: cards(in: worktree).map(\.name))
        let id = UUID()
        add(BoardSay.addCard(id, worktree: worktree, providerID: provider.id, name: name,
                              frame: CGRect(origin: freeSpot(in: worktree), size: CGSize(width: 640, height: 420)),
                              organization: organization(in: worktree)), as: "cardAdded")
        send(BoardSay.open(id, cols: 80, rows: 24, start: true))
    }

    func addRunner(_ command: String, to worktree: String, named name: String = "", in directory: String? = nil) {
        let words = command.split(separator: " ").filter { !$0.contains("=") }
        let base = name.isEmpty ? words.first.map { ($0 as NSString).lastPathComponent } ?? "terminal" : name
        let id = UUID()
        add(BoardSay.addCard(id, worktree: worktree, providerID: "runner", name: Self.unique(base, among: cards(in: worktree).map(\.name)),
                              frame: CGRect(origin: freeSpot(in: worktree), size: CGSize(width: 600, height: 340)),
                              command: command, directory: directory, organization: organization(in: worktree)), as: "cardAdded")
        send(BoardSay.open(id, cols: 75, rows: 20, start: true))
    }

    /// A project or worktree made by the host's core: its folder, or why not. `request` builds
    /// the request from its id (`BoardSay.createProject`, `BoardSay.createWorktree`).
    func create(_ request: (UUID) -> Data) async -> (path: String?, error: String?) {
        guard client != nil else { return (nil, "The host isn't connected.") }
        return await withCheckedContinuation { continuation in
            let id = UUID()
            making[id] = continuation
            send(request(id))
        }
    }

    /// Shown at once; the core's `postItUpdated` confirms it.
    func writePostIt(_ id: UUID, _ text: String) {
        if let index = postIts.firstIndex(where: { $0.id == id }) { postIts[index].text = text }
        send(BoardSay.writePostIt(id, text))
    }

    func addPostIt(_ text: String, to worktree: String) {
        let name = Self.unique("Post-it", among: postIts.filter { $0.worktree == worktree }.map(\.name))
        add(BoardSay.addPostIt(UUID(), worktree: worktree, name: name, frame: CGRect(origin: freeSpot(in: worktree), size: CGSize(width: 340, height: 320)),
                                text: text, organization: organization(in: worktree)), as: "postItAdded")
    }

    /// A chat card in `worktree`, kept by the core with its messages; returns its id so a line can be drawn from it.
    @discardableResult func addChat(to worktree: String) -> UUID {
        let name = Self.unique("Chat", among: chats.filter { $0.worktree == worktree }.map(\.name))
        let chat = FileTreeRecord(id: UUID(), worktree: worktree, name: name,
                                  frame: CGRect(origin: freeSpot(in: worktree), size: CGSize(width: 560, height: 680)),
                                  organization: organization(in: worktree).flatMap(UUID.init(uuidString:)))
        add(BoardSay.addChat(chat), as: "chatAdded")
        return chat.id
    }

    #if DEBUG
    /// A picture card for a phone-test board: a small PNG drawn here, written into the host's
    /// images folder, then added as the Mac adds a pasted picture.
    func debugAddImage(to worktree: String) async {
        if dataFolder == nil, let ran = await run("agentboard", ["data-folder"]), ran.status == 0 {
            let path = String(decoding: ran.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if path.hasPrefix("/") { dataFolder = path }
        }
        guard let folder = dataFolder else { return }
        let size = CGSize(width: 480, height: 320)
        let png = UIGraphicsImageRenderer(size: size, format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).pngData { context in
            UIColor(Theme.blueLight).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor(Theme.accent).setFill()
            context.fill(CGRect(x: 40, y: 40, width: 400, height: 240))
        }
        let file = "phone-test-\(UUID().uuidString.prefix(8)).png"
        let write = "printf %s \"$1\" | base64 -d > \"$2\""
        guard let ran = await run("sh", ["-c", write, "sh", png.base64EncodedString(), folder + "/images/" + file]), ran.status == 0 else { return }
        let record: [String: Any] = ["id": UUID().uuidString, "worktree": worktree, "name": "Picture", "file": file,
                                     "frame": BoardSay.rect(CGRect(origin: freeSpot(in: worktree), size: CGSize(width: 480, height: 320 + 32))),
                                     "pixelSize": [480, 320]]
        add(BoardSay.json(["addImage": ["_0": record]]), as: "imageAdded")
    }
    #endif

    /// `base`, or `base 2`, `base 3`…, as `AgentRecord.uniqueName` picks.
    nonisolated static func unique(_ base: String, among names: [String]) -> String {
        let taken = Set(names.map { $0.lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var number = 2
        while taken.contains("\(base) \(number)".lowercased()) { number += 1 }
        return "\(base) \(number)"
    }

    // MARK: Programs on the host

    /// Runs a program on the host's machine: its exit status and what it printed; nil when the
    /// channel went away first.
    func run(_ executable: String, _ arguments: [String], input: Data? = nil) async -> (status: Int32, output: Data)? {
        guard let client else { return nil }
        return await client.run(executable, arguments, input: input).map { ($0.status, $0.output) }
    }

    /// Keeps a picture the phone already has (a chat's) as `file`, for the gallery to show.
    func keep(_ data: Data, as file: String) { files[file] = data }

    /// Brings a card's picture or video from the host (64 MiB at most), as the Mac does.
    func fetch(_ file: String) {
        // A plain file name inside the pictures folder, never a path out of it.
        guard files[file] == nil, !fetching.contains(file), !file.isEmpty, file != ".", file != "..",
              (file as NSString).lastPathComponent == file else { return }
        fetching.insert(file)
        Task {
            if dataFolder == nil, let ran = await run("agentboard", ["data-folder"]), ran.status == 0 {
                let path = String(decoding: ran.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if path.hasPrefix("/") { dataFolder = path }
            }
            guard let folder = dataFolder else { return }
            let script = "n=$(wc -c < \"$1\") || exit 1; [ \"$n\" -le \"$2\" ] || exit 3; cat \"$1\""
            if let ran = await run("sh", ["-c", script, "sh", folder + "/images/" + file, String(64 * 1024 * 1024)]), ran.status == 0 {
                files[file] = ran.output
            }
        }
    }

    // MARK: Status

    /// The card's state, from the same feeds as the Mac's `AgentStore.cardStatus`.
    func status(of card: Card) -> CardStatus {
        card.runner != nil
            ? CardStatus.runner(statuses[card.id], running: runners.starts[card.id] != nil)
            : CardStatus.agent(statuses[card.id], waiting: attention.contains { $0.id == card.id && $0.needsUser }
                // A provisional decision leaves the agent working; only a blocking one waits.
                || decisions.contains { $0.agent == card.id && $0.blocking && $0.state == .open })
    }

    /// One entry of Needs you: an agent waiting in its terminal, or an agent's decisions.
    struct Waiting: Identifiable {
        let card: Card
        let decisions: Bool
        var id: String { "\(card.id)\(decisions)" }
    }

    /// What waits on the user, as the Mac's `NeedsYouItem.queue`: agents with a blocking decision
    /// first, then agents waiting in their terminal, then agents with provisional decisions. An
    /// agent that only ended its turn while its decisions wait shows as its decisions alone.
    var needsYou: [Waiting] {
        var blocking: [Waiting] = [], provisional: [Waiting] = [], asking = Set<UUID>()
        for decision in decisions where !asking.contains(decision.agent) {
            guard let card = cards.first(where: { $0.id == decision.agent }),
                  decisions.contains(where: { $0.agent == decision.agent && $0.state == .open && !$0.answered }) else { continue }
            asking.insert(card.id)
            let blocks = decisions.contains { $0.agent == card.id && $0.blocking && $0.state == .open && !$0.answered }
            if blocks { blocking.append(Waiting(card: card, decisions: true)) } else { provisional.append(Waiting(card: card, decisions: true)) }
        }
        let waiting = attention.compactMap { request -> Waiting? in
            guard let card = cards.first(where: { $0.id == request.id }) else { return nil }
            if asking.contains(request.id), case .turnEnded = request.reason, (request.questions ?? []).isEmpty { return nil }
            return Waiting(card: card, decisions: false)
        }
        return blocking + waiting + provisional
    }

    // MARK: Decisions

    /// The last answer of an agent's questions, held for the undo window before the core hears it.
    struct PendingAnswer: Equatable {
        let decision: UUID
        let answer: Decision.Answer
        var secondsLeft: Int
    }

    /// Where the user is in an agent's questions: the one to show and its place in the run.
    struct DecisionSequence: Equatable {
        var shown: Decision
        var position: Int
        var total: Int
        /// Still the user's to answer (or to undo), as opposed to sent and waiting on the agent.
        var isWaiting: Bool
    }

    /// As the Mac's `AgentStore.decisionSequence`: the oldest unanswered, else the answer in its
    /// undo window, else an answer the agent still has to echo.
    func decisionSequence(of agent: UUID) -> DecisionSequence? {
        let mine = decisions.filter { $0.agent == agent }
        let pending = pendingAnswers[agent]
        let unanswered = mine.filter { $0.state == .open && $0.answer == nil && $0.id != pending?.decision }
        let done = answeredInRun[agent] ?? 0
        if let next = unanswered.first {
            return DecisionSequence(shown: next, position: done + 1, total: done + unanswered.count, isWaiting: true)
        }
        if let held = mine.first(where: { $0.id == pending?.decision }) {
            return DecisionSequence(shown: held, position: max(done, 1), total: max(done, 1), isWaiting: true)
        }
        // OK and a picked alternative need nothing more from the agent: their balloon leaves at once.
        let echoing = mine.last { decision in
            if decision.echo != nil { return true }
            switch decision.answer {
            case .redirect, .useRecommended: return true
            default: return false
            }
        }
        return echoing.map { DecisionSequence(shown: $0, position: max(done, 1), total: max(done, 1), isWaiting: false) }
    }

    /// The user's answer. With more questions of the agent waiting it goes to the core at once
    /// and the next one shows; the last one waits out the undo window first.
    func answer(_ decision: Decision, _ answer: Decision.Answer) {
        guard decisions.contains(where: { $0.id == decision.id && $0.state == .open && $0.answer == nil }),
              pendingAnswers[decision.agent] == nil else { return }
        answeredInRun[decision.agent, default: 0] += 1
        if decisions.contains(where: { $0.agent == decision.agent && $0.id != decision.id && $0.state == .open && $0.answer == nil }) {
            commit(decision.id, answer)
        } else {
            pendingAnswers[decision.agent] = PendingAnswer(decision: decision.id, answer: answer, secondsLeft: Self.undoSeconds)
            countDown(decision.agent, decision.id)
        }
    }

    /// Takes back the answer in its undo window: the question shows again.
    func undoAnswer(of agent: UUID) {
        guard pendingAnswers.removeValue(forKey: agent) != nil else { return }
        answeredInRun[agent] = (answeredInRun[agent] ?? 1) - 1
    }

    /// Ends the undo window now: the core hears the answer.
    func confirmAnswer(of agent: UUID) {
        guard let pending = pendingAnswers.removeValue(forKey: agent) else { return }
        commit(pending.decision, pending.answer)
    }

    /// Sends the answer and shows it as given before the core says so.
    private func commit(_ id: UUID, _ answer: Decision.Answer) {
        send(BoardSay.answerDecision(id, answer))
        guard let index = decisions.firstIndex(where: { $0.id == id }) else { return }
        decisions[index].answer = answer
    }

    /// The window lives here, not in a view: it closes whatever happens to the screen.
    private func countDown(_ agent: UUID, _ decision: UUID) {
        Task { @MainActor [weak self] in
            while let pending = self?.pendingAnswers[agent], pending.decision == decision {
                guard pending.secondsLeft > 0 else { self?.confirmAnswer(of: agent); return }
                try? await Task.sleep(nanoseconds: self?.undoTick ?? 0)
                guard self?.pendingAnswers[agent]?.decision == decision else { return }
                self?.pendingAnswers[agent]?.secondsLeft -= 1
            }
        }
    }

    /// After the core's list changed: a question that arrived during the undo window is just the
    /// next one, so the held answer goes now; one whose decision is gone is dropped.
    private func settleDecisions() {
        for (agent, pending) in pendingAnswers {
            if !decisions.contains(where: { $0.id == pending.decision && $0.state == .open && $0.answer == nil }) {
                pendingAnswers[agent] = nil
            } else if decisions.contains(where: { $0.agent == agent && $0.id != pending.decision && $0.state == .open && $0.answer == nil }) {
                confirmAnswer(of: agent)
            }
        }
        for agent in answeredInRun.keys where !decisions.contains(where: { $0.agent == agent }) { answeredInRun[agent] = nil }
    }

    // MARK: Terminals

    /// The card's session, mirroring the core's; attached on first use.
    func session(_ id: UUID) -> AgentSession {
        if let session = sessions[id] { return session }
        let session = AgentSession(cols: 80, rows: 24)
        sessions[id] = session
        if let client { attach(id, session, on: client) }
        return session
    }

    /// Mirrors the core's session as it is; one the core doesn't have stays empty and stopped,
    /// and nothing is created there just because the phone looked.
    private func attach(_ id: UUID, _ session: AgentSession, on client: CoreClient) {
        session.host(on: client, id: id)
        session.attach()
    }

    /// The card opened full screen: an agent the core has no session for starts, as on the
    /// Mac's board (`AgentStore.begin`); runners stay as they are (starting one is the
    /// developer's call; one the phone just added starts from `addRunner`). The size
    /// only matters for a session the core doesn't have yet.
    func open(_ id: UUID) {
        let card = cards.first { $0.id == id }
        _ = session(id)
        send(BoardSay.open(id, cols: Int((card?.frame.width ?? 640) / 8), rows: Int((card?.frame.height ?? 400) / 17),
                           start: card?.runner == nil))
    }

    /// Sends the agent's draft as its prompt, as the Mac's composer serializes it; a prompt the
    /// agent can't take comes back with `promptReturned`.
    func prompt(_ id: UUID, now: Bool = false) {
        guard let draft = drafts[id], !draft.isEmpty else { return }
        send(BoardSay.prompt(id, draft.serialized.trimmingCharacters(in: .whitespacesAndNewlines), now: now))
        drafts[id] = nil
        composerNotices[id] = nil
    }

    /// Every element on the agent's board but the agent itself, as the Mac's `mentionables`.
    func mentionables(for id: UUID) -> [BoardMention] {
        guard let worktree = cards.first(where: { $0.id == id })?.worktree else { return [] }
        let cards = cards(in: worktree).map { BoardMention(name: $0.name, type: $0.runner == nil ? "agent" : "runner", id: $0.id) }
        let notes = postIts.filter { $0.worktree == worktree }.map { BoardMention(name: $0.name, type: "postit", id: $0.id) }
        let pictures = media.filter { $0.worktree == worktree }.map { BoardMention(name: $0.name, type: $0.isVideo ? "video" : "image", id: $0.id) }
        let others = elements.filter { $0.worktree == worktree }.map { BoardMention(name: $0.name, type: $0.kind, id: $0.id) }
        return (cards + notes + pictures + others).filter { $0.id != id }
    }

    func type(_ bytes: [UInt8], to id: UUID) {
        guard !bytes.isEmpty else { return }
        sessions[id]?.send(bytes)
    }

    private func welcomed(_ service: Data) {
        guard let state = try? JSONDecoder().decode(BoardSnapshot.self, from: service) else { return }
        let raw = (try? JSONSerialization.jsonObject(with: service) as? [String: Any])?["cards"] as? [[String: Any]] ?? []
        rawCards = [:]
        for card in raw { if let id = (card["id"] as? String).flatMap(UUID.init) { rawCards[id] = card } }
        cards = state.cards
        lines = state.connections
        postIts = state.postIts ?? []
        media = state.images ?? []
        attention = state.attention ?? []
        decisions = state.decisions ?? []
        settleDecisions()
        elements = state.elements ?? []
        sketches = state.sketches ?? []
        imageGroups = state.imageGroups ?? []
        fileTrees = state.fileTrees ?? []
        chats = state.chats ?? []
        chatMessages = state.chatMessages ?? []
        chatTyping = state.chatTyping.map(Set.init)
        eventSources = state.eventSources ?? []
        runners = state.runners ?? RunnerReport()
        live = true
        BoardCache.save(cache, host: host.id)
    }

    /// One service frame from the core (internal for the tests).
    func serviced(_ data: Data) {
        if intentAnswered(data) { return }
        guard let update = try? JSONDecoder().decode(BoardUpdate.self, from: data) else { return }
        defer { saveSoon() }
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        func keepRaw(_ id: UUID) { rawCards[id] = (object?.values.first as? [String: Any])?["_0"] as? [String: Any] }
        func upsert<T: Identifiable>(_ item: T, in list: inout [T]) {
            if let index = list.firstIndex(where: { $0.id == item.id }) { list[index] = item } else { list.append(item) }
        }
        switch update {
        case .cardAdded(let card), .cardUpdated(let card):
            keepRaw(card.id)
            upsert(card, in: &cards)
        case .cardRemoved(let id):
            cards.removeAll { $0.id == id }
            rawCards[id] = nil
            sessions[id]?.onChange = nil
            sessions[id] = nil
            statuses[id] = nil
            (drafts[id], composerNotices[id], heldMessages[id]) = (nil, nil, nil)
        case .connections(let lines): self.lines = lines
        case .attention(let list):
            attention = list
            #if DEBUG
            for asked in list where !(asked.questions ?? []).isEmpty { DebugTerm.log("attention: \(asked.id) asks \(asked.questions!.map(\.question))") }
            #endif
        case .decisions(let list):
            let lingering = decisions.filter { old in old.state == .closed && !list.contains { $0.id == old.id } }
            decisions = lingering + list.filter { $0.state != .closed || $0.echo != nil }
            for closed in list where closed.state == .closed && closed.echo != nil {
                Task { [weak self, echoLinger] in
                    try? await Task.sleep(nanoseconds: echoLinger)
                    self?.decisions.removeAll { $0.id == closed.id }
                }
            }
            settleDecisions()
        case .postItAdded(let note), .postItUpdated(let note): upsert(note, in: &postIts)
        case .postItRemoved(let id): postIts.removeAll { $0.id == id }
        case .imageAdded(let item), .imageUpdated(let item): upsert(item, in: &media)
        case .imageRemoved(let id): media.removeAll { $0.id == id }
        case .elements(let list): elements = list
        case .imageGroups(let list): imageGroups = list
        case .sketch(let item): upsert(item, in: &sketches)
        case .sketchesRemoved(let ids): sketches.removeAll { ids.contains($0.id) }
        case .fileTreeAdded(let tree), .fileTreeUpdated(let tree): upsert(tree, in: &fileTrees)
        case .fileTreeRemoved(let id): fileTrees.removeAll { $0.id == id }
        case .chatAdded(let chat), .chatUpdated(let chat): upsert(chat, in: &chats)
        case .chatRemoved(let id):
            chats.removeAll { $0.id == id }
            chatMessages.removeAll { $0.chat == id }
        case .chatMessages(let list):
            let known = Set(chatMessages.map(\.id))
            chatMessages = (chatMessages + list.filter { !known.contains($0.id) }).sorted { $0.time < $1.time }
        case .chatCleared(let chat, let agent): chatMessages.removeAll { $0.chat == chat && $0.agent == agent }
        case .chatTyping(let list): chatTyping = Set(list)
        case .runners(let report): runners = report
        case .streamTicket(let card, let port, let token):
            let answer = port.flatMap { port in token.map { (port: port, token: $0) } }
            tickets.removeValue(forKey: card)?.values.forEach { $0.resume(returning: answer) }
        case .created(let request, let path, let error):
            makingLine = nil
            making.removeValue(forKey: request)?.resume(returning: (path, error))
        case .progress(let id, let progress):
            if making[id] != nil, let line = progress.line { makingLine = line }
        case .held(let id, let count):
            heldMessages[id] = count == 0 ? nil : count
        case .working(let id, let working):
            if working { workingAgents.insert(id) } else { workingAgents.remove(id) }
        case .promptReturned(let id, let text, let reason):
            drafts[id, default: ComposerDraft()].restore(text)
            composerNotices[id] = "Not sent: \(reason)."
        }
    }
}

/// What a host link does as the app goes to the background and comes back, and when a drop
/// shows. A link the user saw connected reconnects behind the board it shows; its failure only
/// shows once `grace` passed without a channel.
struct LinkLifecycle: Equatable {
    enum Action: Equatable {
        /// Nothing changes, on screen or on the wire.
        case keep
        /// Opens the channel again; a board shown connected stays so meanwhile.
        case reconnect
        /// Closes the channel: iOS stopped lending the app background time.
        case close
        /// The channel is down and the user sees it.
        case showFailure
    }

    static let grace: TimeInterval = 8
    /// In the background: channels stay open, and one that drops waits for the return.
    private(set) var asleep = false
    /// The user sees the link connected: it was, and any drop since is within the grace.
    private(set) var shown = false
    /// When the quiet reconnect began; nil while the channel is up or its failure shows.
    private(set) var downSince: Date?

    mutating func opened() { (shown, downSince) = (true, nil) }

    /// Trust withdrawn or the link let go: whatever happens next shows as it is.
    mutating func lost() { (shown, downSince) = (false, nil) }

    mutating func background() -> Action {
        asleep = true
        return .keep
    }

    func expired() -> Action { asleep ? .close : .keep }

    mutating func foreground(alive: Bool, at now: Date) -> Action {
        asleep = false
        if alive { return .keep }
        // The grace counts from the return, not from a drop while the app slept.
        if shown { downSince = now }
        return .reconnect
    }

    mutating func dropped(at now: Date) -> Action {
        guard shown else { return .showFailure }
        if asleep { return .keep }
        if downSince == nil { downSince = now }
        return check(at: now)
    }

    /// Still within the grace: try again; past it: the failure shows.
    mutating func check(at now: Date) -> Action {
        guard let since = downSince else { return shown ? .keep : .showFailure }
        guard now.timeIntervalSince(since) >= Self.grace else { return .reconnect }
        lost()
        return .showFailure
    }
}

extension BoardCache {
    /// A cache saved before the newer lists exists without them.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cards = try c.decode([Card].self, forKey: .cards)
        lines = try c.decode([Line].self, forKey: .lines)
        postIts = try c.decode([PostIt].self, forKey: .postIts)
        media = try c.decode([Media].self, forKey: .media)
        elements = try c.decode([Element].self, forKey: .elements)
        statuses = try c.decode([UUID: SessionStatus].self, forKey: .statuses)
        sketches = try c.decodeIfPresent([SketchItem].self, forKey: .sketches) ?? []
        imageGroups = try c.decodeIfPresent([ImageGroup].self, forKey: .imageGroups) ?? []
        fileTrees = try c.decodeIfPresent([FileTreeRecord].self, forKey: .fileTrees) ?? []
        eventSources = try c.decodeIfPresent([EventSourceRecord].self, forKey: .eventSources) ?? []
    }
}

/// A host's board as last seen: cards, lines, post-its, picture and video records (no file
/// bytes), elements and statuses, in Application Support/Boards/<host>.json.
struct BoardCache: Codable, Equatable {
    var cards: [Card] = []
    var lines: [Line] = []
    var postIts: [PostIt] = []
    var media: [Media] = []
    var elements: [Element] = []
    var statuses: [UUID: SessionStatus] = [:]
    var sketches: [SketchItem] = []
    var imageGroups: [ImageGroup] = []
    var fileTrees: [FileTreeRecord] = []
    var eventSources: [EventSourceRecord] = []

    private static func file(_ host: String) -> URL {
        let folder = Stored.url("Boards")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(host.lowercased() + ".json")
    }

    static func load(host: String) -> BoardCache? { (try? Data(contentsOf: file(host))).flatMap { try? JSONDecoder().decode(BoardCache.self, from: $0) } }

    static func save(_ cache: BoardCache, host: String) { try? JSONEncoder().encode(cache).write(to: file(host), options: .atomic) }
}
