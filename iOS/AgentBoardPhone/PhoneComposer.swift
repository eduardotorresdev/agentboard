import ComposerKit
import PhotosUI
import SwiftUI

extension HostLink {
    /// What a composer on `worktree`'s board gets from this host, whether it writes to an agent or a chat.
    func composerTarget(_ id: UUID, in worktree: String, placeholder: String,
                        send: @escaping (NSAttributedString, [String], Bool) -> String?) -> ComposerTarget {
        var target = ComposerTarget(id: id, placeholder: placeholder, send: send)
        target.notice = composerNotices[id]
        target.clearNotice = { self.composerNotices[id] = nil }
        target.uploads = uploads[id] ?? []
        target.elements = { self.mentionables(in: worktree, except: id) }
        target.remote = { query in self.agentsElsewhere(than: worktree).filter { $0.matches(query) }.map(PickerItem.remote) }
        target.takes = { $0.hasImages || !$0.hasStrings && $0.hasURLs }
        target.attach = { self.attach(PendingAttachment.pasted(from: $0), to: id) }
        target.attachFiles = { self.attach(PendingAttachment.read($0), to: id) }
        return target
    }

    /// The agents of this host's other worktrees, for `@@`.
    // shortcut: this host's agents only; the Mac's list spans every host of the organization.
    func agentsElsewhere(than worktree: String) -> [RemoteAgent] {
        cards.filter { $0.runner == nil && $0.worktree != worktree }.map { card in
            RemoteAgent(project: nil, worktree: (card.worktree as NSString).lastPathComponent, isBoard: LooseWorkspace.organization(of: card.worktree) != nil,
                        agent: BoardMention(name: card.name, type: "agent", id: card.id, provider: card.providerID), path: card.worktree)
        }
    }

    /// The agents of other worktrees a draft mentions: it goes to them instead of to the one it was written under.
    func elsewhere(in draft: NSAttributedString, than worktree: String) -> [Card] {
        BoardMention.mentions(in: draft).compactMap { mention in
            cards.first { $0.id == mention.id && $0.runner == nil && $0.worktree != worktree }
        }
    }

    /// Copies files to the host, one after the other, and adds them to the composer's next message.
    func attach(_ files: [PendingAttachment], to id: UUID) {
        let fits = files.filter { $0.data.count <= PendingAttachment.limit }
        if fits.count < files.count { composerNotices[id] = String(localized: "Files over 16 MB were left out.") }
        let sending = fits.map { (file: $0, upload: Upload(name: $0.name)) }
        uploads[id, default: []] += sending.map(\.upload)
        Task {
            for (file, upload) in sending {
                do { ComposerDrafts.add([try await uploadAttachment(file.data, named: file.name)], to: id) } catch {
                    composerNotices[id] = String(localized: "Couldn't attach \(file.name): \(error.localizedDescription)")
                }
                uploads[id]?.removeAll { $0.id == upload.id }
            }
        }
    }
}

/// Picks what goes with the next message: the pasteboard, files, a photo or the camera.
struct AttachMenu: View {
    let link: HostLink
    let id: UUID
    @State private var choosing: Choice?
    @State private var photo: PhotosPickerItem?

    private enum Choice { case file, photo, camera }

    var body: some View {
        Menu {
            Button { link.attach(PendingAttachment.pasted(), to: id) } label: { Label("Paste", systemImage: "doc.on.clipboard") }
            Button { choosing = .file } label: { Label("File", systemImage: "doc") }
            Button { choosing = .photo } label: { Label("Photo", systemImage: "photo") }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button { choosing = .camera } label: { Label("Camera", systemImage: "camera") }
            }
        } label: { ComposerButton(symbol: "paperclip") }
        .fileImporter(isPresented: showing(.file), allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            link.attach(PendingAttachment.read((try? result.get()) ?? []), to: id)
        }
        .photosPicker(isPresented: showing(.photo), selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            Task {
                let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                guard let data = try? await item.loadTransferable(type: Data.self) else {
                    return link.composerNotices[id] = String(localized: "Couldn't attach the picture.")
                }
                link.attach([PendingAttachment(name: "picture.\(ext)", data: data)], to: id)
            }
        }
        .fullScreenCover(isPresented: showing(.camera)) {
            CameraPicker { image in
                if let data = image.jpegData(compressionQuality: 0.85) { link.attach([PendingAttachment(name: "photo.jpg", data: data)], to: id) }
            }
            .ignoresSafeArea()
        }
    }

    private func showing(_ choice: Choice) -> Binding<Bool> {
        Binding { choosing == choice } set: { if !$0, choosing == choice { choosing = nil } }
    }
}

extension ComposerStyle {
    /// The phone's look, set as the app starts: the Mac's colors, the system's text size and targets of 44 points.
    @MainActor static var phone: ComposerStyle {
        var style = ComposerStyle()
        (style.ink, style.muted, style.caret) = (Theme.ink, Theme.inkMuted, Theme.accentText)
        (style.accent, style.onAccent, style.accentSoft, style.pill) = (Theme.accent, Theme.onAccent, Theme.accentSoft, Theme.accentTint)
        (style.well, style.control) = (Theme.surfaceDeep, Theme.surface)
        (style.body, style.label, style.caption) = (Theme.Font.body, Theme.Font.label, Theme.Font.caption)
        let font = UIFont.preferredFont(forTextStyle: .body)
        (style.textSize, style.pillSize, style.lineHeight) = (font.pointSize, font.pointSize - 2, ceil(font.lineHeight) + 2)
        (style.height, style.rowHeight) = (max(44, style.lineHeight + 18), 44)
        (style.radius, style.listRadius, style.rowRadius) = (22, Theme.Radius.card, Theme.Radius.control)
        style.icon = { item, size, _ in MainActor.assumeIsolated { item.icon(size: size) } }
        style.tile = { AnyView(ProjectTile(name: $0).scaleEffect(16 / ProjectTile.size).frame(width: 16, height: 16)) }
        return style
    }
}

extension PickerItem {
    @MainActor private static var icons: [String: CGImage] = [:]

    /// The board's cards' icon, drawn once, sharp on a 3x screen.
    @MainActor func icon(size: CGFloat) -> CGImage? {
        let provider = agentProvider.map { $0 ?? "claude" }
        let key = "\(provider ?? symbol)|\(size)"
        if let cached = Self.icons[key] { return cached }
        let renderer = ImageRenderer(content: Group {
            if let provider { AgentIcon(providerID: provider) } else {
                Image(systemName: symbol).resizable().scaledToFit().fontWeight(.semibold).foregroundStyle(Theme.inkMuted)
            }
        }.frame(width: size, height: size))
        renderer.scale = 3
        let image = renderer.cgImage
        Self.icons[key] = image
        return image
    }
}
