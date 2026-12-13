import Foundation
import Orchestration
import Testing
@testable import AgentBoard

struct MacBuildFetchTests {
    @Test func anIpaOnlyOnTheMacEndsUpInTheCallersWorktree() async throws {
        let mac = FileManager.default.temporaryDirectory.appendingPathComponent("mac-build-fetch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: mac) }
        let outputs = mac.appendingPathComponent("build-outputs")
        try FileManager.default.createDirectory(at: outputs.appendingPathComponent("s1"), withIntermediateDirectories: true)
        let ipa = outputs.appendingPathComponent("s1/App.ipa")
        try Data("ipa".utf8).write(to: ipa)
        let artifacts = #"[{"id":"s1/App.ipa","kind":"ipa","path":"\#(ipa.path)","size":3},{"id":"b1/App.xcarchive","kind":"archive","path":"\#(mac.path)/App.xcarchive","size":0}]"#
        let answer = IntentResult(artifacts: try JSONDecoder().decode([BuildArtifact].self, from: Data(artifacts.utf8)))
        var written: [String: Data] = [:]
        let fetched = await MacBuildTools.fetch(answer, into: "/host/worktree", outputs: outputs) { data, path in
            written[path] = data
            return true
        }
        #expect(written == ["/host/worktree/.build-mac/s1/App.ipa": Data("ipa".utf8)])
        #expect(fetched.artifacts?.map(\.path) == ["/host/worktree/.build-mac/s1/App.ipa", mac.path + "/App.xcarchive"])
    }

    @Test func anArtifactIsReadOnlyWhereItReallyLiesUnderTheBuildOutputs() async throws {
        let mac = FileManager.default.temporaryDirectory.appendingPathComponent("mac-build-fetch-\(UUID().uuidString)")
        let manager = FileManager.default
        let outputs = mac.appendingPathComponent("build-outputs")
        try manager.createDirectory(at: outputs.appendingPathComponent("b1/attachments"), withIntermediateDirectories: true)
        try manager.createDirectory(at: mac.appendingPathComponent("secrets"), withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: mac) }
        let secret = mac.appendingPathComponent("secrets/key.p8")
        try Data("secret".utf8).write(to: secret)
        let shot = outputs.appendingPathComponent("b1/attachments/real.png")
        try Data("png".utf8).write(to: shot)
        // A link to the secret, and a folder link the secret is reached through.
        try manager.createSymbolicLink(atPath: outputs.appendingPathComponent("b1/attachments/x.png").path, withDestinationPath: secret.path)
        try manager.createSymbolicLink(atPath: outputs.appendingPathComponent("b1/out").path, withDestinationPath: mac.appendingPathComponent("secrets").path)

        let real = try #require(MacBuildTools.artifactFile(shot.path, outputs: outputs))
        #expect(try Data(contentsOf: URL(fileURLWithPath: real)) == Data("png".utf8))
        #expect(MacBuildTools.artifactFile(outputs.path + "/b1/attachments/x.png", outputs: outputs) == nil)
        #expect(MacBuildTools.artifactFile(outputs.path + "/b1/out/key.p8", outputs: outputs) == nil)
        #expect(MacBuildTools.artifactFile(outputs.path + "/b1/../../secrets/key.p8", outputs: outputs) == nil)
        #expect(MacBuildTools.artifactFile(secret.path, outputs: outputs) == nil)

        let artifacts = #"[{"id":"b1/x.png","kind":"screenshot","path":"\#(outputs.path)/b1/attachments/x.png","size":6}]"#
        let answer = IntentResult(artifacts: try JSONDecoder().decode([BuildArtifact].self, from: Data(artifacts.utf8)))
        var written: [String: Data] = [:]
        _ = await MacBuildTools.fetch(answer, into: "/host/worktree", outputs: outputs) { data, path in
            written[path] = data
            return true
        }
        #expect(written.isEmpty)
    }

    @Test @MainActor func statusShowsOnlyTheEndOfAHugeLog() {
        let lines = (0..<200).map { "line \($0) " + String(repeating: "x", count: 300) }
        let shown = MacBuildTools.tail(lines)
        #expect(shown.count == MacBuildTools.statusCharacters + 1)
        #expect(shown.hasPrefix("…") && shown.hasSuffix(lines.last!))
        #expect(MacBuildTools.tail(["a", "b"]) == "a\nb")
    }

    @Test @MainActor func buildArgumentsTakeTheOwnerFromTheStoreNotTheAgent() {
        let host = UUID(uuidString: "335281A9-9D21-4878-A39F-5672160334D9")!
        let sent: [String: Any] = ["scheme": "App", "action": "test", "owner": "local", "device": "8E2C1A40-5B7D-4C3E-9F10-2A6B7C8D9E0F", "slot": 3]
        let remote = MacBuildTools.arguments(sent, id: "b1", remote: "r", state: "s", scheme: "App", host: host)
        #expect(remote.owner == "335281a9-9d21-4878-a39f-5672160334d9")
        #expect(remote.device == nil && remote.slot == nil)
        #expect(remote.action == "test" && remote.scheme == "App")
        let mine = MacBuildTools.arguments(["owner": host.uuidString], id: "b1", remote: "r", state: "s", scheme: "App", host: nil)
        #expect(mine.owner == "local")
    }

    @Test @MainActor func signArgumentsTakeTheOwnerFromTheStoreNotTheAgent() {
        let host = UUID(uuidString: "335281A9-9D21-4878-A39F-5672160334D9")!
        let remote = MacBuildTools.signArguments(["owner": "local", "method": "ad-hoc"], id: "s1", archive: "b1", key: nil, host: host)
        #expect(remote.owner == "335281a9-9d21-4878-a39f-5672160334d9")
        #expect(remote.archive == "b1" && remote.method == "ad-hoc")
        let mine = MacBuildTools.signArguments(["owner": host.uuidString], id: "s1", archive: "b1", key: nil, host: nil)
        #expect(mine.owner == "local" && mine.method == "app-store")
    }
}
