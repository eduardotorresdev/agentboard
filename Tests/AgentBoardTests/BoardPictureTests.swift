import Connections
import Foundation
import ImageIO
import Orchestration
import Testing
@testable import AgentBoard

/// `board_screenshot` as the board draws it: everything framed, a sketch included, fitted to
/// `maxWidth`; or only the elements asked for; a summary with the counts beside the PNG.
@MainActor @Test func boardPictureFramesTheBoardAndItsSketches() {
    let agents = AgentStore(database: FileManager.default.temporaryDirectory.appendingPathComponent("abpicture-\(UUID().uuidString).sqlite"),
                            connect: { .failure(.noCore) })
    agents.sketches = [SketchItem(worktree: "/w", kind: .rect, points: [CGPoint(x: 1000, y: 300), CGPoint(x: 1160, y: 400)], organization: agents.organizationID)]
    let (ada, notes) = (UUID(), UUID())
    func element(_ id: UUID, _ name: String, _ kind: String, x: Double) -> [String: Any] {
        ["id": id.uuidString, "name": name, "kind": kind, "x": x, "y": 0, "width": 400, "height": 300]
    }
    var arguments: [String: Any] = [
        "elements": [element(ada, "Ada", "agent", x: 0), element(notes, "Notes", "postit", x: 600)],
        "links": [[ada.uuidString, notes.uuidString]],
        "worktree": "/w", "organization": agents.organizationID.uuidString, "maxWidth": 800,
    ]
    func picture() -> (text: String, size: CGSize) {
        let result = agents.boardPicture(arguments)
        #expect(!result.isError)
        guard case .text(let text) = result.content.first, case .image(let png, let type) = result.content.last, type == "image/png",
              let source = CGImageSourceCreateWithData(png as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            Issue.record("no PNG: \(result.content)")
            return ("", .zero)
        }
        return (text, CGSize(width: image.width, height: image.height))
    }

    // Cards and sketch span (0, 0)–(1160, 400); 40 points around it is 1240×480, fitted to 800 wide.
    let all = picture()
    #expect(all.size == CGSize(width: 800, height: 310))
    #expect(all.text.hasPrefix("Your board: 1 agent, 1 post-it, 1 line, 1 sketch item."), "\(all.text)")
    #expect(all.text.contains("element_layout"))

    // Ada alone, 480×380 points, at most 2 pixels per point.
    arguments["focus"] = [ada.uuidString]
    arguments["maxWidth"] = nil
    #expect(picture().size == CGSize(width: 960, height: 760))

    arguments["rect"] = ["x": 0, "y": 0, "width": 0, "height": 10]
    #expect(agents.boardPicture(arguments).isError)
}
