import Foundation
import Testing
@testable import AgentBoard
@testable import simulator_host
import AgentRuntime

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

    /// simulator_forward takes a port from 1024 to 65535, only for a host's iOS card, only with consent.
    @Test func simulatorForwardTakesAHostsIOSCardAndAPortInRange() throws {
        let on = MacBuildSettings(acceptRemote: true), off = MacBuildSettings(acceptRemote: false)
        let refusal = { (arguments: [String: Any], card: SimulatorRecord, settings: MacBuildSettings) -> String? in
            if case .failure(let refused) = SimulatorTools.forwardPort(arguments, card: card, settings: settings) { return refused.text }
            return nil
        }
        let range = "`port` must be a number from 1024 to 65535."
        #expect(refusal(["port": 8081], record(host: nil), on) == "Your worktree is on this Mac: localhost in the simulator is already yours.")
        #expect(refusal(["port": 8081], record(.android, host: host), on) == "simulator_forward is for iOS cards; Android reaches your machine with adb reverse.")
        #expect(refusal(["port": 8081], record(host: host), off) == "This Mac doesn't accept code from other machines. The user turns it on in Settings → Mac build.")
        for port: Any in [1023, 65536, 0, -1, "8081", 8081.5] { #expect(refusal(["port": port], record(host: host), on) == range, "\(port)") }
        #expect(refusal([:], record(host: host), on) == range)
        #expect(try SimulatorTools.forwardPort(["port": 1024], card: record(host: host), settings: on).get() == 1024)
        #expect(try SimulatorTools.forwardPort(["port": 65535], card: record(host: host), settings: on).get() == 65535)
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
        #expect(store.forwardList(of: a) == "forwards: 8081, 3000")
        #expect(store.forwardList(of: b) == nil)

        #expect(store.unforward(8081, for: a))
        #expect(!store.unforward(8081, for: a))
        #expect(stopped == [8081])
        #expect(store.forwardList(of: a) == "forwards: 3000")

        store.remove(a)
        #expect(stopped == [8081, 3000])
        #expect(store.forwardList(of: a) == nil)
        #expect(try store.forward(3000, for: b, answers: free, relay: relay) == "Forwarding port 3000: localhost:3000 in “Phone B” reaches port 3000 on your machine.")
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
