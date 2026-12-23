@testable import AgentBoard
import Foundation
import Testing

struct ReplySwipeTests {
    private func swipe(_ deltas: (CGFloat, CGFloat)...) -> ReplySwipe {
        deltas.reduce(into: ReplySwipe()) { $0.move(by: CGSize(width: $1.0, height: $1.1)) }
    }

    @Test func aDragToTheRightAnswersPastTheThreshold() {
        #expect(swipe((10, 1), (30, 0)).offset == 40)
        #expect(!swipe((10, 1), (30, 0)).answers)
        #expect(swipe((10, 1), (60, 0)).answers)
        #expect(swipe((10, 1), (300, 0)).offset == ReplySwipe.limit)
        // Taken back before letting go.
        #expect(!swipe((10, 1), (60, 0), (-50, 0)).answers)
    }

    @Test func scrollingOrDraggingLeftNeverMovesTheMessage() {
        #expect(swipe((1, 10), (200, 0)).claimed == false)
        #expect(swipe((1, 10), (200, 0)).offset == 0)
        #expect(swipe((-10, 0), (200, 0)).offset == 0)
        #expect(swipe((1, 1)).claimed == nil)
    }
}
