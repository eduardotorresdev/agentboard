import AppKit
import ChatMarkup
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// A file in a chat message, as messaging apps show one: a picture or a PDF's first page as a
/// preview, any other file as a row with its icon, name, kind and size. A click opens it in its
/// default app; a file on another host comes to this Mac first. An HTML page shows live, as the agent
/// wrote it (`ChatWebPage`, the phone's too), and a click opens it large, to scroll and use.
struct ChatFile: View {
    let path: String
    /// The file on this Mac, fetched from its host when it lives on another.
    let local: () async -> URL?
    @State private var url: URL?
    @State private var preview: NSImage?
    @State private var loading = false
    @State private var missing = false
    /// The user clicked it while it was still on its way.
    @State private var opening = false
    /// How tall the page lays out; the message shows it up to `pageLimit`.
    @State private var pageHeight: CGFloat = 160
    /// The page is open large, over the window.
    @State private var reading = false
    private static let pageLimit: CGFloat = 420

    /// Pictures show piled in a gallery (`ChatPictures`) rather than one by one.
    static func isPicture(_ path: String) -> Bool {
        UTType(filenameExtension: (path as NSString).pathExtension)?.conforms(to: .image) == true
    }

    private var name: String { (path as NSString).lastPathComponent }
    private var type: UTType? { UTType(filenameExtension: (path as NSString).pathExtension) }
    /// Pictures and PDFs show what they hold, so they come at once; other files on a click.
    private var previews: Bool { type?.conforms(to: .image) == true || type?.conforms(to: .pdf) == true || page }
    private var page: Bool { type?.conforms(to: .html) == true }
    private var width: CGFloat { page ? 436 : 240 }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 0) {
                if let preview {
                    Image(nsImage: preview).resizable().scaledToFill()
                        .frame(width: 240, height: min(180, 240 * preview.size.height / max(preview.size.width, 1)))
                        .clipped()
                }
                // Not for the pointer: the conversation scrolls over it, and a click opens it.
                if page, let url {
                    ChatWebPage(url: url, height: $pageHeight).frame(width: width, height: min(pageHeight, Self.pageLimit)).allowsHitTesting(false)
                }
                if preview == nil || type?.conforms(to: .image) != true { row }
            }
            .frame(width: width, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(missing ? L("Couldn't bring the file to this Mac.") : page ? L("Opens the page large, to scroll and use.") : L("Opens \(name) in its default app."))
        .sheet(isPresented: $reading) {
            if let url {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Text(name).font(Theme.Font.heading).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        Button(L("Open in browser")) { NSWorkspace.shared.open(url) }
                            .help(L("Opens the page in your default browser."))
                        Button(L("Close")) { reading = false }.keyboardShortcut(.cancelAction)
                    }
                    .buttonStyle(DialogButtonStyle())
                    .padding(12)
                    ChatWebPage(url: url)
                }
                .frame(width: 960, height: 680)
                .background(Theme.surface)
            }
        }
        .accessibilityLabel(name)
        .task(id: path) {
            guard previews else { return }
            await resolve()
            guard let url, !page else { return }
            preview = await Task.detached { Self.preview(of: url) }.value
        }
    }

    private var row: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(for: type ?? .data)).resizable().frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(Theme.Font.label).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle)
                Text(detail).font(Theme.Font.caption).foregroundStyle(missing ? Theme.danger : Theme.inkMuted).lineLimit(1)
            }
            Spacer(minLength: 0)
            if loading { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    /// Kind and size, as "PDF · 1,2 MB".
    private var detail: String {
        if missing { return L("Unavailable") }
        let kind = (path as NSString).pathExtension.uppercased()
        let size = url.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
            .map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
        return [kind.isEmpty ? nil : kind, size].compactMap { $0 }.joined(separator: " · ")
    }

    private func resolve() async {
        guard url == nil, !loading else { return }
        loading = true
        url = await local()
        loading = false
        missing = url == nil
        if opening, let url { show(url) }
        opening = false
    }

    private func show(_ url: URL) {
        if page { reading = true } else { NSWorkspace.shared.open(url) }
    }

    private func open() {
        if let url {
            show(url)
            return
        }
        opening = true
        Task { await resolve() }
    }

    /// A picture as it is; a PDF as its first page.
    nonisolated static func preview(of url: URL) -> NSImage? {
        guard url.pathExtension.lowercased() == "pdf" else { return NSImage(contentsOf: url) }
        return PDFDocument(url: url)?.page(at: 0)?.thumbnail(of: CGSize(width: 480, height: 360), for: .mediaBox)
    }
}
