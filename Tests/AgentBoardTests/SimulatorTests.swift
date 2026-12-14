import Foundation
import Testing
@testable import AgentBoard
@testable import simulator_host
import AgentRuntime
import Connections

/// Simulator cards: where a click lands on the device, how a snapshot names its elements, and
/// what the database keeps.
struct SimulatorTests {
    /// A click on the card lands on the same spot of the device screen at any card size, and
    /// a drag that leaves the card stays on the screen's edge.
    @Test func cardPointsBecomeDevicePoints() {
        let screen = CGSize(width: 402, height: 874)
        let content = CGRect(x: 100, y: 200, width: 201, height: 437)  // half size
        #expect(SimulatorStore.devicePoint(CGPoint(x: 100, y: 200), content: content, screen: screen) == .zero)
        #expect(SimulatorStore.devicePoint(CGPoint(x: 200.5, y: 418.5), content: content, screen: screen) == CGPoint(x: 201, y: 437))
        #expect(SimulatorStore.devicePoint(CGPoint(x: 50, y: 900), content: content, screen: screen) == CGPoint(x: 0, y: 874))
    }

    /// The card takes its device's shape: content proportional to the screen at the card's zoom.
    @Test func theCardFollowsTheScreen() {
        let frame = SimulatorStore.frame(for: CGSize(width: 402, height: 874), at: CGPoint(x: 10, y: 20), scale: 0.5)
        let content = CardMetrics.content(of: frame)
        #expect(frame.origin == CGPoint(x: 10, y: 20))
        #expect(content.width == 201)
        #expect(content.height == 437)
    }

    /// Each element gets a ref in reading order; a ref resolves to its element's center until the
    /// next snapshot, and an unknown one doesn't resolve.
    @Test func snapshotRefsResolveToCenters() {
        let elements: [[String: Any]] = [
            ["role": "AXApplication", "label": " ", "depth": 0, "frame": [0, 0, 402, 874]],
            ["role": "AXButton", "label": "Settings", "depth": 1, "frame": [306, 389, 68, 90.7]],
            ["role": "AXStaticText", "value": "18:25", "depth": 1, "frame": [51, 22, 45, 20]],
        ]
        let (text, refs) = SimulatorStore.format(elements)
        #expect(text == """
            e1 application [0,0,402,874]
              e2 button "Settings" [306,389,68,90.7]
              e3 staticText 18:25 [51,22,45,20]
            """)
        #expect(SimulatorStore.point(of: "e2", in: refs) == CGPoint(x: 340, y: 389 + 90.7 / 2))
        #expect(SimulatorStore.point(of: " e3 ", in: refs) == CGPoint(x: 73.5, y: 32))
        #expect(SimulatorStore.point(of: "e9", in: refs) == nil)
    }

    /// An app that hasn't loaded its accessibility yet gives no elements, and the agent is told
    /// to try again rather than handed an empty screen.
    @Test func anEmptyTreeSaysToRetry() {
        let (text, refs) = SimulatorStore.format([])
        #expect(text.contains("Try again"))
        #expect(refs.isEmpty)
    }

    @Test func downloadProgressReadsTheLastPercentage() {
        let output = "Downloading iOS 26.4 Simulator (23E244) (arm64): 4,1% (346,6 MB of 8,46 GB)Downloading iOS 26.4 Simulator (23E244) (arm64): 12.5% (1 GB of 8,46 GB)"
        #expect(SimulatorStore.progress(in: output) == "12.5%")
        #expect(SimulatorStore.progress(in: "Installing...") == nil)
    }

    /// Physical keys reach the device as HID usages: letters, digits, Return and the arrows.
    @Test func keysMapToHIDUsages() {
        #expect(SimulatorKeys.usage(forKeyCode: 0) == 0x04)   // a
        #expect(SimulatorKeys.usage(forKeyCode: 6) == 0x1d)   // z
        #expect(SimulatorKeys.usage(forKeyCode: 29) == 0x27)  // 0
        #expect(SimulatorKeys.usage(forKeyCode: 36) == 0x28)  // Return
        #expect(SimulatorKeys.usage(forKeyCode: 126) == 0x52) // Up
        #expect(SimulatorKeys.modifiers[56] == 0xe1)          // Shift
    }

    @Test func recordsSurviveTheDatabase() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("absim-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let database = try Database(url: url)
        let record = SimulatorRecord(id: UUID(), worktree: "/w", name: "iPhone 17", udid: nil, deviceType: "iPhone 17",
                                     frame: CGRect(x: 1, y: 2, width: 300, height: 600))
        try database.saveSimulator(record)
        var booted = record
        booted.udid = "2D2D375D-133B-43D1-B13B-A820FF038E7A"
        try database.saveSimulator(booted)
        #expect(try Database(url: url).simulators() == [booted])
        try database.deleteSimulator(id: record.id)
        #expect(try database.simulators().isEmpty)
    }

    private let host = UUID(uuidString: "6F1D2C3B-4A59-4E8F-9A0B-1C2D3E4F5A6B")!
    private let card = UUID(uuidString: "335281A9-9D21-4878-A39F-5672160334D9")!

    private func record(_ platform: SimulatorPlatform = .ios, host: UUID?, udid: String? = nil) -> SimulatorRecord {
        SimulatorRecord(id: card, worktree: "/w", name: "iPhone 17", udid: udid, deviceType: "iPhone 17", frame: .zero, platform: platform, host: host)
    }

    /// simulator_open on a host's board gives Android unless iOS is asked for by name; on this Mac, iOS.
    @Test func simulatorOpenChoosesThePlatformByTheBoard() {
        #expect(SimulatorTools.platform(nil, onHost: true) == .android)
        #expect(SimulatorTools.platform("", onHost: true) == .android)
        #expect(SimulatorTools.platform("ios", onHost: true) == .ios)
        #expect(SimulatorTools.platform("iOS", onHost: true) == .ios)
        #expect(SimulatorTools.platform(nil, onHost: false) == .ios)
        #expect(SimulatorTools.platform("android", onHost: false) == .android)
        #expect(SimulatorTools.platform("windows", onHost: true) == nil)
    }

    /// Only an iOS card on a host's board tells the agent its shell can't reach the device.
    @Test func anIOSCardOnAHostsBoardSaysHowToRunAnAppOnIt() {
        #expect(SimulatorTools.guidance(for: record(host: host)) == "This device runs on the user's Mac, not on your machine: your shell has no xcrun for it. Build and run your app on it with mac_build (action build, destination simulator); the result comes as a message saying whether the app is running. Inside the app, localhost is the Mac: use simulator_forward for a port on your machine.")
        #expect(SimulatorTools.guidance(for: record(host: nil)) == nil)
        #expect(SimulatorTools.guidance(for: record(.android, host: host)) == nil)
    }

    /// simulator_forward in E1's order: an Android card, a caller on this Mac's board, consent (not
    /// for `close`), then a port from 1024 to 65535.
    @Test func simulatorForwardTakesAHostsIOSCardAndAPortInRange() throws {
        let on = MacBuildSettings(acceptRemote: true), off = MacBuildSettings(acceptRemote: false)
        let refusal = { (arguments: [String: Any], card: SimulatorRecord, settings: MacBuildSettings) -> String? in
            if case .failure(let refused) = SimulatorTools.forwardPort(arguments, card: card, remote: card.host != nil, settings: settings) { return refused.text }
            return nil
        }
        let range = "`port` must be a number from 1024 to 65535."
        let android = "simulator_forward is for iOS cards; Android reaches your machine with adb reverse."
        #expect(refusal(["port": 8081], record(host: nil), off) == "Your worktree is on this Mac: localhost in the simulator is already yours.")
        #expect(refusal(["port": 8081], record(.android, host: host), off) == android)
        #expect(refusal(["port": 8081], record(.android, host: nil), on) == android)
        #expect(refusal(["port": 8081], record(host: host), off) == "This Mac doesn't accept code from other machines. The user turns it on in Settings → Mac build.")
        #expect(refusal(["port": 80, "close": true], record(host: host), off) == range)
        #expect(try SimulatorTools.forwardPort(["port": 8081, "close": true], card: record(host: host), remote: true, settings: off).get() == 8081)
        for port: Any in [1023, 65536, 0, -1, "8081", 8081.5] { #expect(refusal(["port": port], record(host: host), on) == range, "\(port)") }
        #expect(refusal([:], record(host: host), on) == range)
        #expect(try SimulatorTools.forwardPort(["port": 1024], card: record(host: host), remote: true, settings: on).get() == 1024)
        #expect(try SimulatorTools.forwardPort(["port": 65535], card: record(host: host), remote: true, settings: on).get() == 65535)
    }

    /// The tools' consent (B6 amended): a host's call on an iOS card, but for close, list and ending a forward.
    @Test func consentGatesAHostsIOSCardButClosingListingAndEndingAForward() {
        let off = MacBuildSettings(acceptRemote: false), on = MacBuildSettings(acceptRemote: true)
        let refused = { (tool: String, arguments: [String: Any], card: SimulatorRecord, remote: Bool, settings: MacBuildSettings) in
            SimulatorTools.consentRefusal(tool, arguments: arguments, card: card, remote: remote, settings: settings)
        }
        for tool in ["simulator_snapshot", "simulator_tap", "simulator_app", "simulator_logs", "simulator_forward"] {
            #expect(refused(tool, [:], record(host: host), true, off) == MacBuildSettings.noConsent, "\(tool)")
            #expect(refused(tool, [:], record(host: host), true, on) == nil)
            #expect(refused(tool, [:], record(.android, host: host), true, off) == nil)
            #expect(refused(tool, [:], record(host: nil), false, off) == nil)
        }
        for (tool, arguments) in [("simulator_close", [:]), ("simulator_list", [:]), ("simulator_forward", ["close": true])] as [(String, [String: Any])] {
            #expect(refused(tool, arguments, record(host: host), true, off) == nil, "\(tool)")
        }
        #expect(refused("simulator_forward", ["close": false], record(host: host), true, off) == MacBuildSettings.noConsent)
    }

    /// A card's line in simulator_list ends with what it forwards.
    @Test func aCardsListLineEndsWithItsForwards() {
        #expect(SimulatorTools.listLine(record(host: host), screen: nil, forwards: [8081, 3000])
            == "- iPhone 17: iOS Simulator iPhone 17, UDID not created yet, not started (any simulator tool boots it), forwards: 8081, 3000")
        #expect(SimulatorTools.listLine(record(host: host), screen: nil, forwards: []).hasSuffix("boots it)"))
    }

    /// Taking a card off or changing its device closes the device when it was open, an Android card's, or a host card's.
    @Test func aHostsCardAlwaysLosesItsDevice() {
        #expect(!SimulatorStore.closesDevice(record(host: nil), wasOpen: false))
        #expect(SimulatorStore.closesDevice(record(host: nil), wasOpen: true))
        #expect(SimulatorStore.closesDevice(record(host: host), wasOpen: false))
        #expect(SimulatorStore.closesDevice(record(.android, host: nil), wasOpen: false))
    }

    /// A card's output files go with it and with a new device type, and so does its last launch.
    @MainActor @Test func aCardsOutputGoesWithItAndWithANewDevice() throws {
        let store = SimulatorStore(database: nil)
        let changed = store.add(to: "/w", at: .zero).id, removed = store.add(to: "/w", at: .zero).id
        for id in [changed, removed] {
            let files = SimulatorTools.freshOutputFiles(of: id)
            try Data("hi".utf8).write(to: URL(fileURLWithPath: files.stdout))
            store.launches[id] = ("com.a", 42)
        }
        store.setDeviceType("iPhone 17 Pro", for: changed)
        store.remove(removed)
        for id in [changed, removed] {
            #expect(!FileManager.default.fileExists(atPath: SimulatorTools.outputFiles(of: id).stdout))
            #expect(store.launches[id] == nil)
        }
        try? FileManager.default.removeItem(at: SimulatorTools.outputFolder(of: changed))
        // An agent's device argument becomes a name only cleaned.
        let raw = "iPhone 17\n\u{202E}evil"
        #expect(store.add(deviceType: raw, to: "/w", at: .zero).name == BoardName.clean(raw))
    }

    /// A forward belongs to one card: asked again it holds, another card can't take its port, a busy
    /// port or one that can't be listened on is refused, and it ends on close and with the card.
    @MainActor @Test func aForwardBelongsToItsCardUntilItEnds() throws {
        let store = SimulatorStore(database: nil)
        // Cards of this Mac's board: removing one talks to no device (the tool refuses them, the store doesn't care).
        let a = store.add(to: "/w", at: .zero, named: "Phone A").id, b = store.add(to: "/w", at: .zero, named: "Phone B").id
        var listening: [UInt16] = [], stopped: [UInt16] = []
        let relay = { (port: UInt16, _: @escaping @Sendable () -> Int32?) -> (() -> Void)? in
            listening.append(port)
            return { stopped.append(port) }
        }
        let free = { (_: UInt16) in false }

        #expect(try store.forward(8081, for: a, answers: free, relay: relay) == "Forwarding port 8081: localhost:8081 in “Phone A” reaches port 8081 on your machine.")
        #expect(try store.forward(8081, for: a, answers: free, relay: relay) == "Already forwarded.")
        #expect(failure { try store.forward(8081, for: b, answers: free, relay: relay) } == "Port 8081 is forwarded for “Phone A”.")
        #expect(failure { try store.forward(5000, for: a, answers: { $0 == 5000 }, relay: relay) } == "Port 5000 is already in use on the Mac.")
        #expect(failure { try store.forward(5001, for: a, answers: free, relay: { _, _ in nil }) } == "Port 5001 is already in use on the Mac.")
        #expect(listening == [8081])
        _ = try store.forward(3000, for: a, answers: free, relay: relay)
        #expect(store.forwardedPorts(of: a) == [8081, 3000])
        #expect(store.forwardedPorts(of: b).isEmpty)

        #expect(try store.forward(8081, for: a, close: true, answers: free, relay: relay) == "Stopped forwarding port 8081.")
        #expect(failure { try store.forward(8081, for: a, close: true, answers: free, relay: relay) } == "Port 8081 isn't forwarded.")
        #expect(failure { try store.forward(9999, for: b, close: true, answers: { _ in true }, relay: relay) } == "Port 9999 isn't forwarded.")
        #expect(listening == [8081, 3000])
        #expect(stopped == [8081])
        #expect(store.forwardedPorts(of: a) == [3000])

        store.remove(a)
        #expect(stopped == [8081, 3000])
        #expect(store.forwardedPorts(of: a).isEmpty)
        #expect(try store.forward(3000, for: b, answers: free, relay: relay) == "Forwarding port 3000: localhost:3000 in “Phone B” reaches port 3000 on your machine.")
    }

    /// At most 8 ports a card: asked again holds first, then the cap, then the other card and the probe.
    @MainActor @Test func aCardForwardsEightPortsAtMost() throws {
        let store = SimulatorStore(database: nil)
        let a = store.add(to: "/w", at: .zero, named: "Phone A").id, b = store.add(to: "/w", at: .zero, named: "Phone B").id
        let relay = { (_: UInt16, _: @escaping @Sendable () -> Int32?) -> (() -> Void)? in {} }
        let free = { (_: UInt16) in false }
        _ = try store.forward(9000, for: b, answers: free, relay: relay)
        for port in UInt16(8000)..<8008 { _ = try store.forward(port, for: a, answers: free, relay: relay) }
        let cap = "“Phone A” already forwards 8 ports: close one with `close: true`."
        #expect(try store.forward(8003, for: a, answers: free, relay: relay) == "Already forwarded.")
        #expect(failure { try store.forward(8100, for: a, answers: free, relay: relay) } == cap)
        #expect(failure { try store.forward(9000, for: a, answers: { _ in true }, relay: relay) } == cap)
        _ = try store.forward(8000, for: a, close: true, answers: free, relay: relay)
        #expect(failure { try store.forward(9000, for: a, answers: { _ in true }, relay: relay) } == "Port 9000 is forwarded for “Phone B”.")
    }

    /// The opener a host card's forward reads at each connection reaches its host's port, and nothing
    /// without consent; forgetting the host ends its cards' forwards and no other.
    @MainActor @Test func aHostCardsForwardOpensItsHostOnlyWithConsentAndEndsWithTheHost() throws {
        let store = SimulatorStore(database: nil)
        final class Opened: @unchecked Sendable { var calls: [String] = [] }
        let opened = Opened()
        store.openStream = { host, port in
            opened.calls.append("\(host.uuidString.prefix(4)):\(port)")
            return 7
        }
        let card = store.add(to: "/w", on: host, at: .zero).id, local = store.add(to: "/w", at: .zero).id
        var openers: [@Sendable () -> Int32?] = [], stopped: [UInt16] = []
        let relay = { (port: UInt16, open: @escaping @Sendable () -> Int32?) -> (() -> Void)? in
            openers.append(open)
            return { stopped.append(port) }
        }
        final class Consent: @unchecked Sendable { var on = true }
        let consent = Consent()
        _ = try store.forward(8081, for: card, answers: { _ in false }, relay: relay, consent: { consent.on })
        _ = try store.forward(3000, for: local, answers: { _ in false }, relay: relay, consent: { consent.on })
        #expect(openers[0]() == 7)
        #expect(opened.calls == ["6F1D:8081"])
        consent.on = false
        #expect(openers[0]() == nil)
        #expect(opened.calls == ["6F1D:8081"])

        store.endForwards(on: host)
        #expect(stopped == [8081])
        #expect(store.forwardedPorts(of: card).isEmpty && store.forwardedPorts(of: local) == [3000])
    }

    private func failure(_ body: () throws -> String) -> String? {
        do { _ = try body() } catch { return error.localizedDescription }
        return nil
    }

    /// A host's card asks for a device of its own by name and deletes it by its UDID; a local card does neither.
    @Test func aHostsCardOwnsItsDevice() {
        let udid = "2D2D375D-133B-43D1-B13B-A820FF038E7A"
        let remote = IOSSimulators.openParameters(record(host: host, udid: udid))
        #expect(remote["create"] as? String == "agentboard-335281a9")
        #expect(remote["udid"] as? String == udid && remote["card"] as? String == card.uuidString)
        #expect(IOSSimulators.openParameters(record(host: nil, udid: udid))["create"] == nil)
        #expect(IOSSimulators.deletion(record(host: host, udid: udid), deleting: true) == udid)
        #expect(IOSSimulators.deletion(record(host: host, udid: udid), deleting: false) == nil)
        #expect(IOSSimulators.deletion(record(host: nil, udid: udid), deleting: true) == nil)
        #expect(IOSSimulators.deletion(record(host: host, udid: nil), deleting: true) == nil)
        #expect(IOSSimulators.deletion(record(host: host, udid: "iPhone 17; rm"), deleting: true) == nil)
    }

    /// The sidecar creates a host card's device when its UDID is gone, and a local card never adopts an `agentboard-` device.
    @Test func theSidecarPicksACardsDevice() {
        let kind = simulator_host.Catalog.Kind(identifier: "com.apple.iPhone-17", name: "iPhone 17")
        let runtime = simulator_host.Catalog.Runtime(identifier: "iOS-27-0", name: "iOS 27.0", version: "27.0")
        let device = { (udid: String, name: String) in simulator_host.Catalog.Device(udid: udid, name: name, kind: kind.identifier, runtime: runtime.identifier, state: "Shutdown") }
        var catalog = simulator_host.Catalog()
        catalog.devices = [device("A", "agentboard-11111111"), device("B", "iPhone 17")]
        // A host's card: its own device while it exists, else a new one; never a free one.
        #expect(catalog.pick(udid: "A", create: "agentboard-335281a9", kind: kind, runtime: runtime, taken: []) == .existing("A"))
        #expect(catalog.pick(udid: "gone", create: "agentboard-335281a9", kind: kind, runtime: runtime, taken: []) == .create("agentboard-335281a9"))
        #expect(catalog.pick(udid: nil, create: "agentboard-335281a9", kind: kind, runtime: runtime, taken: []) == .create("agentboard-335281a9"))
        // A local card: a free device of the kind, not one named agentboard-, even on record.
        #expect(catalog.pick(udid: nil, create: nil, kind: kind, runtime: runtime, taken: []) == .existing("B"))
        #expect(catalog.pick(udid: "A", create: nil, kind: kind, runtime: runtime, taken: []) == .existing("B"))
        #expect(catalog.pick(udid: nil, create: nil, kind: kind, runtime: runtime, taken: ["B"]) == .create("iPhone 17"))
        #expect(catalog.pick(udid: "B", create: nil, kind: kind, runtime: runtime, taken: []) == .existing("B"))
    }
}
