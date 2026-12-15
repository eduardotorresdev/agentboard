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
    // Mac build (docs/mac-build.md). `build.run` reads `project` as the Xcode project path in the repo.
    public var id: String?
    public var remote: String?
    public var state: String?
    public var action: String?
    public var scheme: String?
    public var workspace: String?
    public var destination: String?
    public var configuration: String?
    public var archive: String?
    public var method: String?
    public var ipa: String?
    public var version: String?
    public var build: String?
    public var patch: Data?
    public var slot: Int?
    /// `build.run` with destination `simulator`: the UDID of the caller's simulator card.
    public var device: String?
    /// `build.run` with destination `simulator`: the product to take (`Name.app`) when several are built.
    public var app: String?
    /// `build.run`: who asked, a host's id or `local`.
    public var owner: String?
    /// `build.run`: the app's folder inside the repository, the root when left out.
    public var directory: String?
    /// `build.sign` on the Mac: the key the app read from its Keychain (only the app reads it).
    public var appStoreKey: AppStoreKey?
    // Project network (docs/project-network.md). On the wire: `network`, `vpn_profile`, `vpn_secret`, `profile_id`.
    /// The project's network, sent with every intent about a project that isn't on the host's.
    public var network: ProjectNetwork?
    /// `network.profile.set`: the profile, without its secret.
    public var vpnProfile: VpnProfile?
    /// `network.profile.set`: its secret, when it changed.
    public var vpnSecret: VpnSecret?
    /// `network.profile.remove`.
    public var profileId: String?
    /// `workspace.create` and `workspace.list`: an organization's id.
    public var organization: String?

    enum CodingKeys: String, CodingKey {
        case project, origin, name, branch, base, worktree, force, message, path, paths, depth, range, hash, data, offset, size, files,
             id, remote, state, action, scheme, workspace, destination, configuration, archive, method, ipa, version, build, patch, slot, device, app, owner, directory,
             appStoreKey, network, organization
        case vpnProfile = "vpn_profile"
        case vpnSecret = "vpn_secret"
        case profileId = "profile_id"
    }

    public init(project: String? = nil, origin: String? = nil, name: String? = nil, branch: String? = nil, base: String? = nil,
                worktree: String? = nil, force: Bool? = nil, message: String? = nil, path: String? = nil, paths: [String]? = nil,
                depth: Int? = nil, range: IntentRange? = nil, hash: String? = nil, data: Data? = nil, offset: Int? = nil,
                size: Int? = nil, files: Bool? = nil, id: String? = nil, remote: String? = nil, state: String? = nil, action: String? = nil, scheme: String? = nil, workspace: String? = nil, destination: String? = nil, configuration: String? = nil, archive: String? = nil, method: String? = nil, ipa: String? = nil, version: String? = nil, build: String? = nil, patch: Data? = nil, slot: Int? = nil, device: String? = nil, app: String? = nil, owner: String? = nil, directory: String? = nil, appStoreKey: AppStoreKey? = nil,
                network: ProjectNetwork? = nil, vpnProfile: VpnProfile? = nil, vpnSecret: VpnSecret? = nil, profileId: String? = nil, organization: String? = nil) {
        self.project = project; self.origin = origin; self.name = name; self.branch = branch; self.base = base
        self.worktree = worktree; self.force = force; self.message = message; self.path = path; self.paths = paths
        self.depth = depth; self.range = range; self.hash = hash; self.data = data; self.offset = offset; self.size = size
        self.files = files
        self.id = id
        self.remote = remote
        self.state = state
        self.action = action
        self.scheme = scheme
        self.workspace = workspace
        self.destination = destination
        self.configuration = configuration
        self.archive = archive
        self.method = method
        self.ipa = ipa
        self.version = version
        self.build = build
        self.patch = patch
        self.slot = slot
        self.device = device
        self.app = app
        self.owner = owner
        self.directory = directory
        self.appStoreKey = appStoreKey
        self.network = network
        self.vpnProfile = vpnProfile
        self.vpnSecret = vpnSecret
        self.profileId = profileId
        self.organization = organization
    }
}

/// The App Store Connect key; its description is redacted so it never reaches a log.
public struct AppStoreKey: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var keyId: String
    public var issuerId: String
    public var teamId: String
    /// The `.p8` contents.
    public var p8: String
    public init(keyId: String, issuerId: String, teamId: String, p8: String) { self.keyId = keyId; self.issuerId = issuerId; self.teamId = teamId; self.p8 = p8 }
    public var description: String { "AppStoreKey(redacted)" }
    public var debugDescription: String { description }
}

public struct IntentRange: Codable, Sendable, Equatable {
    public var offset: Int
    public var length: Int
    public init(offset: Int, length: Int) { self.offset = offset; self.length = length }
}

public struct IntentProgress: Codable, Sendable, Equatable {
    public var step: String
    public var share: Double?
    /// `build.*`: one output line.
    public var line: String?
    public init(step: String, share: Double? = nil, line: String? = nil) { self.step = step; self.share = share; self.line = line }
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
    /// Made by the app (locked with `Git.lockReason`), so a workspace; agents' own worktrees aren't.
    public var workspace: Bool?
    public init(path: String, branch: String?, workspace: Bool = false) {
        self.path = path; self.branch = branch; self.workspace = workspace ? true : nil
    }
}

/// A loose workspace: a plain folder of no project, kept by the core of the machine it is on.
public struct IntentWorkspace: Codable, Sendable, Equatable {
    public var path: String
    public var organization: String
    public var title: String?
    public init(path: String, organization: String, title: String? = nil) {
        self.path = path; self.organization = organization; self.title = title
    }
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
    /// `workspace.create` (the new one) and `workspace.list`.
    public var workspaces: [IntentWorkspace]?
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
    public var id: String?
    public var exit: Int?
    public var diagnostics: [BuildDiagnostic]?
    public var tests: [BuildTest]?
    public var artifacts: [BuildArtifact]?
    public var command: [String]?
    public var state: String?
    public var xcode: String?
    /// `build.run`: the build's last output lines, when it failed with no diagnostics.
    public var log: [String]?
    public var identity: String?
    public var profiles: [String]?
    public var buildNumber: String?
    public var processing: String?
    public var review: String?
    /// `network.status`: every project's network on the host.
    public var networks: [NetworkStatus]?

    enum CodingKeys: String, CodingKey {
        case path, branch, warning, folder, start, problem, worktrees, workspaces, changedFiles, unpushedCommits, ahead, behind, changed,
             result, entries, data, files, paths, size, id, exit, diagnostics, tests, artifacts, command, state, xcode, log, identity,
             profiles, buildNumber, processing, review, networks
        case localPath = "local_path"
    }

    public init(path: String? = nil, branch: String? = nil, warning: String? = nil, folder: String? = nil, start: String? = nil,
                problem: String? = nil, worktrees: [IntentWorktree]? = nil, changedFiles: Int? = nil, unpushedCommits: Int? = nil,
                ahead: Int? = nil, behind: Int? = nil, changed: Int? = nil, result: String? = nil, entries: [IntentEntry]? = nil,
                data: Data? = nil, localPath: String? = nil, files: [String: String]? = nil, paths: [String]? = nil, size: Int? = nil, id: String? = nil, exit: Int? = nil, diagnostics: [BuildDiagnostic]? = nil, tests: [BuildTest]? = nil, artifacts: [BuildArtifact]? = nil, command: [String]? = nil, state: String? = nil, xcode: String? = nil, log: [String]? = nil, identity: String? = nil, profiles: [String]? = nil, buildNumber: String? = nil, processing: String? = nil, review: String? = nil, networks: [NetworkStatus]? = nil, workspaces: [IntentWorkspace]? = nil) {
        self.path = path; self.branch = branch; self.warning = warning; self.folder = folder; self.start = start
        self.workspaces = workspaces
        self.problem = problem; self.worktrees = worktrees; self.changedFiles = changedFiles; self.unpushedCommits = unpushedCommits
        self.ahead = ahead; self.behind = behind; self.changed = changed; self.result = result; self.entries = entries
        self.data = data; self.localPath = localPath; self.files = files; self.paths = paths; self.size = size
        self.id = id
        self.exit = exit
        self.diagnostics = diagnostics
        self.tests = tests
        self.artifacts = artifacts
        self.command = command
        self.state = state
        self.xcode = xcode
        self.log = log
        self.identity = identity
        self.profiles = profiles
        self.buildNumber = buildNumber
        self.processing = processing
        self.review = review
        self.networks = networks
    }
}

public struct BuildDiagnostic: Codable, Sendable, Equatable {
    /// Relative to the repo root.
    public var file: String
    public var line: Int
    public var column: Int
    /// `error`, `warning` or `note`.
    public var severity: String
    public var message: String
}

public struct BuildTest: Codable, Sendable, Equatable {
    public var name: String
    public var file: String
    public var line: Int
    public var message: String
    /// An artifact id: the UI test's screenshot at the failure.
    public var screenshot: String?
}

public struct BuildArtifact: Codable, Sendable, Equatable {
    public var id: String
    /// `xcresult`, `archive`, `ipa`, `app`, `screenshot`, `log`.
    public var kind: String
    public var path: String
    public var size: Int
}
