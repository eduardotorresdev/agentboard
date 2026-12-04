import Foundation

/// The arguments of an intent (docs/bus.md, "Intents"): each intent reads the ones it needs.
public struct IntentArgs: Codable, Sendable, Equatable {
    /// A project's folder on the Mac: the key a host finds its clone by.
    public var project: String?
    /// The project's origin URL, so a host can find or make its clone of it.
    public var origin: String?
    public var name: String?
    public var branch: String?
    public var base: String?
    /// A worktree's folder on the core's machine.
    public var worktree: String?
    public var force: Bool?
    public var message: String?
    public var path: String?
    public var paths: [String]?
    public var depth: Int?
    public var range: IntentRange?
    public var hash: String?
    /// `fs.write`: the bytes, until `bulk` streams them (docs/bus.md, step 3).
    public var data: Data?
    /// `fs.write` in pieces: where this piece goes in the file, and the whole file's size; the
    /// file shows at `path` once that many bytes are in.
    public var offset: Int?
    public var size: Int?
    /// `git.status`: also each changed file's state.
    public var files: Bool?

    public init(project: String? = nil, origin: String? = nil, name: String? = nil, branch: String? = nil, base: String? = nil,
                worktree: String? = nil, force: Bool? = nil, message: String? = nil, path: String? = nil, paths: [String]? = nil,
                depth: Int? = nil, range: IntentRange? = nil, hash: String? = nil, data: Data? = nil, offset: Int? = nil,
                size: Int? = nil, files: Bool? = nil) {
        self.project = project; self.origin = origin; self.name = name; self.branch = branch; self.base = base
        self.worktree = worktree; self.force = force; self.message = message; self.path = path; self.paths = paths
        self.depth = depth; self.range = range; self.hash = hash; self.data = data; self.offset = offset; self.size = size
        self.files = files
    }
}

public struct IntentRange: Codable, Sendable, Equatable {
    public var offset: Int
    public var length: Int
    public init(offset: Int, length: Int) { self.offset = offset; self.length = length }
}

public struct IntentProgress: Codable, Sendable, Equatable {
    public var step: String
    public var share: Double?
    public init(step: String, share: Double? = nil) { self.step = step; self.share = share }
}

public struct IntentError: Codable, Sendable, Equatable, LocalizedError {
    /// `invalid` (bad arguments), `failed` (git or the disk said no), `unknown` (no such intent).
    public var code: String
    public var message: String
    public init(code: String, message: String) { self.code = code; self.message = message }
    public var errorDescription: String? { message }
}

public struct IntentWorktree: Codable, Sendable, Equatable {
    public var path: String
    public var branch: String?
    public init(path: String, branch: String?) { self.path = path; self.branch = branch }
}

public struct IntentEntry: Codable, Sendable, Equatable {
    public var name: String
    /// `file`, `folder` or `missing`.
    public var kind: String
    public var size: Int?
    public init(name: String, kind: String, size: Int? = nil) { self.name = name; self.kind = kind; self.size = size }
}

/// What an intent gives back: each intent fills the fields it answers with.
public struct IntentResult: Codable, Sendable, Equatable {
    public var path: String?
    public var branch: String?
    public var warning: String?
    public var folder: String?
    /// `worktree.check`: `existing`, `remote` or `new`.
    public var start: String?
    public var problem: String?
    public var worktrees: [IntentWorktree]?
    public var changedFiles: Int?
    public var unpushedCommits: Int?
    public var ahead: Int?
    public var behind: Int?
    public var changed: Int?
    public var result: String?
    /// `fs.list` (a folder's entries) and `fs.stat` (one per path asked, in order).
    public var entries: [IntentEntry]?
    public var data: Data?
    /// `media.get` on the same disk: where the file is, instead of its bytes.
    public var localPath: String?
    /// `git.status` with `files`: each changed file, relative to the worktree, by its state:
    /// `M` changed, `A` added, `D` deleted, `U` untracked.
    public var files: [String: String]?
    /// `fs.index`: every file of the worktree git knows or would add, relative to it.
    public var paths: [String]?
    /// `fs.write` in pieces: the bytes in so far.
    public var size: Int?

    enum CodingKeys: String, CodingKey {
        case path, branch, warning, folder, start, problem, worktrees, changedFiles, unpushedCommits, ahead, behind, changed,
             result, entries, data, files, paths, size
        case localPath = "local_path"
    }

    public init(path: String? = nil, branch: String? = nil, warning: String? = nil, folder: String? = nil, start: String? = nil,
                problem: String? = nil, worktrees: [IntentWorktree]? = nil, changedFiles: Int? = nil, unpushedCommits: Int? = nil,
                ahead: Int? = nil, behind: Int? = nil, changed: Int? = nil, result: String? = nil, entries: [IntentEntry]? = nil,
                data: Data? = nil, localPath: String? = nil, files: [String: String]? = nil, paths: [String]? = nil, size: Int? = nil) {
        self.path = path; self.branch = branch; self.warning = warning; self.folder = folder; self.start = start
        self.problem = problem; self.worktrees = worktrees; self.changedFiles = changedFiles; self.unpushedCommits = unpushedCommits
        self.ahead = ahead; self.behind = behind; self.changed = changed; self.result = result; self.entries = entries
        self.data = data; self.localPath = localPath; self.files = files; self.paths = paths; self.size = size
    }
}
