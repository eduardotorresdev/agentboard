import ChatMarkup
import Foundation
import Testing

struct ChatWindowTests {
    private let ids = (0..<180).map { _ in UUID() }

    @Test func opensOnTheNewestPageAndGrowsFromTheTop() {
        var window = ChatWindow()
        #expect(window.start(in: ids) == 130)
        // Still opening: passing by the top loads nothing.
        let kept1 = window.reachedStart(of: ids)
        #expect(kept1 == nil)
        let trimmed = window.reachedEnd(of: ids)
        #expect(!trimmed)
        let kept2 = window.reachedStart(of: ids)
        #expect(kept2 == ids[130])
        #expect(window.start(in: ids) == 80)
        let kept3 = window.reachedStart(of: ids)
        #expect(kept3 == ids[80])
        let kept4 = window.reachedStart(of: ids)
        #expect(kept4 == ids[30])
        #expect(window.start(in: ids) == 0)
        let kept5 = window.reachedStart(of: ids)
        #expect(kept5 == nil)
    }

    @Test func theEndLetsOldMessagesGoOnlyPastTwoPages() {
        var window = ChatWindow()
        _ = window.reachedEnd(of: ids)
        _ = window.reachedStart(of: ids)
        let early = window.reachedEnd(of: ids)
        #expect(!early && window.start(in: ids) == 80)
        // New messages leave the oldest laid out in place.
        let grown = ids + [UUID()]
        #expect(window.start(in: grown) == 80)
        let late = window.reachedEnd(of: grown)
        #expect(late && window.start(in: grown) == 131)
    }

    @Test func shortAndClearedChatsShowWhole() {
        var window = ChatWindow()
        let empty = window.reachedEnd(of: [])
        #expect(!empty && window.start(in: []) == 0)
        _ = window.reachedEnd(of: ids)
        #expect(window.start(in: [UUID(), UUID()]) == 0)
    }

    @Test func aChatsLengthIsItsTextInTokens() {
        #expect(ChatLength.tokens(in: []) == 0)
        #expect(ChatLength.tokens(in: ["abcd", "ef", "gh"]) == 2)
    }
}
