import SwiftUI
import UniformTypeIdentifiers

/// A file going with the next message, on its card from the moment it is picked.
public struct Attachment: Identifiable, Equatable {
    public let id = UUID()
    let name: String
    /// Where the agent's machine has it; nil while it is on its way there, and nothing can be sent.
    var path: String?
    /// The share that arrived, shown along the card's bottom edge; nil: no bar.
    var progress: Double?

    /// `name` cut before its extension, which stays: "arquivo-fulano….pdf".
    static func short(_ name: String) -> String {
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        guard base.count > 18 else { return name }
        return base.prefix(16) + "…" + (ext.isEmpty ? "" : "." + ext)
    }

    /// The symbol of a file's kind, by its name.
    public static func symbol(for name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if let symbol = symbols.first(where: { $0.extensions.contains(ext) })?.symbol { return symbol }
        guard let type = UTType(filenameExtension: ext) else { return "doc" }
        return types.first { type.conforms(to: $0.type) }?.symbol ?? "doc"
    }

    /// What the system's types don't tell apart, or get wrong (`.ts` is a video to it).
    static let symbols: [(symbol: String, extensions: Set<String>)] = [
        ("doc.text", ["doc", "docx", "pages", "odt", "rtf"]),
        ("tablecells", ["xls", "xlsx", "csv", "tsv", "numbers", "ods"]),
        ("play.rectangle", ["ppt", "pptx", "key", "odp"]),
        ("curlybraces", ["json", "yaml", "yml", "toml", "xml", "plist"]),
        ("globe", ["html", "htm"]),
        ("paintpalette", ["svg", "psd", "ai", "fig", "sketch"]),
        ("cylinder.split.1x2", ["sql", "sqlite", "db"]),
        ("textformat", ["ttf", "otf", "woff", "woff2"]),
        ("shippingbox", ["dmg", "pkg", "apk", "ipa"]),
        ("chevron.left.forwardslash.chevron.right", ["ts", "tsx", "jsx", "rs", "go", "kt", "vue", "svelte", "css", "scss", "dart"]),
    ]
    static let types: [(symbol: String, type: UTType)] = [
        ("doc.richtext", .pdf), ("photo", .image), ("film", .movie), ("waveform", .audio), ("doc.zipper", .archive),
        ("chevron.left.forwardslash.chevron.right", .sourceCode), ("text.alignleft", .text), ("folder", .folder),
    ]
}

/// The file's kind, its name and a button to leave it out. While it goes to another machine a bar
/// fills along the bottom, over the card so nothing moves, and slides out under its edge once there.
struct AttachmentCard: View {
    let file: Attachment
    let remove: () -> Void

    var body: some View {
        let style = ComposerStyle.shared
        HStack(spacing: 6) {
            Image(systemName: Attachment.symbol(for: file.name)).font(.system(size: 11, weight: .semibold)).foregroundStyle(style.caret)
                .frame(width: 20, height: 20)
                .background(style.accentSoft, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            Text(Attachment.short(file.name)).lineLimit(1)
            Button(action: remove) {
                Image(systemName: "xmark").frame(width: 24, height: ComposerButton.size).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("Remove \(file.name)"))
        }
        .font(style.caption).foregroundStyle(style.ink)
        .padding(.leading, 5).padding(.trailing, 2).frame(height: ComposerButton.size)
        .background(style.control)
        .overlay(alignment: .bottom) {
            if let progress = file.progress {
                Rectangle().fill(style.accentSoft)
                    .overlay { Rectangle().fill(style.accent).scaleEffect(x: progress, anchor: .leading) }
                    .frame(height: 3)
                    .animation(.smooth(duration: 0.4), value: progress)
                    .transition(.asymmetric(insertion: .identity, removal: .move(edge: .bottom)))
                    .accessibilityLabel(L("Sending \(file.name)")).accessibilityValue("\(Int(progress * 100))%")
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: style.rowRadius, style: .continuous))
        .help(file.path ?? file.name)
    }
}
