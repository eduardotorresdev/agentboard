import AgentRuntime
import Foundation

/// What agents memorize about a project, shared by every worktree of it on every machine: one
/// folder per project and organization, `<data folder>/organizations/<id>/memory/<slug>`, named
/// after the project's key (its `origin` normalized, else its first commit), which every clone
/// of the project has. An agent that keeps a memory (`AgentProvider.keepsMemory`) is pointed
/// at it when it starts; what it kept per folder before is merged in once. A host keeps the
/// same folders, synced with this Mac's (see "Project memory" in docs/hosts.md).
package enum ProjectMemory {
    /// One memory file, as it travels between machines: `modified` in milliseconds since 1970,
    /// so both sides compare the same numbers.
    package struct File: Codable, Equatable, Sendable {
        package let name: String
        package let modified: Int64
        package let data: Data

        package init(name: String, modified: Int64, data: Data) {
            self.name = name
            self.modified = modified
            self.data = data
        }
    }

    /// A file larger than this isn't a memory note: it never travels.
    package static let fileLimit = 1024 * 1024

    /// The project's key, from its `origin` URL (any form of it: `git@host:a/b.git` is
    /// `https://host/a/b`) or, when it has none or it is a folder on this machine, its first
    /// commit. Nil when it has neither.
    package static func key(origin: String?, firstCommit: String?) -> String? {
        if let origin, !origin.hasPrefix("file:") {
            let normalized = Git.normalized(origin).lowercased()
            if !normalized.isEmpty, !["/", ".", "~"].contains(where: normalized.hasPrefix) { return normalized }
        }
        return firstCommit.map { "commit/" + $0 }
    }

    /// The worktree's project key, asking its git.
    package static func key(of worktree: String) -> String? {
        let git = { (arguments: [String]) in
            (try? Git.run(["-C", worktree] + arguments, cancellable: false, timeout: 10))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // A project with several roots (merged histories) takes the smallest, as every clone does.
        let first = git(["rev-list", "--max-parents=0", "HEAD"])?.split(separator: "\n").map(String.init).min()
        return key(origin: git(["remote", "get-url", "origin"]).flatMap { $0.isEmpty ? nil : $0 }, firstCommit: first)
    }

    /// The key as a folder name: `/` is `+`, anything else not a letter, digit, `.`, `_` or `-` is `-`.
    package static func slug(_ key: String) -> String {
        String(key.map { $0 == "/" ? "+" : isSlugCharacter($0) ? $0 : "-" })
    }

    /// Whether `text` can be a project's folder name: what a host says one is goes no further.
    package static func isSlug(_ text: String) -> Bool {
        !text.isEmpty && !text.hasPrefix(".") && text.allSatisfy { $0 == "+" || isSlugCharacter($0) }
    }

    private static func isSlugCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || "._-".contains(character))
    }

    package static func folder(slug: String, organization: UUID?) -> URL {
        OrganizationHome.folder(organization ?? OrganizationHome.defaultID)
            .appendingPathComponent("memory", isDirectory: true).appendingPathComponent(slug, isDirectory: true)
    }

    /// The worktree's project memory folder, made if needed, with what Claude Code kept for the
    /// worktree (and for its repository's main folder) under `claudeDirectory` (`~/.claude` when
    /// nil) merged in the first time. Nil when the worktree has no project key.
    package static func prepare(worktree: String, organization: UUID?, claudeDirectory: URL?) -> URL? {
        guard let key = key(of: worktree) else { return nil }
        let folder = folder(slug: slug(key), organization: organization)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let projects = (claudeDirectory ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude"))
            .appendingPathComponent("projects", isDirectory: true)
        // Claude Code keeps a linked worktree's memory under its repository's main folder.
        var roots: Set<String> = [worktree]
        if let common = (try? Git.run(["-C", worktree, "rev-parse", "--path-format=absolute", "--git-common-dir"], cancellable: false, timeout: 10))?
            .trimmingCharacters(in: .whitespacesAndNewlines), common.hasSuffix("/.git") {
            roots.insert(String(common.dropLast(5)))
        }
        migrate(roots.sorted().map { projects.appendingPathComponent(escaped($0)).appendingPathComponent("memory") }, into: folder)
        return folder
    }

    /// The name Claude Code gives a folder under its `projects`: every character that isn't an
    /// ASCII letter or digit is `-` (per UTF-16 unit, as it counts them).
    // shortcut: a path whose name passes 200 characters gets a hash in Claude Code; its memory isn't merged in.
    package static func escaped(_ path: String) -> String {
        let kept: [ClosedRange<UInt16>] = [0x30...0x39, 0x41...0x5A, 0x61...0x7A]
        return String(path.utf16.map { unit in kept.contains { $0.contains(unit) } ? Character(Unicode.Scalar(UInt8(unit))) : "-" })
    }

    /// Merges each of `sources` into `folder` once: a source merged before (named in the
    /// memory folder's `.merged`) is left alone, so a note an agent deleted since doesn't come
    /// back. The sources stay as they were.
    static func migrate(_ sources: [URL], into folder: URL) {
        let record = folder.deletingLastPathComponent().appendingPathComponent(".merged")
        let line = { (source: URL) in folder.lastPathComponent + " " + source.path }
        let merged = Set(((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
        let fresh = sources.filter { !merged.contains(line($0)) && FileManager.default.fileExists(atPath: $0.path) }
        guard !fresh.isEmpty else { return }
        for source in fresh { merge(files(in: source), into: folder) }
        let text = (merged.sorted() + fresh.map(line)).joined(separator: "\n") + "\n"
        try? text.write(to: record, atomically: true, encoding: .utf8)
    }

    /// The memory files in `folder`: its regular files, not hidden ones, not larger than `fileLimit`.
    // shortcut: flat, as Claude Code keeps its memory; a subfolder neither travels nor merges.
    package static func files(in folder: URL) -> [File] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        return names.compactMap { name in
            let url = folder.appendingPathComponent(name)
            guard isFileName(name), let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? Int ?? 0) <= fileLimit,
                  let modified = attributes[.modificationDate] as? Date, let data = try? Data(contentsOf: url) else { return nil }
            return File(name: name, modified: milliseconds(modified), data: data)
        }
    }

    /// Writes each of `files` into `folder` that it lacks or has older (last writer wins, by
    /// modification time), keeping the file's time. Never deletes; a newer note stays. Returns
    /// how many it wrote.
    @discardableResult
    package static func merge(_ files: [File], into folder: URL) -> Int {
        let manager = FileManager.default
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var written = 0
        for file in files where isFileName(file.name) && file.data.count <= fileLimit {
            let target = folder.appendingPathComponent(file.name)
            if let mine = (try? manager.attributesOfItem(atPath: target.path))?[.modificationDate] as? Date, milliseconds(mine) >= file.modified { continue }
            let temporary = folder.appendingPathComponent(".\(file.name).\(UUID().uuidString)")
            let modified = Date(timeIntervalSince1970: Double(file.modified) / 1000)
            guard (try? file.data.write(to: temporary)) != nil else { continue }
            // Renamed over it: a link there is replaced, never followed.
            guard (try? manager.setAttributes([.modificationDate: modified], ofItemAtPath: temporary.path)) != nil,
                  rename(temporary.path, target.path) == 0 else {
                try? manager.removeItem(at: temporary)
                continue
            }
            written += 1
        }
        return written
    }

    /// A name in the folder itself, not hidden (where this keeps its own files).
    private static func isFileName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\0")
    }

    private static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
}
