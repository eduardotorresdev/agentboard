import AgentRuntime
import Foundation
import TestEnvironment

/// The Rust core (`core/`) run as its own process on a socket of its own, for tests that need a
/// core to talk to. Its data folder and its user's home are temporary folders. Needs its binary
/// (`RustCore.binary`); tests that use it are `.enabled(if: RustCore.binary != nil)`.
final class RustCore: @unchecked Sendable {
    /// `AGENTBOARD_RUST_CORE`, else the repository's helper build, a debug build of `core/`, or the installed app's.
    static let binary: String? = {
        _ = testEnvironmentHome()
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let candidates: [String?] = [ProcessInfo.processInfo.environment["AGENTBOARD_RUST_CORE"],
                          repo.appendingPathComponent(".build/Helpers/agentboard").path,
                          repo.appendingPathComponent("core/target/debug/agentboard").path,
                          "/Applications/AgentBoard.app/Contents/Helpers/agentboard"]
        return candidates.compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    let socket = NSTemporaryDirectory() + "abrust-\(UUID().uuidString.prefix(8)).sock"
    /// The core's data folder (`AGENTBOARD_HOME`).
    let data: URL
    /// The home of the user the core runs as (`HOME`).
    let home: URL
    private let process = Process()

    private let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("abrustcore-\(UUID().uuidString.prefix(8))")

    /// Starts the core and waits for it to listen.
    init() throws {
        let binary = try { () throws -> String in
            guard let binary = Self.binary else { throw CocoaError(.fileNoSuchFile) }
            return binary
        }()
        data = root.appendingPathComponent("data")
        home = root.appendingPathComponent("home")
        for folder in [data, home] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["core", "--socket", socket]
        process.environment = ProcessInfo.processInfo.environment.merging(["AGENTBOARD_HOME": data.path, "HOME": home.path]) { $1 }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if let probe = try? CoreClient.open(socketPath: socket, timeout: 3).get() {
                probe.disconnect()
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        stop()
        throw CocoaError(.fileReadUnknown)
    }

    /// What a store's `connect` does.
    func connect() -> Result<CoreClient, CoreClient.Failure> { CoreClient.open(socketPath: socket, timeout: 10) }

    var isRunning: Bool { process.isRunning }

    /// Stops the core and removes its socket and its folders.
    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        unlink(socket)
        unlink(socket + ".lock")
        try? FileManager.default.removeItem(at: root)
    }
}
