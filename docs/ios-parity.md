# iOS parity with the Mac app

The phone (`iOS/AgentBoardPhone`) should do what the Mac app (`Sources/AgentBoard`) does.
Board order lives on the kanban post-its; this file is the gap map the tasks come from.

## How the phone talks to the Mac

- `HostLink.swift`: `CoreClient` over a sealed `HostChannel`. Mac → phone is decoded by
  `BoardSnapshot` / `BoardUpdate` (`BoardWire.swift`); phone → Mac is `BoardSay`.
  Protocol types: `Sources/Orchestration/BoardProtocol.swift`, Rust `core/crates/orchestration/src/board_protocol.rs`.
- Host stats: `client.onHost` (`HostStats`). Files and usage: shell scripts through `link.run`.
- `Element.streams` (`BoardWire.swift`, used in `CanvasView.swift`) drops every element that is not a browser or simulator.
- `BoardRequest.intent(id:intent:args:)` (answered by `BoardEvent.answer` / `progress`) is unused on the phone.

## Gaps

| Feature (Mac files) | Phone today | Wire |
|---|---|---|
| Loose workspaces (`LooseWorkspace.swift`, `WorktreeTitle.swift`) | Shown as project-less folders; no title/icon, can't create | Needs a request or `link.run mkdir` with `LooseWorkspace.contains` rule |
| Organization switcher (`OrganizationSwitcher.swift`, `OrganizationMenuModel.swift`) | Chips + paging; no waiting/crashed dot, no editor | Dot: data already there (`attention`, `decisions`) |
| Caffeinate / "onda do pilão" (`Caffeinate.swift`, `SidebarFooter.swift`) | None | No message; new request + state, or `link.run caffeinate` on macOS hosts |
| Compute (`Account/HostsControl.swift`, `ComputeIcon.swift`, `HostServersSheet.swift`) | Strip + stats; no animated monitor, sync state, trust, MCP servers | Stats already in `HostStats` |
| Usage (`Board/*UsageClient.swift`) | Claude only (`Footer.swift`) | Host scripts per provider |
| Drawing (`Board/Sketch*.swift`, `AgentStore+Sketches.swift`) | None | Sent: `BoardState.sketches`, `sketch`, `sketchesRemoved`; back: `setSketch`, `removeSketches` |
| Chat card (`Chats/*`) | Filtered out | Frame only (`ElementInfo` kind `chat`); messages need new events |
| Event sources (`EventSources/*`) | None | Sent: `eventSources`, `eventSourceAdded/Updated/Removed`; back: add/update/remove, `regenerateEventSecret`, `setEventRule` |
| File tree (`FileTree/*`) | Filtered out | Sent: `fileTrees`, `fileTreeAdded/Updated/Removed`; contents via intents `fs.list`, `fs.read`, `fs.index` |
| Pictures (`Images/*`) | Shown/moved/renamed/deleted; can't add; no previews | `wantMedia`, `image(file:preview:blurHash:)`, `addImage` + `fs.write` |
| Picture marks (`ImageMarks.swift`) | None | `deliver(from:text:to:)` with marked copy |
| Picture groups | None | Sent: `imageGroups`; back: `setImageGroup`, `removeImageGroup` |
| Browsers / simulators | Watch and drive; can't create | Mac-only; new request |
| Runners (`RunnerDialog.swift`) | Command only; no name/folder/script picker | `addCard` with `runner.directory` |
| Composer (`AgentComposer.swift`) | `@` mentions; no `@@`, no attachments | `deliver`, relay elements |
| Search palette (`Search/*`) | None | Phone-side only |
| Canvas templates (`TemplatesMenu.swift`, `CanvasTemplate.swift`) | None | Mac database only; new request |
| Git actions (`ProjectStore.swift`) | Create project/clone/worktree only | Intents `worktree.remove`, `git.pull`, `git.commitAndPush`, `git.status` |

Already at parity: post-its, decisions, Needs you, zen, terminals, empty-canvas blob.
