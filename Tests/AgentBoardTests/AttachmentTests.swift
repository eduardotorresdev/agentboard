@testable import ComposerKit
import Testing
@testable import AgentBoard

@Test func droppedPathsAreTypedAsAShellTakesThem() {
    #expect(ComposerDrafts.typed(["/tmp/My Shot (1).png", "/a/b.txt"]) == #"/tmp/My\ Shot\ \(1\).png /a/b.txt "#)
    #expect(ComposerDrafts.typed([]) == "")
}
