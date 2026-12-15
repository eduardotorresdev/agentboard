import Foundation
import Testing
@testable import AgentBoard

private func sh(_ script: String, _ argument: String, input: Data? = nil) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", script, "sh", argument]
    let out = Pipe(), inn = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    process.standardInput = inn
    try process.run()
    if let input { inn.fileHandleForWriting.write(input) }
    try inn.fileHandleForWriting.close()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    return data
}

@Test func aFolderPacksAndUnpacksIntoANewPath() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let source = root.appendingPathComponent("src"), dest = root.appendingPathComponent("a/b/dest")
    try fm.createDirectory(at: source.appendingPathComponent("deep/er"), withIntermediateDirectories: true)
    try fm.createDirectory(at: source.appendingPathComponent("empty"), withIntermediateDirectories: true)
    try "hello".write(to: source.appendingPathComponent("deep/er/f.txt"), atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(atPath: source.appendingPathComponent("link").path, withDestinationPath: "deep/er/f.txt")

    let archive = try sh(WorkspaceTransfer.packScript, source.path)
    _ = try sh(WorkspaceTransfer.unpackScript, dest.path, input: archive)

    #expect(try String(contentsOf: dest.appendingPathComponent("deep/er/f.txt"), encoding: .utf8) == "hello")
    var isDirectory: ObjCBool = false
    #expect(fm.fileExists(atPath: dest.appendingPathComponent("empty").path, isDirectory: &isDirectory) && isDirectory.boolValue)
    #expect(try fm.destinationOfSymbolicLink(atPath: dest.appendingPathComponent("link").path) == "deep/er/f.txt")
    let names = fm.enumerator(atPath: dest.path)?.allObjects as? [String] ?? []
    #expect(!names.contains { ($0 as NSString).lastPathComponent.hasPrefix("._") })
}

@Test func anArchiveAtTheHostsLimitIsTruncated() {
    #expect(WorkspaceTransfer.isTruncated(Data(count: WorkspaceTransfer.archiveLimit - 1)))
    #expect(!WorkspaceTransfer.isTruncated(Data(count: 1024)))
}
