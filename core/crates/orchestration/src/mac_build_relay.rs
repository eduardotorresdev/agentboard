use std::path::Path;

use serde_json::{json, Map, Value};

use connections::{Reply, ToolDefinition, ToolProvider, ToolResult, Uuid};

use crate::orchestrator::Turn;

/// The Mac build tools, listed by every core and run by the board (the Mac app), like the
/// simulator tools (see `Turn::relay`). `mac_build` gets its source fields (remote, base, patch,
/// state) from the caller's worktree here, so the board receives them ready.
pub(crate) struct MacBuildRelay;

impl<'a> ToolProvider<Turn<'a>> for MacBuildRelay {
    fn tools(&self, _turn: &mut Turn<'a>, _caller: Uuid) -> Vec<ToolDefinition> {
        let tool = ToolDefinition::with_schema;
        let id = |description: &str| json!({"type": "string", "description": description});
        vec![
            tool(
                "mac_build",
                "Builds, tests or archives your worktree's Xcode project on the Mac: the pushed base plus your uncommitted changes. Waits until it ends; the result has the exit, diagnostics, failing tests and artifacts.",
                json!({"type": "object", "properties": {
                    "action": {"type": "string", "enum": ["build", "test", "archive"], "description": "build checks that it compiles, test runs the tests, archive makes a release archive for mac_sign."},
                    "scheme": {"type": "string"},
                    "project": {"type": "string", "description": "Path of the .xcodeproj in the repo. Found when there is only one."},
                    "workspace": {"type": "string", "description": "Path of the .xcworkspace in the repo, instead of project."},
                    "destination": {"type": "string", "enum": ["device", "macos"], "description": "device by default; test runs on a hidden simulator unless macos."},
                    "configuration": {"type": "string", "description": "Debug by default, Release for archive."},
                }, "required": ["action", "scheme"]}),
            ),
            tool(
                "mac_sign",
                "Signs an archive from mac_build into an .ipa.",
                json!({"type": "object", "properties": {
                    "archive": id("The archive's id from mac_build."),
                    "method": {"type": "string", "enum": ["development", "ad-hoc", "app-store"]},
                }, "required": ["archive", "method"]}),
            ),
            tool(
                "mac_build_status",
                "A Mac build's place in the queue or progress, with its last log lines. Your latest build when id is left out.",
                json!({"type": "object", "properties": {"id": id("The build's id.")}, "required": []}),
            ),
            tool("mac_build_cancel", "Stops a Mac build.", json!({"type": "object", "properties": {"id": id("The build's id.")}, "required": ["id"]})),
        ]
    }

    fn call(&mut self, turn: &mut Turn<'a>, name: &str, arguments: &Map<String, Value>, caller: Uuid, reply: Reply) {
        if !turn.boards.iter().any(|board| turn.tool_boards.contains(board)) {
            return reply.send(ToolResult::error("No Mac is open to build on."));
        }
        let mut arguments = arguments.clone();
        if name == "mac_build" {
            let Some(worktree) = turn.record(caller).map(|agent| agent.worktree.clone()) else {
                return reply.send(ToolResult::error("Only agents on the board can build."));
            };
            // shortcut: git runs on the core's thread; move it off if big diffs stall the board.
            match crate::mac_build_source::source(Path::new(&worktree)) {
                Ok(source) => {
                    for (key, value) in [("remote", source.remote), ("base", source.base), ("patch", source.patch), ("state", source.state)] {
                        arguments.insert(key.to_string(), Value::String(value));
                    }
                }
                Err(error) => return reply.send(ToolResult::error(error)),
            }
        }
        turn.relay(name, &arguments, caller, reply)
    }
}
