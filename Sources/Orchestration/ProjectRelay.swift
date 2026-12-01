import Connections
import Foundation

/// The project tools and `chat_send`, listed by the core and run by a board: projects live in the board's
/// sidebar (see `Orchestrator.relay`). With no board open, a call says so.
@MainActor
final class ProjectRelay: ToolProvider {
    private unowned let store: Orchestrator

    init(store: Orchestrator) {
        self.store = store
    }

    func tools(for caller: UUID) -> [ToolDefinition] {
        [
            ToolDefinition(
                name: "project_list",
                description: "Lists the projects in the user's sidebar for your organization: name, folder, and worktrees."),
            ToolDefinition(
                name: "project_create",
                description: """
                    Adds a project to the user's sidebar, in your organization. Give `clone` to clone a repository, \
                    or leave it out to start an empty one (git init on main with a first commit). A `path` that \
                    already holds a git repository is added as it is. Needs the board open.
                    """,
                inputSchema: ["type": "object", "properties": [
                    "name": ["type": "string", "description": "Folder name, created under the user's projects folder. Taken from `clone` when left out."],
                    "path": ["type": "string", "description": "Absolute folder instead of `name`."],
                    "clone": ["type": "string", "description": "Repository URL to clone."],
                ] as [String: Any], "required": [String]()]),
            ToolDefinition(
                name: "chat_send",
                description: "Writes to a chat card connected to you, where the user reads it formatted as markdown (headings, lists, code, links). When a message comes from a chat, answer it with this, not in your terminal. Be brief: at most 1500 characters a call and 4000 a message; the user reads it at a glance. Stream a longer answer: send the first part at once with `more`, then add the rest with `continues` (the id the first call returned), so the user sees it as it comes. `chat` names the card, needed only when more than one is connected to you.",
                inputSchema: ["type": "object", "properties": [
                    "text": ["type": "string", "description": "The message, in markdown."],
                    "chat": ["type": "string", "description": "Name or id of the chat card."],
                    "continues": ["type": "string", "description": "Id of your message to add this text to."],
                    "more": ["type": "boolean", "description": "True when more of this message follows."],
                ] as [String: Any], "required": ["text"]]),
        ]
    }

    func call(_ name: String, arguments: [String: Any], caller: UUID) async -> ToolResult {
        await store.relay(name, arguments: arguments, caller: caller)
    }
}
