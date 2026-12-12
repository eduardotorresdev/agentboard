import SwiftUI
import UniformTypeIdentifiers

/// A chat message's pictures opened large. They aren't on the board; marks drawn on them go back
/// to the chat, to the agent that sent them (`sender`; nil for the user's own).
struct ChatGallery {
    let media: Media
    let chat: UUID
    let message: UUID
    let sender: UUID?
}

extension HostLink {
    /// The message's pictures (`urls`, the phone's copies) as a gallery to open, its id the message's, so marks left
    /// unsent are there when it opens again.
    func chatGallery(_ urls: [URL], of message: ChatMessage, named name: String, in worktree: String) -> Media? {
        let files = urls.enumerated().compactMap { index, url -> String? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            let file = "chat-\(message.id.uuidString)-\(index).\(url.pathExtension)"
            keep(data, as: file)
            return file
        }
        guard let first = files.first else { return nil }
        let media = Media(id: message.id, worktree: worktree, name: name, frame: .zero, file: first,
                          stack: files.dropFirst().map { Media.Picture(file: $0, pixelSize: nil) })
        chatGalleries[message.id] = ChatGallery(media: media, chat: message.chat, message: message.id, sender: message.mine ? nil : message.agent)
        return media
    }
}

/// A message's pictures as the board shows a gallery: the first on top, the others piled behind it, turned a little,
/// like cards. A tap opens them large.
struct ChatPictures: View {
    let link: HostLink
    let message: ChatMessage
    /// The pictures, with their place among the message's files.
    let pictures: [(index: Int, path: String)]
    let open: ([URL]) -> Void
    @State private var faces: [Int: UIImage] = [:]
    @State private var opening = false

    static func isPicture(_ path: String) -> Bool {
        UTType(filenameExtension: (path as NSString).pathExtension)?.conforms(to: .image) == true
    }

    var body: some View {
        let width: CGFloat = 220
        let height = faces[0].map { min(220, width * $0.size.height / max($0.size.width, 1)) } ?? 160
        Button(action: openAll) {
            ZStack {
                ForEach(Array(pictures.indices.dropFirst().prefix(3).reversed()), id: \.self) { place in
                    let depth = place - 1, side: CGFloat = depth % 2 == 0 ? 1 : -1
                    face(place, width: width, height: height)
                        .rotationEffect(.degrees(side * (2.5 + Double(depth))))
                        .offset(x: side * CGFloat(depth + 1) * 3, y: CGFloat(depth + 1) * 5)
                }
                face(0, width: width, height: height)
                    .overlay(alignment: .topTrailing) {
                        if pictures.count > 1 {
                            Text(verbatim: "\(pictures.count)")
                                .font(Theme.Font.caption.monospacedDigit().weight(.bold))
                                .foregroundStyle(Theme.onAccent)
                                .padding(.horizontal, 7)
                                .frame(minWidth: 22, minHeight: 22)
                                .background(Theme.accent, in: Capsule())
                                .padding(8)
                        }
                    }
                    .overlay { if opening { ProgressView().tint(Theme.ink) } }
            }
            .padding(.bottom, pictures.count > 1 ? 14 : 0)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(pictures.count == 1 ? "Picture" : "\(pictures.count) pictures")
        .accessibilityHint("Opens the pictures large: zoom, move and mark them for the agent.")
        .task(id: pictures.map(\.path)) {
            for place in pictures.indices.prefix(4) {
                guard let url = await local(place) else { continue }
                faces[place] = UIImage(contentsOfFile: url.path)
            }
        }
    }

    private func face(_ place: Int, width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            Theme.surfaceDeep
            if let image = faces[place] { Image(uiImage: image).resizable().scaledToFill() }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }

    private func local(_ place: Int) async -> URL? {
        let picture = pictures[place]
        return await ChatFile.bring(picture.path, to: ChatFile.copy(of: message, index: picture.index, path: picture.path), link: link)
    }

    private func openAll() {
        guard !opening else { return }
        opening = true
        Task {
            var urls: [URL] = []
            for place in pictures.indices { if let url = await local(place) { urls.append(url) } }
            if !urls.isEmpty { open(urls) }
            opening = false
        }
    }
}
