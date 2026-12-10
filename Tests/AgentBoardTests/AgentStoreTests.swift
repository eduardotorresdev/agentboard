import AgentRuntime
import AppKit
import Darwin
import ImageIO
import Connections
import Foundation
@testable import Orchestration
import Testing
@testable import AgentBoard

private func waitUntil(_ seconds: Double = 20, _ condition: @MainActor () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while await !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
}

// MARK: Images

private func picture(_ width: Int, _ height: Int, as type: CFString = "public.png" as CFString) -> Data {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0.4, green: 0.3, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, type, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

private func tempFolder() throws -> URL {
    let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("abimg-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

/// Case 16: adding stores the file, mirrors the record and tells the core, which tells other boards.
@MainActor
@Test(.enabled(if: RustCore.binary != nil))
func theBoardAddsImages() async throws {
    let folder = try tempFolder()
    let core = try RustCore()
    defer { core.stop() }
    let store = AgentStore(connect: core.connect)
    // The core reads the picture's file from its own data folder.
    store.dataFolder = core.data
    let other = AgentStore(connect: core.connect)
    try await waitUntil { store.isLoaded && other.isLoaded }

    let record = try await store.addImage(.data(picture(800, 400)), named: "Image", to: folder.path, at: CGPoint(x: 10, y: 20))
    #expect(store.images == [record])
    #expect(record.frame == CGRect(origin: CGPoint(x: 10, y: 20), size: ImageRecord.cardSize(for: CGSize(width: 800, height: 400))))
    #expect(FileManager.default.fileExists(atPath: ImageFiles.url(of: record.file, in: core.data).path))
    try await waitUntil { other.image(record.id) != nil }
    #expect(other.image(record.id) == record)
    await #expect(throws: ImageFiles.Failure.notAnImage) { try await store.addImage(.data(Data("text".utf8)), named: "x", to: folder.path, at: .zero) }
    #expect(store.images.count == 1)
}

/// Case 16: the core's events add, update and remove; a removed image takes its lines along.
@MainActor
@Test func imageEventsReachTheBoard() throws {
    let store = AgentStore(connect: { .failure(.noCore) })
    let id = UUID(), agent = UUID()
    let record = ImageRecord(id: id, worktree: "/w", name: "Shot", frame: CGRect(x: 0, y: 0, width: 200, height: 132), file: "a.png",
                             pixelSize: CGSize(width: 200, height: 100))
    store.received(.imageAdded(record))
    #expect(store.images == [record])
    store.received(.connections([Connection(a: agent, b: id)]))
    var replaced = record
    replaced.file = "b.png"
    replaced.name = "Renamed"
    store.received(.imageUpdated(replaced))
    #expect(store.image(id) == replaced)
    #expect(store.connections(in: "/w", elements: [agent]).count == 1)
    store.received(.imageRemoved(id))
    #expect(store.images.isEmpty)
    #expect(store.connections.isEmpty)

    // Only this worktree and organization.
    let elsewhere = ImageRecord(id: UUID(), worktree: "/other", name: "A", frame: .zero, file: "c.png", pixelSize: CGSize(width: 1, height: 1))
    let otherOrganization = ImageRecord(id: UUID(), worktree: "/w", name: "B", frame: .zero, file: "d.png", pixelSize: CGSize(width: 1, height: 1),
                                        organization: UUID())
    let here = ImageRecord(id: UUID(), worktree: "/w", name: "C", frame: .zero, file: "e.png", pixelSize: CGSize(width: 1, height: 1))
    for image in [elsewhere, otherOrganization, here] { store.received(.imageAdded(image)) }
    #expect(store.images(in: "/w").map(\.id) == [here.id])
}

/// Case 17: what a paste finds on the pasteboard.
@MainActor
@Test func picturesOnThePasteboard() throws {
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("abtest-\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    let png = picture(20, 10)
    pasteboard.clearContents()
    pasteboard.setData(png, forType: .png)
    #expect(ImageSource.read(from: pasteboard) == .data(png))

    let tiff = picture(20, 10, as: "public.tiff" as CFString)
    pasteboard.clearContents()
    pasteboard.setData(tiff, forType: .tiff)
    #expect(ImageSource.read(from: pasteboard) == .data(tiff))

    let folder = try tempFolder()
    let file = folder.appendingPathComponent("shot.png")
    try png.write(to: file)
    pasteboard.clearContents()
    pasteboard.writeObjects([file as NSURL])
    #expect(ImageSource.read(from: pasteboard) == .file(file))

    pasteboard.clearContents()
    pasteboard.setString("hello", forType: .string)
    #expect(ImageSource.read(from: pasteboard) == nil)

    let text = folder.appendingPathComponent("notes.txt")
    try Data("hello".utf8).write(to: text)
    pasteboard.clearContents()
    // Finder puts the file's icon next to it: still not a picture.
    pasteboard.writeObjects([text as NSURL])
    pasteboard.addTypes([.tiff], owner: nil)
    pasteboard.setData(tiff, forType: .tiff)
    #expect(ImageSource.read(from: pasteboard) == nil)
}

/// Case 18: resizing from any edge or corner keeps the picture's proportion and the opposite side.
@Test func resizingKeepsTheProportion() {
    let pixels = CGSize(width: 1600, height: 900)
    let start = CGRect(origin: CGPoint(x: 100, y: 100), size: ImageRecord.cardSize(for: pixels))
    let all: [ImageResize.Edges] = [.left, .right, .top, .bottom, [.left, .top], [.right, .top], [.left, .bottom], [.right, .bottom]]
    for edges in all {
        for delta in [CGSize(width: 60, height: 40), CGSize(width: -70, height: -50), CGSize(width: -900, height: -900)] {
            let frame = ImageResize.frame(resizing: start, edges: edges, by: delta, pixelSize: pixels)
            let picture = CGSize(width: frame.width, height: frame.height - ImageRecord.titleHeight)
            #expect(abs(picture.height - picture.width * 900 / 1600) <= 0.5, "\(edges) \(delta) \(frame)")
            #expect(frame.width >= ImageRecord.minimumWidth)
            #expect(edges.contains(.left) ? frame.maxX == start.maxX : frame.minX == start.minX, "\(edges) \(delta)")
            #expect(edges.contains(.top) ? frame.maxY == start.maxY : frame.minY == start.minY, "\(edges) \(delta)")
        }
    }
    // Growing from an edge grows the card; shrinking past the minimum stops there.
    #expect(ImageResize.frame(resizing: start, edges: .right, by: CGSize(width: 60, height: 0), pixelSize: pixels).width == start.width + 60)
    #expect(ImageResize.frame(resizing: start, edges: .bottom, by: CGSize(width: 0, height: 90), pixelSize: pixels).width == start.width + 160)
    #expect(ImageResize.frame(resizing: start, edges: .left, by: CGSize(width: 900, height: 0), pixelSize: pixels).width == ImageRecord.minimumWidth)
    #expect(ImageResize.edges(at: CGPoint(x: 101, y: 101), in: start, reach: 8) == [.left, .top])
    #expect(ImageResize.edges(at: CGPoint(x: start.midX, y: start.midY), in: start, reach: 8) == [])
}

/// Cmd+C copies the stored picture at its full size, not the card's display copy.
@MainActor
@Test func copyingGivesTheWholePicture() throws {
    let folder = try tempFolder()
    let stored = try ImageFiles.store(picture(3000, 1000), in: folder)
    let record = ImageRecord(id: UUID(), worktree: "/w", name: "Shot", frame: .zero, file: stored.file, pixelSize: stored.pixelSize)
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("abtest-\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    #expect(ImageSource.copy(record, in: folder, to: pasteboard))
    let rep = try #require(pasteboard.data(forType: .tiff).flatMap(NSBitmapImageRep.init(data:)))
    #expect(rep.pixelsWide == 3000 && rep.pixelsHigh == 1000)
}

/// The picture cache holds only pictures of cards that still show them.
@MainActor
@Test func thePictureCacheEmpties() async throws {
    let folder = try tempFolder()
    let first = try ImageFiles.store(picture(40, 20), in: folder), second = try ImageFiles.store(picture(20, 40), in: folder)
    var record = ImageRecord(id: UUID(), worktree: "/w", name: "Shot", frame: CGRect(x: 0, y: 0, width: 160, height: 112),
                             file: first.file, pixelSize: first.pixelSize)
    let card = ImageCardLayer()
    func show() { card.update(frame: record.frame, record: record, dataFolder: folder, focused: false, closeHovered: false, renaming: false, scale: 2) }
    show()
    try await waitUntil { ImageCardLayer.cache[first.file] != nil }
    record.file = second.file
    show()
    #expect(ImageCardLayer.cache[first.file] == nil)
    try await waitUntil { ImageCardLayer.cache[second.file] != nil }
    #expect(ImageCardLayer.cache[second.file] != nil)
    card.forget()
    #expect(ImageCardLayer.cache[second.file] == nil)
}

/// File tree cards this Mac's database kept before the cores did move to their host's core,
/// none lost: each leaves the Mac's database only once the core listed it, and moving again
/// changes nothing.
@MainActor
@Test(.enabled(if: RustCore.binary != nil))
func fileTreesMoveFromTheMacsDatabaseToTheCore() async throws {
    let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("abtrees-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let core = try RustCore()
    defer {
        core.stop()
        try? FileManager.default.removeItem(at: folder)
    }
    let board = folder.appendingPathComponent("board.sqlite")
    let elsewhere = UUID()
    let legacy = [
        StoredFileTree(record: FileTreeRecord(id: UUID(), worktree: "/w", name: "Files", frame: CGRect(x: 1, y: 2, width: 1040, height: 680),
                                              organization: OrganizationHome.defaultID), host: nil),
        StoredFileTree(record: FileTreeRecord(id: UUID(), worktree: "/w", name: "Files 2", frame: CGRect(x: 3, y: 4, width: 500, height: 400),
                                              organization: OrganizationHome.defaultID), host: nil),
        StoredFileTree(record: FileTreeRecord(id: UUID(), worktree: "/w", name: "There", frame: .zero, organization: OrganizationHome.defaultID),
                       host: elsewhere),
    ]
    for tree in legacy { try Database(url: board).saveFileTree(tree) }
    let mine = legacy.prefix(2).map(\.record)

    // One launch after another: the first hands them over, the next sees them kept and forgets
    // its copies, the last finds nothing left to do.
    var stores: [(AgentStore, FileTreeStore)] = []
    for launch in 0..<3 {
        let store = AgentStore(connect: core.connect)
        let trees = FileTreeStore(database: try Database(url: board))
        trees.attach(to: store)
        stores.append((store, trees))
        try await waitUntil { store.isLoaded && trees.trees(in: "/w").count == 2 }
        #expect(trees.trees(in: "/w").map(\.id) == mine.map(\.id), "launch \(launch)")
        let left = try Database(url: board).fileTrees().map(\.record.id)
        #expect(left == (launch == 0 ? legacy.map(\.record.id) : [legacy[2].record.id]), "launch \(launch)")
    }
}
