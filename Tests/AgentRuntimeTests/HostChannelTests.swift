import CryptoKit
import Foundation
import Testing
@testable import AgentRuntime

/// A board's channel to a host, end to end: the real account server run locally (`server/`),
/// the Rust host's line and door (`core/crates/host`), and this build's `HostChannel`, over
/// Tailscale: the host admits only Tailscale sources, so this Mac must be on a tailnet. Needs
/// node, the server's packages (`npm install` in `server/`) and the example built
/// (`cargo build -p host --example relay` in `core/`):
/// `AGENTBOARD_HOST_E2E=1 swift test --filter HostChannelTests`.
struct HostChannelTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTBOARD_HOST_E2E"] == "1"))
    func aBoardReachesAHostsCoreAndPorts() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let server = root.appendingPathComponent("server")
        let wrangler = server.appendingPathComponent("node_modules/.bin/wrangler").path
        // wrangler refuses to start without the assets folder, which only a release fills.
        try FileManager.default.createDirectory(at: server.appendingPathComponent("public"), withIntermediateDirectories: true)
        let relayPath = ProcessInfo.processInfo.environment["AGENTBOARD_HOST_RELAY"] ?? root.appendingPathComponent("core/target/debug/examples/relay").path
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("abhost-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var running: [Process] = []
        defer {
            for process in running where process.isRunning { process.terminate() }
            try? FileManager.default.removeItem(at: folder)
        }

        func launch(_ executable: String, _ arguments: [String], environment: [String: String] = [:]) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.currentDirectoryURL = server
            // No prompts and no usage reports from wrangler.
            process.environment = ProcessInfo.processInfo.environment.merging(["CI": "1", "WRANGLER_SEND_METRICS": "false"]) { $1 }.merging(environment) { $1 }
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            return process
        }
        func run(_ arguments: [String]) throws {
            let process = try launch(wrangler, arguments)
            process.waitUntilExit()
            try #require(process.terminationStatus == 0, "wrangler \(arguments.joined(separator: " "))")
        }

        // The account server, with an account and a signed-in session put straight in its database.
        let state = folder.appendingPathComponent("state").path
        let token = "e2e-\(UUID().uuidString)"
        // The host's own session, as `agentboard login` gets it: the server keeps boards' and hosts' apart.
        let host = UUID(), hostToken = "e2e-host-\(UUID().uuidString)"
        let hash = { (token: String) in SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined() }
        let tokenHash = hash(token), made = Int(Date().timeIntervalSince1970)
        try run(["d1", "migrations", "apply", "agentboard-account", "--local", "--persist-to", state])
        try run(["d1", "execute", "agentboard-account", "--local", "--persist-to", state, "--command",
                 "INSERT INTO accounts (id, login) VALUES (1, 'tester'); INSERT INTO sessions (token_hash, account_id, created_at) VALUES ('\(tokenHash)', 1, \(made)); INSERT INTO sessions (token_hash, account_id, created_at, host_id) VALUES ('\(hash(hostToken))', 1, \(made), '\(host.uuidString.lowercased())');"])
        let port = try freePort()
        running.append(try launch(wrangler, ["dev", "--local", "--ip", "127.0.0.1", "--port", "\(port)", "--inspector-port", "\(try freePort())", "--persist-to", state]))
        let address = try #require(URL(string: "http://127.0.0.1:\(port)"))
        try #require(eventually(60) { (try? String(contentsOf: address, encoding: .utf8)) == "ok" }, "the account server starts")

        // The host: its identity and token as `agentboard login` leaves them, an echo in place of
        // its core, and an echo on a loopback port in place of what a runner serves.
        let identity = Curve25519.Signing.PrivateKey()
        let config = ["id": host.uuidString.lowercased(), "key": identity.rawRepresentation.base64EncodedString(), "name": "e2e host", "token": hostToken]
        try JSONSerialization.data(withJSONObject: config).write(to: folder.appendingPathComponent("host.json"))
        // The board the host already trusts.
        let board = HostChannel.Board(key: Curve25519.Signing.PrivateKey(), name: "e2e board")
        let trusted = ["trusted": [["key": board.key.publicKey.rawRepresentation.base64EncodedString(), "name": "e2e board", "added": 0]], "pending": []]
        try JSONSerialization.data(withJSONObject: trusted).write(to: folder.appendingPathComponent("boards.json"))
        let corePath = folder.appendingPathComponent("core.sock").path
        let coreListener = try echoServer(unixPath: corePath)
        let (tcpListener, tcpPort) = try echoServer()
        defer {
            close(coreListener)
            close(tcpListener)
        }
        running.append(try launch(relayPath, [corePath], environment: ["AGENTBOARD_HOME": folder.path, "AGENTBOARD_SERVER": address.absoluteString]))

        let hostKey = identity.publicKey.rawRepresentation
        var opened: Int32?
        var said = HostChannel.Opened.failed
        // Until the host registered where it may be reached and its line is up.
        try #require(eventually(30) {
            said = HostChannel.open(server: address, token: token, host: record(of: host, at: address, token: token), hostKey: hostKey, board: board)
            opened = said.channel
            return opened != nil
        }, "the host comes online and trusts the board: \(said)")
        let core = try #require(opened)
        defer { close(core) }

        try #require(echoes(Array("hello".utf8), on: core))
        // Larger than five chunks, in one write.
        let large = (0..<300 * 1024).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        try #require(echoes(large, on: core))
        try #require(echoes(Array("again".utf8), on: core))

        let tcp = try #require(HostChannel.open(server: address, token: token, host: record(of: host, at: address, token: token), hostKey: hostKey, board: board, carrying: .tcp(port: tcpPort)).channel)
        defer { close(tcp) }
        try #require(echoes(Array("GET / HTTP/1.1\r\n\r\n".utf8), on: tcp))
        try #require(echoes(large, on: tcp))
        // The first channel is still its own stream.
        try #require(echoes(Array("core".utf8), on: core))

        // A port nothing listens on: the channel opens (the host proved itself) and then ends.
        let closedPort = try freePort()
        let refused = try #require(HostChannel.open(server: address, token: token, host: record(of: host, at: address, token: token), hostKey: hostKey, board: board, carrying: .tcp(port: closedPort)).channel)
        defer { close(refused) }
        var byte: UInt8 = 0
        setTimeout(refused, seconds: 20)
        #expect(read(refused, &byte, 1) == 0, "a channel to a closed port ends")

        // Another key than the one the host registered: not this host.
        let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        #expect(HostChannel.open(server: address, token: token, host: record(of: host, at: address, token: token), hostKey: other, board: board) == .failed)
        #expect(HostChannel.open(server: address, token: token, host: record(of: host, at: address, token: token), hostKey: other, board: board, carrying: .tcp(port: tcpPort)) == .failed)

        // A board the host doesn't know waits, and is told how many it trusts; the trusted one sees it asking and lets it in.
        let stranger = HostChannel.Board(key: Curve25519.Signing.PrivateKey(), name: "stranger")
        #expect(HostChannel.open(server: address, token: token, host: record(of: host, at: address, token: token), hostKey: hostKey, board: stranger) == .pending(trusted: 1))
        func ask(_ request: String) throws -> [String: Any] {
            let boards = try #require(HostChannel.open(server: address, token: token, host: record(of: host, at: address, token: token), hostKey: hostKey, board: board, carrying: .boards).channel)
            defer { close(boards) }
            setTimeout(boards, seconds: 20)
            #expect(write(boards, request + "\n", request.utf8.count + 1) == request.utf8.count + 1)
            var answer = Data(), buffer = [UInt8](repeating: 0, count: 4096)
            while answer.last != 10 {
                let count = read(boards, &buffer, buffer.count)
                try #require(count > 0, "the host answers \(request)")
                answer.append(contentsOf: buffer[..<count])
            }
            return try #require(try JSONSerialization.jsonObject(with: answer) as? [String: Any])
        }
        let strangerKey = stranger.key.publicKey.rawRepresentation.base64EncodedString()
        #expect(((try ask(#"{"list":{}}"#)["pending"] as? [[String: Any]]) ?? []).contains { $0["key"] as? String == strangerKey && $0["name"] as? String == "stranger" })
        #expect(try ask(#"{"trust":{"key":"\#(strangerKey)"}}"#)["ok"] as? Bool == true)
        let admitted = try #require(HostChannel.open(server: address, token: token, host: record(of: host, at: address, token: token), hostKey: hostKey, board: stranger).channel)
        close(admitted)
        #expect(try ask(#"{"forget":{"key":"\#(strangerKey)"}}"#)["ok"] as? Bool == true)
        #expect(HostChannel.open(server: address, token: token, host: record(of: host, at: address, token: token), hostKey: hostKey, board: stranger) == .pending(trusted: 1))
    }

    /// This Mac as a host, as a phone reaches it: the account server run locally, `agentboard
    /// relay` (`cargo build -p agentboard` in `core/`) and this build's Swift core
    /// (`swift build --product AgentBoardCore`), on a data folder of their own. A new board
    /// waits; once trusted, its channel says hello to the Swift core and is welcomed. On a tailnet, as above.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTBOARD_HOST_E2E"] == "1"))
    func aBoardReachesThisMacsCoreOnceApproved() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let server = root.appendingPathComponent("server")
        let wrangler = server.appendingPathComponent("node_modules/.bin/wrangler").path
        // wrangler refuses to start without the assets folder, which only a release fills.
        try FileManager.default.createDirectory(at: server.appendingPathComponent("public"), withIntermediateDirectories: true)
        let agentboard = root.appendingPathComponent("core/target/debug/agentboard").path
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("abmac-\(UUID().uuidString.prefix(8))")
        let data = folder.appendingPathComponent("data"), hostFolder = data.appendingPathComponent("host")
        try FileManager.default.createDirectory(at: hostFolder, withIntermediateDirectories: true)
        var running: [Process] = []
        defer {
            for process in running where process.isRunning { process.terminate() }
            try? FileManager.default.removeItem(at: folder)
        }
        func launch(_ executable: String, _ arguments: [String], environment: [String: String] = [:]) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.currentDirectoryURL = server
            process.environment = ProcessInfo.processInfo.environment.merging(["CI": "1", "WRANGLER_SEND_METRICS": "false"]) { $1 }.merging(environment) { $1 }
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            return process
        }
        func run(_ executable: String, _ arguments: [String], environment: [String: String] = [:]) throws {
            let process = try launch(executable, arguments, environment: environment)
            process.waitUntilExit()
            try #require(process.terminationStatus == 0, "\(executable) \(arguments.joined(separator: " "))")
        }

        let state = folder.appendingPathComponent("state").path
        let token = "e2e-\(UUID().uuidString)"
        let host = UUID(), hostToken = "e2e-host-\(UUID().uuidString)"
        let hash = { (token: String) in SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined() }
        let made = Int(Date().timeIntervalSince1970)
        try run(wrangler, ["d1", "migrations", "apply", "agentboard-account", "--local", "--persist-to", state])
        try run(wrangler, ["d1", "execute", "agentboard-account", "--local", "--persist-to", state, "--command",
                           "INSERT INTO accounts (id, login) VALUES (1, 'tester'); INSERT INTO sessions (token_hash, account_id, created_at) VALUES ('\(hash(token))', 1, \(made)); INSERT INTO sessions (token_hash, account_id, created_at, host_id) VALUES ('\(hash(hostToken))', 1, \(made), '\(host.uuidString.lowercased())');"])
        let port = try freePort()
        running.append(try launch(wrangler, ["dev", "--local", "--ip", "127.0.0.1", "--port", "\(port)", "--inspector-port", "\(try freePort())", "--persist-to", state]))
        let address = try #require(URL(string: "http://127.0.0.1:\(port)"))
        try #require(eventually(60) { (try? String(contentsOf: address, encoding: .utf8)) == "ok" }, "the account server starts")

        // The Mac's host as the relay's own sign-in leaves it; no board trusted, no first-use window.
        let identity = Curve25519.Signing.PrivateKey()
        let config = ["id": host.uuidString.lowercased(), "key": identity.rawRepresentation.base64EncodedString(), "name": "e2e mac", "token": hostToken]
        try JSONSerialization.data(withJSONObject: config).write(to: hostFolder.appendingPathComponent("host.json"))
        let socket = folder.appendingPathComponent("core.sock").path
        let core = root.appendingPathComponent(".build/debug/AgentBoardCore").path
        running.append(try launch(core, [], environment: ["AGENTBOARD_HOME": data.path, "AGENTBOARD_CORE_SOCKET": socket]))
        try #require(eventually(10) { FileManager.default.fileExists(atPath: socket) }, "the Swift core listens")
        running.append(try launch(agentboard, ["relay", "--core", socket], environment: ["AGENTBOARD_HOME": data.path, "AGENTBOARD_SERVER": address.absoluteString]))

        let hostKey = identity.publicKey.rawRepresentation
        let phone = HostChannel.Board(key: Curve25519.Signing.PrivateKey(), name: "e2e phone")
        var said = HostChannel.Opened.failed
        try #require(eventually(30) {
            said = HostChannel.open(server: address, token: token, host: record(of: host, at: address, token: token), hostKey: hostKey, board: phone)
            return said != .failed
        }, "the Mac comes online")
        #expect(said == .pending(trusted: 0))
        #expect(HostChannel.open(server: address, token: token, host: record(of: host, at: address, token: token), hostKey: hostKey, board: phone, carrying: .tcp(port: port)) == .pending(trusted: 0))

        // Approved as the app does it: `agentboard trust` on the host's folder.
        try run(agentboard, ["trust", phone.key.publicKey.rawRepresentation.base64EncodedString()], environment: ["AGENTBOARD_HOME": hostFolder.path])
        let channel = try #require(HostChannel.open(server: address, token: token, host: record(of: host, at: address, token: token), hostKey: hostKey, board: phone).channel)
        let client = try CoreClient.open(on: channel).get()
        #expect(client.version == CoreProtocol.version)
        client.disconnect()
    }

    private struct Listed: Decodable { var paths: [String: HostPath]? }

    /// `host` as the server lists it: where it registered it may be reached, empty until it did.
    private func record(of host: UUID, at server: URL, token: String) -> HostRecord {
        var hosts = URLRequest(url: server.appendingPathComponent("v1/hosts"))
        hosts.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let listed = (try? fetch(hosts)).flatMap { try? JSONDecoder().decode([Listed].self, from: $0) }
        return HostRecord(id: host, paths: listed?.first?.paths ?? [:])
    }

    private func fetch(_ request: URLRequest) throws -> Data {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var body: Data?
        URLSession.shared.dataTask(with: request) { data, _, _ in
            body = data
            done.signal()
        }.resume()
        done.wait()
        return try #require(body)
    }

    private func eventually(_ seconds: Double, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return false
    }

    private func setTimeout(_ fd: Int32, seconds: Int) {
        var time = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Writes `bytes` and reads as many back, concurrently as a terminal would; true when they match.
    private func echoes(_ bytes: [UInt8], on fd: Int32) -> Bool {
        setTimeout(fd, seconds: 20)
        let writer = Thread {
            var offset = 0
            while offset < bytes.count {
                let count = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                guard count > 0 else { return }
                offset += count
            }
        }
        writer.start()
        var back: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while back.count < bytes.count {
            let count = read(fd, &buffer, buffer.count)
            guard count > 0 else { return false }
            back.append(contentsOf: buffer[..<count])
        }
        return back == bytes
    }

    private func freePort() throws -> UInt16 {
        let (listener, port) = try echoServer(serving: false)
        close(listener)
        return port
    }

    /// An echo on a loopback TCP port the system picks.
    private func echoServer(serving: Bool = true) throws -> (Int32, UInt16) {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, length) == 0 && getsockname(listener, $0, &length) == 0 }
        }
        try #require(bound && listen(listener, 16) == 0)
        if serving { echo(listener) }
        return (listener, UInt16(bigEndian: address.sin_port))
    }

    /// An echo on a Unix socket, standing for the core.
    private func echoServer(unixPath: String) throws -> Int32 {
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        try #require(unixPath.utf8.count < MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: unixPath.utf8) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 }
        }
        try #require(bound && listen(listener, 16) == 0)
        echo(listener)
        return listener
    }

    private func echo(_ listener: Int32) {
        Thread.detachNewThread {
            while true {
                let connection = accept(listener, nil, nil)
                guard connection >= 0 else { return }
                Thread.detachNewThread {
                    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                    while true {
                        let count = read(connection, &buffer, buffer.count)
                        guard count > 0 else { break }
                        var offset = 0
                        while offset < count {
                            let written = buffer[offset..<count].withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
                            guard written > 0 else { break }
                            offset += written
                        }
                    }
                    close(connection)
                }
            }
        }
    }
}
