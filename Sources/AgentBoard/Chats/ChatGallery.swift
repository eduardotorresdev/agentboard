import AppKit
import Orchestration
import SwiftUI

/// A chat message's pictures opened in the gallery. They aren't on the board; marks drawn on
/// them go back to the chat, to the agent that sent them (`sender`; nil for the user's own).
struct ChatGallery {
    let record: ImageRecord
    let chat: UUID
    let message: UUID
    let sender: UUID?
}

extension AgentStore {
    /// Keeps `urls` (the message's pictures on this Mac) in the pictures folder as the message's
    /// gallery, whose id is the message's, so marks left unsent are there when it opens again.
    func chatGallery(_ urls: [URL], of message: ChatMessage, named name: String, in worktree: String) async -> UUID? {
        let folder = dataFolder
        let stored = await Task.detached { urls.compactMap { try? ImageFiles.store(contentsOf: $0, in: folder) } }.value
        guard let first = stored.first else { return nil }
        let record = ImageRecord(id: message.id, worktree: worktree, name: name, frame: .zero, file: first.file, pixelSize: first.pixelSize,
                                 organization: organizationID,
                                 stack: stored.dropFirst().map { ImageRecord.Picture(file: $0.file, pixelSize: $0.pixelSize) })
        chatGalleries[message.id] = ChatGallery(record: record, chat: message.chat, message: message.id, sender: message.mine ? nil : message.agent)
        return message.id
    }
}

/// A message's pictures as the board shows a gallery: the first on top, the others piled under
/// it, each turned a little, fanned out while hovered. A click opens them in the gallery.
struct ChatPictures: View {
    let paths: [String]
    /// Picture `index` on this Mac, fetched from its host when it lives on another.
    let local: (Int) async -> URL?
    let open: ([URL]) async -> Void
    @State private var faces: [Int: NSImage] = [:]
    @State private var hover = false
    @State private var opening = false
    @State private var missing = false

    private static let width: CGFloat = 240

    var body: some View {
        let piled = Array(paths.indices.dropFirst().prefix(ImageCardLayer.piled))
        let size = faces[0].map { CGSize(width: Self.width, height: min(220, Self.width * $0.size.height / max($0.size.width, 1))) }
            ?? CGSize(width: Self.width, height: 160)
        Button(action: openAll) {
            ZStack {
                ForEach(piled.reversed(), id: \.self) { index in
                    let lean = ImageCardLayer.lean(of: paths[index], at: index - 1, fanned: hover)
                    face(index, size: size).rotationEffect(.radians(lean.angle)).offset(lean.shift)
                }
                face(0, size: size)
                    .overlay(alignment: .topTrailing) {
                        if paths.count > 1 {
                            Text(verbatim: "\(paths.count)")
                                .font(Theme.Font.caption.monospacedDigit().weight(.bold))
                                .foregroundStyle(Theme.onAccent)
                                .padding(.horizontal, 7)
                                .frame(minWidth: 22, minHeight: 22)
                                .background(Theme.accent, in: Capsule())
                                .padding(8)
                        }
                    }
                    .overlay { if opening { ProgressView().controlSize(.small) } }
            }
            .padding(.bottom, piled.isEmpty ? 0 : 14)
        }
        .buttonStyle(.plain)
        .onHover { inside in withAnimation(.bouncy) { hover = inside } }
        .help(missing ? L("Couldn't bring the pictures to this Mac.") : L("Opens the pictures large: zoom, move and mark them for the agent."))
        .accessibilityLabel(paths.count == 1 ? L("Picture") : L("\(paths.count) pictures"))
        .task(id: paths) {
            for index in [0] + piled {
                guard let url = await local(index) else { continue }
                faces[index] = await Task.detached { ChatFile.preview(of: url) }.value
            }
        }
    }

    private func face(_ index: Int, size: CGSize) -> some View {
        Group {
            if let image = faces[index] { Image(nsImage: image).resizable().scaledToFill() } else { Theme.surfaceDeep }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }

    private func openAll() {
        guard !opening else { return }
        opening = true
        Task {
            var urls: [URL] = []
            for index in paths.indices { if let url = await local(index) { urls.append(url) } }
            missing = urls.isEmpty
            if !urls.isEmpty { await open(urls) }
            opening = false
        }
    }
}
