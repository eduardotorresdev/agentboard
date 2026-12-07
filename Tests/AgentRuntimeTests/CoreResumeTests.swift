import Foundation
import Testing
@testable import AgentRuntime

private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(10)
    while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
}

/// Protocol 12's liveness and resuming (docs/bus.md step 4).
struct CoreResumeTests {
    private let path = NSTemporaryDirectory() + "abresume-\(UUID().uuidString.prefix(8)).sock"

    @Test func aSilentLineIsDeclaredDead() async throws {
        let server = CoreServer(socketPath: path, idleTimeout: 60)
        try server.start()
        defer { server.stop(); unlink(path) }
        let board = try #require(CoreClient.connect(socketPath: path, timeout: 3))
        let now = Locked(MonotonicClock.now())
        board.clock = { now.withLock { $0 } }
        now.withLock { $0 += Liveness.quiet - 1 }
        board.checkLiveness()
        #expect(board.isConnected)
        now.withLock { $0 += Liveness.dead }
        board.checkLiveness()
        try await waitUntil { !board.isConnected }
        #expect(!board.isConnected)
        #expect(board.canResume)

        var liveness = Liveness(now: 0)
        #expect(liveness.tick(9) == .none)
        #expect(liveness.tick(10) == .ping)
        #expect(liveness.tick(15) == .none)
        #expect(liveness.tick(25) == .dead)
    }

    /// Events sent while the board was away come once it resumes, none lost and none twice.
    @Test func resumingLosesNoEventAndAppliesNoneTwice() async throws {
        let server = CoreServer(socketPath: path, idleTimeout: 60)
        try server.start()
        defer { server.stop(); unlink(path) }
        let opener = try #require(CoreClient.connect(socketPath: path, timeout: 3))
        let watcher = try #require(CoreClient.connect(socketPath: path, timeout: 3))
        let seen = Locked<[AgentSession.State]>([])
        watcher.onStatus = { _, status in seen.withLock { $0.append(status.state) } }
        watcher.subscribeToStatuses()
        let id = UUID()
        let session = AgentSession(cols: 40, rows: 6)
        session.host(on: opener, id: id)
        // A session is running from its first output, so it prints before waiting for input.
        session.start(LaunchSpec(executable: "/bin/sh", arguments: ["-c", "echo ready; read line; exit 4"],
                                 environment: ["PATH": "/usr/bin:/bin"], directory: NSTemporaryDirectory()))
        try await waitUntil { watcher.known[id]?.state == .running }

        watcher.dropLine()
        try await waitUntil { !watcher.isConnected }
        session.send(Array("go\r".utf8))
        try await waitUntil { opener.known[id]?.state == .exited }

        let resumed = CoreClient.$resuming.withValue(watcher) { CoreClient.connect(socketPath: path, timeout: 3) }
        #expect(resumed === watcher)
        #expect(watcher.resumed)
        try await waitUntil { watcher.known[id]?.state == .exited }
        // `known` is updated before `onStatus` runs: wait for the callback, then give a duplicate time to show.
        try await waitUntil { seen.withLock { $0.contains(.exited) } }
        try await Task.sleep(for: .milliseconds(200))
        #expect(watcher.known[id]?.exitCode == 4)
        #expect(seen.withLock { $0.filter { $0 == .exited }.count } == 1)
        #expect(seen.withLock { $0.filter { $0 == .running }.count } == 1)
    }

    /// A `run` sent again with the same call id is answered again, and the program runs once.
    @Test func aResentRequestIsAnsweredIdempotently() async throws {
        let server = CoreServer(socketPath: path, idleTimeout: 60)
        try server.start()
        defer { server.stop(); unlink(path) }
        let file = NSTemporaryDirectory() + "abresume-\(UUID().uuidString).txt"
        defer { unlink(file) }
        let socket = CoreSocket(fd: try UnixSocket.connect(to: path), queue: DispatchQueue(label: "resume-board"))
        let ran = Locked<[CoreEvent]>([])
        let welcomed = Locked(false)
        socket.onFrame = { kind, payload in
            // Protocol 13: bus frames follow a welcome with `lineKey`, both ways (as `CoreClient` does).
            if kind == .control, case .welcome(_, _, _, _, _, _, let lineKey)? = try? JSONDecoder().decode(CoreEvent.self, from: Data(payload)) {
                if lineKey != nil { socket.upgrade(background: false) }
                return welcomed.withLock { $0 = true }
            }
            guard kind == .sequenced, let (_, inner, body) = Journal.unwrap(payload), inner == .control,
                  let event = try? JSONDecoder().decode(CoreEvent.self, from: Data(body)), case .ran = event else { return }
            ran.withLock { $0.append(event) }
        }
        socket.start()
        socket.send(CoreRequest.hello(version: CoreProtocol.version, oldest: CoreProtocol.oldest))
        try await waitUntil { welcomed.withLock { $0 } }
        let call = UUID()
        let run = CoreRequest.run(call: call, executable: "/bin/sh", arguments: ["-c", "echo x >> '\(file)'; echo done"], directory: nil, input: nil)
        socket.send(run)
        try await waitUntil { ran.withLock { $0.count == 1 } }
        socket.send(run)
        try await waitUntil { ran.withLock { $0.count == 2 } }
        let answers = ran.withLock { $0 }
        #expect(answers.count == 2)
        for case .ran(let answered, let status, let output, _) in answers {
            #expect(answered == call && status == 0 && output == Data("done\n".utf8))
        }
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "x\n")
        socket.close()
    }
}
