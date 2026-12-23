import AppKit
import ComposerKit
import CryptoKit
import Foundation
import Orchestration

/// Files the user pastes or drops into a terminal, handed to its program as paths it can open
/// (agents attach a pasted picture's path as an image).
extension AgentStore {
    /// What the pasteboard holds for a terminal: copied files, else a copied picture.
    static func attachments(on pasteboard: NSPasteboard) -> [ImageSource] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return urls.map(ImageSource.file) }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pasteboard.data(forType: type) { return [.data(data)] }
        }
        return []
    }

    /// Copied files, or a picture with no text: what goes in as files instead of pasted text.
    static func takesAttachment(from pasteboard: NSPasteboard) -> Bool {
        let sources = attachments(on: pasteboard)
        let hasFiles = sources.contains { if case .file = $0 { true } else { false } }
        return !sources.isEmpty && (hasFiles || pasteboard.string(forType: .string) == nil)
    }

    /// The largest file carried to a host.
    static let attachmentLimit = 1024 * 1024 * 1024

    /// Paths on this store's machine for `sources`, for `agent`'s terminal. While a file goes, its
    /// composer shows how far along it is; what can't be brought is left out, and the composer says why.
    func attachmentPaths(_ sources: [ImageSource], for agent: UUID) async -> [String] {
        var paths: [String] = [], missed: [String] = []
        for source in sources {
            let upload = Upload(name: Self.attachmentName(source), progress: 0)
            let path = await attachmentPath(source) { [weak self] share in
                guard let self else { return }
                if let index = uploads[agent]?.firstIndex(where: { $0.id == upload.id }) {
                    uploads[agent]?[index].progress = share
                } else {
                    uploads[agent, default: []].append(upload)
                }
            }
            uploads[agent]?.removeAll { $0.id == upload.id }
            if uploads[agent]?.isEmpty == true { uploads[agent] = nil }
            if let path { paths.append(path) } else { missed.append(upload.name) }
        }
        if !missed.isEmpty { composerNotices[agent] = L("Couldn't attach \(missed.joined(separator: ", ")).") }
        return paths
    }

    static func attachmentName(_ source: ImageSource) -> String {
        if case .file(let url) = source { url.lastPathComponent } else { L("the picture") }
    }

    /// `source`'s path on this store's machine: this Mac's file as it is, a picture without a file
    /// saved first; on another host, a copy there. A copy is named by its content, so the same file
    /// pasted again is found there and not sent twice. `progress` hears the share sent, from 0, only
    /// when it has to go. Nil when it can't be brought (a folder, too large, host unreachable).
    func attachmentPath(_ source: ImageSource, progress: (Double) -> Void) async -> String? {
        if host == nil, case .file(let url) = source { return url.path }
        guard let (data, digest) = await Task.detached(operation: { Self.data(of: source).map { ($0, Self.digest(of: $0)) } }).value,
              data.count <= Self.attachmentLimit else { return nil }
        let file: String = if case .file(let url) = source { url.lastPathComponent } else { "pasted.png" }
        let name = digest + "-" + file
        if host != nil {
            guard let folder = await askHostDataFolder() else { return nil }
            let path = folder + "/attachments/" + name
            if (try? await ask("fs.stat", IntentArgs(paths: [path])))?.entries?.first?.kind == "file" { return path }
            progress(0)
            return await write(data, to: path, piece: Self.attachmentPiece, progress: progress) ? path : nil
        }
        let url = dataFolder.appendingPathComponent("attachments/" + name)
        let saved = await Task.detached {
            if FileManager.default.fileExists(atPath: url.path) { return true }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return (try? data.write(to: url, options: .atomic)) != nil
        }.value
        return saved ? url.path : nil
    }

    /// Writes `data` to `path` on the store's host in pieces no larger than `piece` bytes, so a
    /// large file never rides one `run` and its progress moves; it shows at `path` only once whole.
    func write(_ data: Data, to path: String, piece: Int, progress: (Double) -> Void = { _ in }) async -> Bool {
        var offset = 0
        while offset < data.count {
            let end = min(offset + piece, data.count)
            let args = IntentArgs(path: path, data: data.subdata(in: offset..<end), offset: offset, size: data.count)
            guard let asked = await intent("fs.write", args) else { break }
            guard case .success(let wrote) = asked else { return false }
            // A core from before pieces wrote this one whole at `path`: take it away, then `run` below.
            guard wrote.size == end else {
                _ = await run("rm", ["-f", "--", path])
                offset = 0
                break
            }
            offset = end
            progress(Double(offset) / Double(data.count))
        }
        if offset == data.count, offset > 0 { return true }
        let partial = path + ".part"
        offset = 0
        repeat {
            let end = min(offset + piece, data.count)
            let script = offset == 0 ? "mkdir -p \"$(dirname \"$1\")\" && cat > \"$1\"" : "cat >> \"$1\""
            guard await run("sh", ["-c", script, "sh", partial], input: data.subdata(in: offset..<end), bulk: true)?.status == 0 else {
                _ = await run("rm", ["-f", "--", partial])
                return false
            }
            offset = end
            progress(Double(offset) / Double(max(data.count, 1)))
        } while offset < data.count
        return await run("mv", ["-f", "--", partial, path])?.status == 0
    }

    /// Pieces a file goes to a host in: small enough for its progress to move, large enough
    /// that a big file isn't hundreds of round trips.
    static let attachmentPiece = 4 * 1024 * 1024

    /// What names a copy: the first 16 hex digits of its SHA-256.
    nonisolated static func digest(of data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The bytes to carry; a TIFF picture as PNG, which agents read.
    nonisolated private static func data(of source: ImageSource) -> Data? {
        switch source {
        case .file(let url): return try? Data(contentsOf: url, options: .mappedIfSafe)
        case .data(let data):
            guard NSImage(data: data) != nil, data.prefix(4) != Data([0x89, 0x50, 0x4E, 0x47]) else { return data }
            return NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) ?? data
        }
    }
}
