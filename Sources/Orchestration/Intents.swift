import Foundation

/// What a core does for an intent (docs/bus.md, "Intents"), on its own machine. Blocking: run
/// it off the main thread. The Rust core does the same (core/crates/orchestration/src/intents.rs).
package enum Intents {
    /// Does `intent`; `home` is where clones of other machines' projects go (`<home>/agentboard/projects`).
    /// `progress` hears the long steps (`worktree.create`'s clone and fetch) as they start.
    package static func perform(_ intent: String, _ args: IntentArgs, home: String, dataFolder: URL,
                                progress: (IntentProgress) -> Void = { _ in }) throws -> IntentResult {
        switch intent {
        case "worktree.list":
            guard let repository = try repository(args, home: home, making: false) else { return IntentResult(worktrees: []) }
            guard let listed = Git.worktrees(at: repository, cancellable: false) else { throw failed("\(repository) isn't a git repository.") }
            return IntentResult(path: repository, worktrees: listed.map { IntentWorktree(path: $0.path, branch: $0.branch, workspace: $0.isWorkspace) })
        case "worktree.check":
            let name = try required(args.name, "name")
            guard let repository = try repository(args, home: home, making: false) else {
                // No clone yet: what `worktree.create` will make, judged by the name alone.
                let given = args.branch ?? slug(name), branch = given.isEmpty ? "worktree" : given
                let folder = usualClone(of: try required(args.project, "project"), home: home)
                return IntentResult(branch: branch, folder: Git.worktreeLocation(for: branch, in: folder).path, start: "new")
            }
            return check(name, slug: args.branch, in: repository)
        case "worktree.create":
            let branch = try required(args.branch, "branch")
            guard !branch.hasPrefix("-"), Git.isValidBranchName(branch) else { throw invalid("“\(branch)” isn't a valid branch name.") }
            guard let repository = try repository(args, home: home, making: true, progress: progress) else { throw invalid("The project isn't on this machine.") }
            let isClone = repository != args.project
            if isClone {
                progress(IntentProgress(step: "fetching"))
                try Git.run(["-C", repository, "fetch", "origin"])
            }
            var start: Git.WorktreeStart?
            if let base = args.base, case .newBranch = Git.worktreeStart(for: branch, in: repository) { start = .newBranch(from: base) }
            let made = try Git.createWorktree(branch: branch, in: repository, start: start, fromOrigin: isClone)
            return IntentResult(path: made.path, branch: branch, warning: made.warning)
        case "worktree.remove":
            let worktree = try required(args.worktree, "worktree")
            guard let repository = try repository(args, home: home, making: false) else { throw invalid("The project isn't on this machine.") }
            try Git.removeWorktree(at: worktree, from: repository, force: args.force ?? false)
            return IntentResult()
        case "worktree.pendingWork":
            let pending = Git.pendingWork(at: try required(args.worktree, "worktree"))
            return IntentResult(changedFiles: pending.changedFiles, unpushedCommits: pending.unpushedCommits)
        case "git.status":
            let worktree = try required(args.worktree, "worktree")
            var result = status(of: worktree)
            if args.files == true { result.files = fileStates(in: worktree) }
            return result
        case "git.pull":
            let worktree = try required(args.worktree, "worktree")
            return IntentResult(result: try Git.run(["-C", worktree, "pull", "--ff-only"]).trimmingCharacters(in: .whitespacesAndNewlines))
        case "git.commitAndPush":
            try Git.commitAndPush(at: try required(args.worktree, "worktree"), message: try required(args.message, "message"))
            return IntentResult(result: "pushed")
        case "fs.list":
            // shortcut: one level whatever `depth` says; the file tree asks folder by folder.
            let path = try required(args.path, "path")
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { throw failed("Couldn't read \(path).") }
            return IntentResult(entries: names.sorted().map { entry(($0 as NSString), at: path + "/" + $0) })
        case "fs.stat":
            return IntentResult(entries: try required(args.paths, "paths").map { entry($0 as NSString, at: $0, named: $0) })
        case "fs.read":
            let path = try required(args.path, "path")
            guard let handle = FileHandle(forReadingAtPath: path) else { throw failed("Couldn't read \(path).") }
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(max(args.range?.offset ?? 0, 0)))
            let data = try handle.read(upToCount: min(args.range?.length ?? readLimit, readLimit)) ?? Data()
            return IntentResult(data: data)
        case "fs.index":
            let path = try required(args.path, "path")
            let listed = try Git.run(["-C", path, "ls-files", "-co", "--exclude-standard"], cancellable: false)
            return IntentResult(paths: listed.split(separator: "\n").map(String.init))
        case "fs.write":
            let path = try required(args.path, "path")
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let offset = args.offset { return try writePiece(args.data ?? Data(), at: offset, of: args.size, to: url) }
            try (args.data ?? Data()).write(to: url, options: .atomic)
            return IntentResult()
        case "media.get":
            let file = try required(args.hash, "hash")
            // A plain name inside the pictures folder, never a path out of it.
            guard !file.isEmpty, file != ".", file != "..", (file as NSString).lastPathComponent == file else { throw invalid("No such picture.") }
            let url = ImageFiles.url(of: file, in: dataFolder)
            guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int else { throw failed("No such picture.") }
            guard size <= ImageFiles.maximumBytes else { throw IntentError(code: "tooLarge", message: "Larger than \(ImageFiles.maximumBytes / 1024 / 1024) MB.") }
            return IntentResult(data: try Data(contentsOf: url), localPath: url.path)
        default:
            throw IntentError(code: "unknown", message: "This core can't do “\(intent)”.")
        }
    }

    /// The most `fs.read` answers with at once, until `bulk` streams it (docs/bus.md, step 3).
    package static let readLimit = 16 * 1024 * 1024

    /// The project on this machine: its own folder when no `origin` is given (the board's own
    /// machine); else this machine's clone of `origin` (made when `making`;
    /// nil when missing).
    package static func repository(_ args: IntentArgs, home: String, making: Bool,
                                   progress: (IntentProgress) -> Void = { _ in }) throws -> String? {
        let project = try required(args.project, "project")
        let isHere = FileManager.default.fileExists(atPath: project + "/.git")
        guard let origin = args.origin else { return isHere ? project : nil }
        let usual = usualClone(of: project, home: home), other = usual + "-" + Git.shortHash(of: Git.normalized(origin))
        for folder in [usual, other] where FileManager.default.fileExists(atPath: folder) {
            if Git.originURL(of: folder).map(Git.normalized) == Git.normalized(origin) { return folder }
        }
        guard making else { return nil }
        let clone = FileManager.default.fileExists(atPath: usual) ? other : usual
        try FileManager.default.createDirectory(atPath: (clone as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        progress(IntentProgress(step: "cloning"))
        try Git.run(["clone", "--", origin, clone])
        return clone
    }

    static func usualClone(of project: String, home: String) -> String {
        home + "/agentboard/projects/" + URL(fileURLWithPath: project).lastPathComponent
    }

    /// `worktree.check`: the branch and folder for `name`. The name itself when a branch has
    /// exactly that name; otherwise `slug` (the board's, else this core's) numbered past folders
    /// and branches already taken, compared ignoring case as the volume may. `problem` is a
    /// code the board words: `open` (in `path`), `exists`, `noCommits`, `tooMany`.
    package static func check(_ name: String, slug given: String?, in repository: String) -> IntentResult {
        let locals = (Git.refs("refs/heads/", in: repository) ?? []).map { String($0.dropFirst("refs/heads/".count)) }
        let open = Git.worktrees(at: repository) ?? []
        let same = { (a: String, b: String) in a.caseInsensitiveCompare(b) == .orderedSame }
        func answer(_ branch: String, _ start: Git.WorktreeStart, problem: String? = nil, path: String? = nil) -> IntentResult {
            var result = IntentResult(path: path, branch: branch, folder: Git.worktreeLocation(for: branch, in: repository).path, problem: problem)
            switch start {
            case .existingBranch: result.start = "existing"
            case .remoteBranch(let remote): result.start = "remote"; result.result = remote
            case .newBranch(let base): result.start = "new"; result.result = base
            }
            return result
        }
        if Git.isValidBranchName(name) {
            let start = Git.worktreeStart(for: name, in: repository)
            if case .newBranch = start {} else {
                if let other = open.first(where: { $0.branch.map { same($0, name) } ?? false }) {
                    return answer(name, start, problem: "open", path: other.path)
                }
                if FileManager.default.fileExists(atPath: Git.worktreeLocation(for: name, in: repository).path) {
                    return answer(name, start, problem: "exists")
                }
                return answer(name, start)
            }
        }
        let base = (given ?? slug(name)).isEmpty ? "worktree" : (given ?? slug(name))
        guard Git.headCommit(in: repository) != nil else { return answer(base, .newBranch(from: nil), problem: "noCommits") }
        for number in 1 ... 99 {
            let branch = number == 1 ? base : "\(base)-\(number)"
            // Taken: a folder there, or a branch with this name, inside it ("x/y"), or holding it ("x" for "x/y").
            let clashes = locals.contains { same($0, branch) || $0.lowercased().hasPrefix(branch.lowercased() + "/") || branch.lowercased().hasPrefix($0.lowercased() + "/") }
            guard !clashes, !FileManager.default.fileExists(atPath: Git.worktreeLocation(for: branch, in: repository).path),
                  Git.isValidBranchName(branch) else { continue }
            let start = Git.worktreeStart(for: branch, in: repository)
            guard case .newBranch = start else { continue }
            return answer(branch, start)
        }
        return answer(base, .newBranch(from: nil), problem: "tooMany")
    }

    /// "Fix the Login redirect!" → "fix-the-login-redirect"; other scripts are transliterated
    /// ("Исправить вход" → "ispravit-vhod"). Empty when nothing usable is left (emoji only).
    package static func slug(_ name: String) -> String {
        let latin = name.applyingTransform(StringTransform("Any-Latin; Latin-ASCII; Lower"), reverse: false) ?? name.lowercased()
        var slug = ""
        // Whole words only, up to 60 characters.
        for word in latin.split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) }) {
            let next = slug.isEmpty ? String(word) : slug + "-" + word
            if next.count > 60 { return slug.isEmpty ? String(word.prefix(60)) : slug }
            slug = next
        }
        return slug
    }

    /// `git.status`: the branch (nil when detached), how far it is from its upstream, and how
    /// many files changed.
    package static func status(of worktree: String) -> IntentResult {
        let branch = (try? Git.run(["-C", worktree, "symbolic-ref", "--quiet", "--short", "HEAD"], cancellable: false))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let counts = (try? Git.run(["-C", worktree, "rev-list", "--left-right", "--count", "HEAD...@{upstream}"], cancellable: false))?
            .split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        let changed = (try? Git.run(["-C", worktree, "--no-optional-locks", "status", "--porcelain"], cancellable: false))?.split(separator: "\n").count
        return IntentResult(branch: branch?.isEmpty == false ? branch : nil, ahead: counts?.first ?? 0,
                            behind: counts?.dropFirst().first ?? 0, changed: changed ?? 0)
    }

    /// `git.status`'s `files`: each changed file by its state (see `IntentResult.files`).
    package static func fileStates(in worktree: String) -> [String: String] {
        let output = (try? Git.run(["-C", worktree, "--no-optional-locks", "status", "--porcelain", "-uall"], cancellable: false)) ?? ""
        var states: [String: String] = [:]
        for line in output.split(separator: "\n") where line.count > 3 {
            let code = line.prefix(2)
            var path = String(line.dropFirst(3))
            if let arrow = path.range(of: " -> ") { path = String(path[arrow.upperBound...]) }
            if path.hasPrefix("\""), path.hasSuffix("\""), path.count > 1 { path = String(path.dropFirst().dropLast()) }
            states[path] = code == "??" ? "U" : code.contains("D") ? "D" : code.contains("A") ? "A" : "M"
        }
        return states
    }

    /// `fs.write` in pieces: into `.<name>.part` beside `url`, in order (a piece at 0 starts it
    /// over), renamed to `url` once `size` bytes are in.
    private static func writePiece(_ data: Data, at offset: Int, of size: Int?, to url: URL) throws -> IntentResult {
        let part = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".part")
        if offset == 0 { try Data().write(to: part) }
        guard let handle = try? FileHandle(forWritingTo: part) else { throw failed("Couldn't write \(url.path).") }
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        guard end == UInt64(max(offset, 0)) else { throw invalid("A piece out of order: \(end) bytes in, this one at \(offset).") }
        try handle.write(contentsOf: data)
        let written = offset + data.count
        if let size, written >= size {
            guard rename(part.path, url.path) == 0 else { throw failed("Couldn't write \(url.path).") }
        }
        return IntentResult(size: written)
    }

    private static func entry(_ name: NSString, at path: String, named shown: String? = nil) -> IntentEntry {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { return IntentEntry(name: shown ?? name as String, kind: "missing") }
        let size = isFolder.boolValue ? nil : (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int
        return IntentEntry(name: shown ?? name as String, kind: isFolder.boolValue ? "folder" : "file", size: size)
    }

    private static func required<T>(_ value: T?, _ name: String) throws -> T {
        guard let value else { throw invalid("Missing “\(name)”.") }
        return value
    }

    private static func invalid(_ message: String) -> IntentError { IntentError(code: "invalid", message: message) }
    private static func failed(_ message: String) -> IntentError { IntentError(code: "failed", message: message) }

    /// What a thrown error says on the wire.
    package static func wire(_ error: Error) -> IntentError {
        if let error = error as? IntentError { return error }
        return IntentError(code: "failed", message: (error as? GitError)?.message ?? error.localizedDescription)
    }
}
