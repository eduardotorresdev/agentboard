import AgentRuntime
import Foundation

/// Copies a loose workspace (a plain folder) from one machine to another.
enum WorkspaceTransfer {
    /// What stopped a copy, in words for the user.
    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    // shortcut: whole archive in memory, capped by the host's 64 MiB output limit; stream in pieces when workspaces outgrow it.
    static let archiveLimit = 64 * 1024 * 1024

    /// Packs the folder in `$1` as a gzip tar on stdout, without macOS metadata files.
    static let packScript = """
    if tar --version 2>/dev/null | grep -q bsdtar; then COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata -C "$1" -czf - .; else tar -C "$1" -czf - .; fi
    """

    /// Unpacks a gzip tar from stdin into the folder in `$1`, made if missing.
    static let unpackScript = #"mkdir -p "$1" && tar -C "$1" -xzf -"#

    /// Whether an archive reached the host's output limit, so it was cut short.
    static func isTruncated(_ archive: Data) -> Bool { archive.count >= archiveLimit - 1 }

    /// Copies everything in `source` on `from`'s machine into `destination` on `to`'s machine (made if missing).
    @MainActor
    static func copyFolder(_ source: String, from: AgentStore, to destination: String, on: AgentStore) async throws {
        let packed = try check(await from.run("sh", ["-c", packScript, "sh", source], patience: 16 * 60))
        guard !isTruncated(packed.output) else {
            throw Failure(message: L("The workspace is larger than 64 MB compressed, too large to transfer."))
        }
        _ = try check(await on.run("sh", ["-c", unpackScript, "sh", destination], input: packed.output, bulk: true))
    }

    private static func check(_ ran: CoreClient.Ran?) throws -> CoreClient.Ran {
        guard let ran else { throw Failure(message: L("The host didn't answer.")) }
        guard ran.status == 0 else {
            let text = String(decoding: ran.error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(message: text.isEmpty ? L("The host didn't answer.") : text)
        }
        return ran
    }
}
