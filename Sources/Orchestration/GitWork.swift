import Foundation

/// Git work only the app does (its own pulls, removals, commits and other hosts' worktrees);
/// what a core also runs (making projects and worktrees) is in `Orchestration/Git.swift`.
extension Git {
    /// Brings the worktree's branch up to its upstream, when that only moves it forward; throws
    /// what git said otherwise.
    package static func pull(at path: String) throws {
        try run(["-C", path, "pull", "--ff-only"])
    }

    /// Work in a worktree that removing it would lose: changed or untracked files, and commits
    /// no remote branch has.
    package struct PendingWork: Sendable {
        package let changedFiles: Int
        package let unpushedCommits: Int
        package var isEmpty: Bool { changedFiles == 0 && unpushedCommits == 0 }
        package init(changedFiles: Int, unpushedCommits: Int) {
            self.changedFiles = changedFiles
            self.unpushedCommits = unpushedCommits
        }
    }

    package static func pendingWork(at path: String) -> PendingWork {
        let status = (try? run(["-C", path, "--no-optional-locks", "status", "--porcelain"])) ?? ""
        let unpushed = (try? run(["-C", path, "rev-list", "--count", "HEAD", "--not", "--remotes"]))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        return PendingWork(changedFiles: status.split(separator: "\n").count, unpushedCommits: unpushed)
    }

    /// Commits every change in the worktree at `path` and pushes its branch, setting the
    /// upstream when it has none.
    package static func commitAndPush(at path: String, message: String) throws {
        if !(try run(["-C", path, "status", "--porcelain"])).isEmpty {
            try run(["-C", path, "add", "-A"])
            try run(["-C", path, "commit", "-m", message])
        }
        try run(["-C", path, "push", "-u", "origin", "HEAD"])
    }

    /// Removes the worktree at `path` from the repository at `repository`, deleting its folder.
    /// `force` discards its changed and untracked files.
    /// Unlocks it first (worktrees are made locked, see `Git.lockReason`), and locks it again
    /// when it can't be removed.
    package static func removeWorktree(at path: String, from repository: String, force: Bool) throws {
        // Fails on one made before locking, or that someone unlocked: nothing to undo then.
        let unlocked = (try? run(["-C", repository, "worktree", "unlock", "--", path])) != nil
        do {
            try run(["-C", repository, "worktree", "remove"] + (force ? ["--force"] : []) + ["--", path])
        } catch {
            if unlocked { _ = try? run(["-C", repository, "worktree", "lock", "--reason", lockReason, "--", path], cancellable: false) }
            throw error
        }
    }

}
