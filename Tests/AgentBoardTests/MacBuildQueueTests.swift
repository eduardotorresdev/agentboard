import Foundation
import Testing
@testable import AgentBoard

struct MacBuildQueueTests {
    private let agent = UUID()

    private func queue(perRepository: Bool = false, parallel: Int = 1) -> MacBuildQueue {
        MacBuildQueue { MacBuildSettings(acceptRemote: true, perRepository: perRepository, parallel: parallel, allowSigning: true) }
    }

    @Test func perMachineLimitWaitsInOrder() {
        let queue = queue(parallel: 2)
        #expect(queue.enqueue("a", lane: .build(remote: "r1"), caller: agent).map(\.id) == ["a"])
        #expect(queue.enqueue("b", lane: .build(remote: "r2"), caller: agent).map(\.id) == ["b"])
        #expect(queue.enqueue("c", lane: .build(remote: "r1"), caller: agent).isEmpty)
        #expect(queue.position(of: "c") == 1)
        #expect(queue.finish("b").map(\.id) == ["c"])
        // Two of one repository never share a slot.
        #expect(Set(queue.running.map(\.slot)) == [0, 1])
    }

    @Test func perRepositoryLimitAndSlotsReused() {
        let queue = queue(perRepository: true, parallel: 2)
        for id in ["a", "b", "c"] { queue.enqueue(id, lane: .build(remote: "r1"), caller: agent) }
        queue.enqueue("d", lane: .build(remote: "r2"), caller: agent)
        #expect(queue.running.map(\.id) == ["a", "b", "d"])
        #expect(queue.entry("d")?.slot == 0)
        queue.finish("a")
        #expect(queue.entry("c")?.slot == 0)
    }

    @Test func machineNeverPassesFive() {
        let queue = queue(perRepository: true, parallel: 3)
        for index in 0..<8 { queue.enqueue("\(index)", lane: .build(remote: "r\(index)"), caller: agent) }
        #expect(queue.running.count == 5)
        #expect(MacBuildSettings(parallel: 9).machineLimit == 5)
        #expect(MacBuildSettings(perRepository: true, parallel: 9).repositoryLimit == 3)
    }

    @Test func signHasItsOwnLaneOfOne() {
        let queue = queue()
        queue.enqueue("build", lane: .build(remote: "r1"), caller: agent)
        #expect(queue.enqueue("s1", lane: .sign, caller: agent).map(\.id) == ["s1"])
        #expect(queue.enqueue("s2", lane: .sign, caller: agent).isEmpty)
        #expect(queue.finish("s1").map(\.id) == ["s2"])
    }

    @Test func cancelTakesOutWaitingAndRunning() {
        let queue = queue()
        let other = UUID()
        queue.enqueue("a", lane: .build(remote: "r"), caller: other)
        queue.enqueue("b", lane: .build(remote: "r"), caller: agent)
        queue.enqueue("c", lane: .build(remote: "r"), caller: agent)
        queue.finish("b")
        #expect(!queue.isQueued("b"))
        #expect(queue.ids(of: other) == ["a"])
        #expect(queue.finish("a").map(\.id) == ["c"])
    }

    @Test func logKeepsTheLastLines() {
        let queue = queue()
        queue.enqueue("a", lane: .build(remote: "r"), caller: agent)
        for line in 0..<250 { queue.append("\(line)", to: "a") }
        #expect(queue.entry("a")?.log.count == 200)
        #expect(queue.entry("a")?.log.first == "50")
    }

    /// The consent gates each tool that builds or runs another machine's code, and only from another machine.
    @Test func theConsentRefusesEachToolThatRunsAnotherMachinesCode() {
        let off = MacBuildSettings()
        let refused = "This Mac doesn't accept code from other machines. The user turns it on in Settings → Mac build."
        for tool in ["mac_build", "mac_sign", "simulator_forward", "simulator_app"] {
            #expect(off.refusal(tool: tool, remote: true) == refused, "\(tool)")
        }
        #expect(off.refusal(tool: "simulator_open", ios: true, remote: true) == refused)
        #expect(off.refusal(tool: "simulator_open", ios: false, remote: true) == nil)
        #expect(off.refusal(tool: "simulator_tap", remote: true) == nil)
        #expect(off.refusal(tool: "mac_build", remote: false) == nil)
        #expect(off.refusal(tool: "simulator_open", ios: true, remote: false) == nil)
        #expect(off.refusal(tool: "mac_sign", remote: false) == "Signing is off on this Mac.")
        let on = MacBuildSettings(acceptRemote: true)
        for tool in ["mac_build", "simulator_forward", "simulator_app"] { #expect(on.refusal(tool: tool, remote: true) == nil) }
        #expect(on.refusal(tool: "simulator_open", ios: true, remote: true) == nil)
        #expect(on.refusal(tool: "mac_sign", remote: true) == "Signing is off on this Mac.")
        #expect(MacBuildSettings(acceptRemote: true, allowSigning: true).refusal(tool: "mac_sign", remote: true) == nil)
    }

    @Test func settingsLiveInAFileAndTakeTheOldDefaultsOnce() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("mac-build-\(UUID().uuidString)/settings.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let suite = "MacBuildSettingsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "macBuild.acceptRemote")
        defaults.set(true, forKey: "macBuild.perRepository")
        defaults.set(3, forKey: "macBuild.parallel")
        defaults.set(true, forKey: "macBuild.allowSigning")

        // No file yet: the old values, written to it.
        let old = MacBuildSettings(acceptRemote: true, perRepository: true, parallel: 3, allowSigning: true)
        #expect(MacBuildSettings.load(file: file, defaults: defaults) == old)
        #expect(FileManager.default.fileExists(atPath: file.path))

        // What a build writes to the defaults afterwards changes nothing.
        defaults.set(false, forKey: "macBuild.allowSigning")
        #expect(MacBuildSettings.load(file: file, defaults: defaults).allowSigning == true)

        // Saved settings come back as saved.
        let saved = MacBuildSettings(acceptRemote: false, perRepository: true, parallel: 2, allowSigning: true)
        #expect(saved.save(to: file))
        #expect(MacBuildSettings.load(file: file, defaults: defaults) == saved)
    }

    @Test func aSettingsFileThatDoesNotReadIsEverythingOffAndStaysAsItIs() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mac-build-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "MacBuildSettingsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "macBuild.acceptRemote")
        defaults.set(true, forKey: "macBuild.allowSigning")

        for (name, text) in [("partial", #"{"acceptRemote":true}"#), ("garbage", "not json")] {
            let file = folder.appendingPathComponent(name)
            try Data(text.utf8).write(to: file)
            #expect(MacBuildSettings.load(file: file, defaults: defaults) == MacBuildSettings(), "\(name)")
            #expect(try String(contentsOf: file, encoding: .utf8) == text, "\(name)")
        }

        let unreadable = folder.appendingPathComponent("unreadable")
        let saved = #"{"acceptRemote":false,"perRepository":false,"parallel":1,"allowSigning":false}"#
        try Data(saved.utf8).write(to: unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
        #expect(MacBuildSettings.load(file: unreadable, defaults: defaults) == MacBuildSettings())
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path)
        #expect(try String(contentsOf: unreadable, encoding: .utf8) == saved)
    }
}
