@testable import AgentBoardPhone
import UIKit
import XCTest

/// The Mac's ThemeContrastTests (Tests/AgentBoardTests), on the phone's tokens.
final class ThemeContrastTests: XCTestCase {
    typealias H = Theme.Hex

    func testKeyPairsPassWCAGAA() {
        let pairs: [(String, UInt32, UInt32)] = [
            ("white on accent", H.white, H.accent),
            ("window on deep", H.window, H.deep),
            ("deep on accentTint", H.deep, H.accentTint),
            ("ink on accentSoft", H.ink, H.accentSoft),
            // The running pill and a runner's address chips.
            ("accentText on accentSoft", H.accentText, H.accentSoft),
            ("onYou on you", H.onYou, H.you),
            ("window on danger", H.window, H.danger),
            // Avatar and project tile initials on their fills.
            ("window on ink", H.window, H.ink),
            ("ink on paperDeep", H.ink, H.paperDeep),
            ("onCaffeinate on caffeinate", H.onCaffeinate, H.caffeinate),
        ]
        for (name, fg, bg) in pairs {
            XCTAssertGreaterThanOrEqual(Theme.contrast(fg, bg), 4.5, name)
        }
        // Every text tone on every plane it sits on.
        for plane in [H.window, H.plane, H.canvas, H.paper, H.paperDeep] {
            for (name, fg) in [("ink", H.ink), ("inkMuted", H.inkMuted), ("accentText", H.accentText), ("deep", H.deep),
                               ("you", H.you), ("danger", H.danger)] as [(String, UInt32)] {
                XCTAssertGreaterThanOrEqual(Theme.contrast(fg, plane), 4.5, "\(name) on \(String(plane, radix: 16))")
            }
            // Status marks and the running accent are graphics: 3:1. On controls the marks use accentText.
            if plane != H.paperDeep { XCTAssertGreaterThanOrEqual(Theme.contrast(H.accent, plane), 3, "accent mark on \(String(plane, radix: 16))") }
            XCTAssertGreaterThanOrEqual(Theme.contrast(H.faint, plane), 3, "faint mark on \(String(plane, radix: 16))")
        }
    }

    func testContrastMatchesWCAGReference() {
        XCTAssertEqual(Theme.contrast(0x000000, 0xFFFFFF), 21, accuracy: 0.01)
    }

    /// The accent must read as blue, not drift toward teal.
    func testAccentHueStaysBlue() {
        let c = UIColor(red: CGFloat(H.accent >> 16 & 0xFF) / 255, green: CGFloat(H.accent >> 8 & 0xFF) / 255,
                        blue: CGFloat(H.accent & 0xFF) / 255, alpha: 1)
        var hue: CGFloat = 0
        c.getHue(&hue, saturation: nil, brightness: nil, alpha: nil)
        XCTAssert((218.0 ... 232.0).contains(hue * 360))
    }
}
