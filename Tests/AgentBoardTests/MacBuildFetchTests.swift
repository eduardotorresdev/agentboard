import Foundation
import Orchestration
import Testing
@testable import AgentBoard

struct MacBuildFetchTests {
    @Test func anIpaOnlyOnTheMacEndsUpInTheCallersWorktree() async throws {
        let mac = FileManager.default.temporaryDirectory.appendingPathComponent("mac-build-fetch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: mac) }
        let ipa = mac.appendingPathComponent("App.ipa")
        try Data("ipa".utf8).write(to: ipa)
        let artifacts = #"[{"id":"s1/App.ipa","kind":"ipa","path":"\#(ipa.path)","size":3},{"id":"b1/App.xcarchive","kind":"archive","path":"\#(mac.path)/App.xcarchive","size":0}]"#
        let answer = IntentResult(artifacts: try JSONDecoder().decode([BuildArtifact].self, from: Data(artifacts.utf8)))
        var written: [String: Data] = [:]
        let fetched = await MacBuildTools.fetch(answer, into: "/host/worktree") { data, path in
            written[path] = data
            return true
        }
        #expect(written == ["/host/worktree/.build-mac/s1/App.ipa": Data("ipa".utf8)])
        #expect(fetched.artifacts?.map(\.path) == ["/host/worktree/.build-mac/s1/App.ipa", mac.path + "/App.xcarchive"])
    }

    @Test @MainActor func statusShowsOnlyTheEndOfAHugeLog() {
        let lines = (0..<200).map { "line \($0) " + String(repeating: "x", count: 300) }
        let shown = MacBuildTools.tail(lines)
        #expect(shown.count == MacBuildTools.statusCharacters + 1)
        #expect(shown.hasPrefix("…") && shown.hasSuffix(lines.last!))
        #expect(MacBuildTools.tail(["a", "b"]) == "a\nb")
    }
}
