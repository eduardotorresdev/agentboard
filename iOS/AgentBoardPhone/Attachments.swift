import CryptoKit
import SwiftUI
import UIKit

/// A file picked or pasted on the phone, before it goes to the host.
struct PendingAttachment: Identifiable, Equatable {
    let id = UUID()
    let name: String
    let data: Data

    /// The largest file sent: it travels base64 in one intent.
    static let limit = 16 * 1024 * 1024

    /// What the pasteboard holds besides text: copied pictures, else copied files.
    static func pasted(from pasteboard: UIPasteboard = .general) -> [PendingAttachment] {
        if pasteboard.hasImages {
            return (pasteboard.images ?? []).compactMap { $0.pngData() }.map { PendingAttachment(name: "pasted.png", data: $0) }
        }
        return read((pasteboard.urls ?? []).filter(\.isFileURL))
    }

    /// Files the user picked or dropped.
    static func read(_ urls: [URL]) -> [PendingAttachment] {
        urls.compactMap { url in
            let opened = url.startAccessingSecurityScopedResource()
            defer { if opened { url.stopAccessingSecurityScopedResource() } }
            return (try? Data(contentsOf: url)).map { PendingAttachment(name: url.lastPathComponent, data: $0) }
        }
    }
}

extension HostLink {
    /// Copies `data` to the host's `attachments` folder, named by its content as the Mac does,
    /// and returns its path there for the agent to open. `progress` hears the share sent.
    func uploadAttachment(_ data: Data, named name: String, progress: (Double) -> Void = { _ in }) async throws -> String {
        guard data.count <= PendingAttachment.limit else { throw IntentFailure(code: "tooLarge", message: "\(name) is larger than 16 MB.") }
        guard let ran = await run("agentboard", ["data-folder"]), ran.status == 0 else {
            throw IntentFailure(code: "noFolder", message: "The host's data folder is unknown.")
        }
        let folder = String(decoding: ran.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
        let path = (folder as NSString).appendingPathComponent("attachments/\(digest)-\(name)")
        let piece = 512 * 1024
        var sent = 0
        while data.count > piece, sent < data.count {
            let end = min(sent + piece, data.count)
            let wrote = try await ask("fs.write", ["path": path, "data": data.subdata(in: sent..<end).base64EncodedString(), "offset": sent, "size": data.count])
            // A core from before pieces wrote this one whole at `path`: the write below puts it right.
            guard wrote["size"] as? Int == end else { break }
            sent = end
            progress(Double(sent) / Double(data.count))
        }
        if sent < data.count || data.isEmpty { _ = try await ask("fs.write", ["path": path, "data": data.base64EncodedString()]) }
        return path
    }
}

/// The system camera, for a photo to attach.
struct CameraPicker: UIViewControllerRepresentable {
    let taken: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.taken(image) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}
