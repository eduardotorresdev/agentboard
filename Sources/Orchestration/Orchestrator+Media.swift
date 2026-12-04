import AgentRuntime
import Connections
import Foundation
import ImageIO

/// Keeping the image and video records whole across older builds, and pushing pictures to the
/// boards that keep their own copy (docs/bus.md, "Pictures and files").
extension Orchestrator {
    /// At launch: videos an older build saved without their length get it back. Nothing the user
    /// named is rewritten (names are cleaned where they are shown and sent). Files in the images folder are never deleted
    /// here: a core whose database doesn't know them (a test, another build, a database that
    /// failed to open) can't tell an orphan from someone else's picture.
    func tidyMedia() {
        for record in images where record.isVideo && record.duration == nil {
            let url = ImageFiles.url(of: record.file, in: dataFolder)
            Task {
                guard let info = await ImageFiles.videoInfo(url) else { return }
                updateImage(record.id) { $0.duration = info.duration }
            }
        }
    }

    /// Deletes a picture's file unless another card shows it: files are named by their content,
    /// so two cards of the same picture share one.
    func removeImageFile(_ file: String) {
        guard !images.contains(where: { $0.file == file }) else { return }
        ImageFiles.remove(file, in: dataFolder)
    }

    /// The most pushed in one piece; a larger file comes as nil and stays on the core.
    nonisolated static let pushedMediaLimit = 64 * 1024 * 1024

    /// Sends `board` each of `files` it wasn't sent yet, off the main thread: `image` with the
    /// preview first, so its card shows at once, then the whole file in `mediaFile`.
    func pushMedia(_ files: [String], to board: CoreBoard) {
        let feed = feed(board)
        // Plain names inside the pictures folder, never a path out of it.
        let files = files.filter { !$0.isEmpty && $0 != "." && $0 != ".." && ($0 as NSString).lastPathComponent == $0 && feed.mediaSent.insert($0).inserted }
        guard !files.isEmpty else { return }
        let dataFolder = dataFolder
        Task.detached {
            for file in files {
                // A video's preview is its first frame.
                let isVideo = ImageFiles.videoExtensions.contains((file as NSString).pathExtension.lowercased())
                let preview = isVideo ? await ImageFiles.videoPreview(of: file, in: dataFolder) : ImageFiles.preview(of: file, in: dataFolder)
                let blurHash = preview.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
                    .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }.flatMap { BlurHash.encode($0) }
                board.send(BoardEvent.image(file: file, preview: preview, blurHash: blurHash).encoded)
                let url = ImageFiles.url(of: file, in: dataFolder)
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? .max
                let data = size <= Self.pushedMediaLimit ? try? Data(contentsOf: url, options: .mappedIfSafe) : nil
                board.send(BoardEvent.mediaFile(file: file, data: data).encoded)
            }
        }
    }
}
