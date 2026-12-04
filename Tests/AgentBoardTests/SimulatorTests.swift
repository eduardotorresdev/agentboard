import Foundation
import Testing
@testable import AgentBoard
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
}

()

