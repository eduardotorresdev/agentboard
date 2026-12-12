import SwiftUI

/// A file tree card, full screen: its worktree's folders one level at a time, and a file opened
/// with the Mac's highlighter. Read where the files are, through the host's core (`fs.list`, `fs.read`).
struct FileTreePage: View {
    let link: HostLink
    let name: String
    let root: String

    var body: some View {
        FolderList(link: link, path: root)
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
    }
}

/// One entry of `fs.list`.
struct FileEntry: Identifiable, Hashable {
    let name: String
    let isFolder: Bool
    let size: Int?
    var id: String { name }

    /// Folders first, then files, each by name, as the Mac's tree sorts them; dotfiles stay.
    static func parse(_ result: [String: Any]) -> [FileEntry] {
        let entries = (result["entries"] as? [[String: Any]] ?? []).compactMap { entry -> FileEntry? in
            guard let name = entry["name"] as? String, entry["kind"] as? String != "missing" else { return nil }
            return FileEntry(name: name, isFolder: entry["kind"] as? String == "folder", size: entry["size"] as? Int)
        }
        return entries.sorted { ($0.isFolder ? 0 : 1, $0.name.lowercased()) < ($1.isFolder ? 0 : 1, $1.name.lowercased()) }
    }
}

private struct FolderList: View {
    let link: HostLink
    let path: String
    @State private var entries: [FileEntry]?
    @State private var problem: String?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if let problem {
                    Text(problem).font(Theme.Font.body).foregroundStyle(Theme.danger).padding(16)
                } else if let entries {
                    if entries.isEmpty {
                        Text("Empty folder").font(Theme.Font.body).foregroundStyle(Theme.inkMuted).padding(16)
                    }
                    ForEach(entries) { entry in
                        let full = (path as NSString).appendingPathComponent(entry.name)
                        NavigationLink {
                            if entry.isFolder {
                                FolderList(link: link, path: full).navigationTitle(entry.name).navigationBarTitleDisplayMode(.inline)
                            } else {
                                FileContent(link: link, path: full, name: entry.name)
                            }
                        } label: {
                            row(entry)
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    ProgressView().tint(Theme.inkMuted).frame(maxWidth: .infinity).padding(24)
                }
            }
            .padding(12)
        }
        .background(Theme.canvas)
        .task(id: path) { await load() }
        .refreshable { await load() }
    }

    private func row(_ entry: FileEntry) -> some View {
        HStack(spacing: 10) {
            Image(systemName: entry.isFolder ? "folder.fill" : "doc.text")
                .font(Theme.Font.label).foregroundStyle(entry.isFolder ? Theme.accentText : Theme.inkMuted)
                .frame(width: 20)
            Text(entry.name).font(Theme.Font.body).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            if let size = entry.size, !entry.isFolder {
                Text(Int64(size), format: .byteCount(style: .file)).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
            }
        }
        .padding(.horizontal, 12).frame(minHeight: 44)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        .contentShape(Rectangle())
    }

    private func load() async {
        do {
            let listed = FileEntry.parse(try await link.ask("fs.list", ["path": path, "depth": 1]))
            withAnimation(.smooth) { entries = listed; problem = nil }
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// A file's text, highlighted; past 2 MB only its start, and binary files say so.
private struct FileContent: View {
    let link: HostLink
    let path: String
    let name: String
    static let limit = 2 * 1024 * 1024
    @State private var lines: [AttributedString]?
    @State private var problem: String?

    var body: some View {
        Group {
            if let problem {
                Text(problem).font(Theme.Font.body).foregroundStyle(Theme.inkMuted).padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let lines {
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(lines.indices, id: \.self) { index in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text("\(index + 1)").foregroundStyle(Theme.faint).frame(minWidth: 32, alignment: .trailing)
                                Text(lines[index]).fixedSize()
                            }
                            .font(.system(size: 12, design: .monospaced))
                        }
                    }
                    .padding(12)
                    .textSelection(.enabled)
                }
            } else {
                ProgressView().tint(Theme.inkMuted).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.surface)
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: path) {
            do {
                let result = try await link.ask("fs.read", ["path": path, "range": ["offset": 0, "length": Self.limit]])
                let data = (result["data"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
                guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
                    problem = "This file isn't text."
                    return
                }
                let split = text.components(separatedBy: "\n")
                lines = split.count > SyntaxHighlighter.maxLines
                    ? split.map { var plain = AttributedString($0); plain.foregroundColor = Theme.ink; return plain }
                    : SyntaxHighlighter.highlight(split, fileName: name)
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
