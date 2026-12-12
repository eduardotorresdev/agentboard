@testable import AgentBoard
import XCTest

final class ChatMarkdownTests: XCTestCase {
    func testBlocksSplitHeadingsListsQuotesAndCode() {
        let text = "# Done\nFixed the **bug**\nin two places.\n\n- one\n2. two\n> note\n```\nlet x = 1\n\n```"
        XCTAssertEqual(MarkdownBlocks.blocks(text), [
            .heading("Done"), .paragraph("Fixed the **bug**\nin two places."),
            .bullet("one", marker: "•"), .bullet("two", marker: "2."), .quote("note"), .code("let x = 1\n"),
        ])
    }

    func testBlocksReadTablesChecklistsNestingAndRules() {
        let text = "| a | b |\n|---|:-:|\n| 1 | 2 |\n---\n- [ ] todo\n  - [x] done\n  - sub"
        XCTAssertEqual(MarkdownBlocks.blocks(text), [
            .table([["a", "b"], ["1", "2"]]),
            .bullet("todo", marker: "☐"), .bullet("done", marker: "☑", depth: 1), .bullet("sub", marker: "◦", depth: 1),
        ])
        XCTAssertEqual(String(MarkdownBlocks.table([["a", "bb"], ["ccc", "d"]], mine: false).characters), "a     bb\nccc   d ")
    }

    func testLocalFilesFindsEscapedPathsAndDropsMissingOnes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("chat files \(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a b.pdf")
        try Data("x".utf8).write(to: file)
        let text = "see \(AgentStore.typed([file.path]))and /nope/missing.png, done"
        XCTAssertEqual(MarkdownBlocks.localFiles(in: text).map(\.path), [file.path])
        let plain = folder.appendingPathComponent("c.txt")
        try Data("x".utf8).write(to: plain)
        XCTAssertEqual(MarkdownBlocks.localFiles(in: "at \(AgentStore.typed([plain.path]).dropLast()).").map(\.path), [plain.path])
    }
}
