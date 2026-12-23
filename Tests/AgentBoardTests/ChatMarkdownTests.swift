@testable import ComposerKit
@testable import AgentBoard
import XCTest

final class ChatMarkdownTests: XCTestCase {
    func testLocalFilesFindsEscapedPathsAndDropsMissingOnes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("chat files \(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a b.pdf")
        try Data("x".utf8).write(to: file)
        let text = "see \(ComposerDrafts.typed([file.path]))and /nope/missing.png, done"
        XCTAssertEqual(MarkdownBlocks.localFiles(in: text).map(\.path), [file.path])
        let plain = folder.appendingPathComponent("c.txt")
        try Data("x".utf8).write(to: plain)
        XCTAssertEqual(MarkdownBlocks.localFiles(in: "at \(ComposerDrafts.typed([plain.path]).dropLast()).").map(\.path), [plain.path])
    }
}
