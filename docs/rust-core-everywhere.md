# One core: Rust everywhere

The Mac app runs the Swift core (`AgentBoardCore`, `Sources/Orchestration`, ~15k lines); hosts run
the Rust core (`core/crates`, ~34k lines). Every feature is written twice and drifts (chat, removal).
Goal: the Mac app launches the Rust core (`agentboard-host core`, already in the bundle) and the
Swift core is deleted. The app keeps only its client side: `CoreClient`, `CoreLink`, the wire types
of `BoardProtocol`/`BoardDeltas`, `HostChannel`/`HostBus`, `VideoEncoder`, `StreamWire`.

## As-is (from a read of both cores, 2026-12-09)

Same in both (no work): wire protocol (v13, frames, socket path algorithm), all 48 `BoardRequest`
and 40 `BoardEvent` cases, `BoardState`, intents (`worktree.*`, `git.*`, `fs.*`, `media.get`), the
database schema and its migrations (Rust opens a Swift-written database), `makers.json`,
`image-groups.json`, chat, attention, decisions, event sources, transcript context, post-it, layout,
decision, browser, simulator, project and worktree tools, `HostSampler` (Rust has macOS code),
data folder on macOS, terminal engine (byte-compatible port).

Only in Rust (the Mac gains them): `mac_*` and `app_store_*` tools and `build.*`/`release.*`
intents in the core, `host_update`, exec-in-place update that keeps programs as children (exit
status kept), bubblewrap sandbox (Linux only; macOS stays unsandboxed, as today).

### Gaps in Rust, by phase

| # | Gap | Where | Phase |
|---|-----|-------|-------|
| G1 | `element_remove`, `element_disconnect` missing; no user confirmation of removals (`board_confirm_removal`/`board_remove`); `agent_close`/`postit_remove`/`runner_close`/`browser_close`/`simulator_close` skip the rule; no guard against removing your own card; `runner_close` refuses user runners instead of asking; the skill already advertises the tools | `RemovalTools.swift` → `card_tools.rs`, `runner_tools.rs`, `orchestrator.rs` relay | 0 |
| G2 | relayed `*_open` tools don't record `made(element, caller)` | `orchestrator.rs` `relay` | 0 |
| G3 | worktree watcher stamps the project path, not the host's resolved clone: `worktrees` pushes never fire on hosts; global thread never stops; not gated on open boards; no list on the first stamp | `worktree_watch.rs` | 0 (live bug on hosts) |
| G4 | `agent_start` has no `worktree` argument (`worktree_resolve` relay) | `card_tools.rs` | 0 |
| G5 | slugs drop non-ASCII ("ação" → `a-o`) | `intents.rs` `slug` | 0 |
| G6 | pt-BR strings (14) missing | `l10n.rs`, `Resources/pt-BR.lproj` | 0 |
| G7 | git: no timeout, no Homebrew PATH, last stderr line only, no per-repository lock, no offline/sign-in messages, clone has no progress | `projects.rs`, `intents.rs` | 0 |
| G8 | images: only PNG/JPEG decode (no GIF/WebP/TIFF/BMP/HEIC), EXIF orientation ignored | `image_card.rs`, `Cargo.toml` | 0 |
| G9 | process inspector on macOS: ports via `lsof` spawn, one `proc_pidinfo` per pid, nested runners counted twice (no `stoppingAt`) | `process_inspector.rs` | 0 |
| G10 | video needs ffmpeg/ffprobe; a Mac has neither (Swift used AVFoundation) | `video_files.rs` | 1 (decision D1) |
| G11 | Keychain: Claude login not copied per organization config folder on macOS | `organization_home.rs` (`shortcut:`) | 1 |
| G12 | update in place is Linux-only (`systemctl`); macOS needs SIGUSR2/exec in place driven by the app and `update.sh`/`install`/`run` | `agentboard/src/core.rs` | 1 |
| G13 | no Swift → Rust takeover: Rust refuses `takeOver` and has no `--take-over`; Swift's handoff state is camelCase with extra descriptors | `core_server.rs:613`, `orchestrator_handoff.rs` | 1 (decision D2) |
| G14 | app finds `AgentBoardCore` by name (launch, sidebar gauge, process match); `CoreClient.launch` argv | `AgentStore.swift:311`, `SidebarFooter.swift:169`, `CoreClient.swift` | 2 |
| G15 | "This Mac as host" runs `relay --core <swift socket>`; becomes the Rust core's own host mode | `MacHost.swift` | 2 |
| G16 | the app calls `Git.*` directly in ~60 places | `NewWorktreeDialog`, `ProjectStore`, `Sidebar`, `AddProjectDialog`, `ProjectTools` | 2 |
| G17 | `InProcessCore` (fallback and test rig) has no Rust equivalent | `InProcessCore.swift`, `Tests/AgentBoardTests/CoreMode.swift` | 2 |
| G18 | app-side process API (`trees`, `processes(running:)`, `sample`) lives in Swift `ProcessInspector` | `SidebarFooter.swift` | 2 |

## Phases

**Phase 0: Rust parity (G1–G9).** Rust-only, ships to hosts at once, fixes live bugs. Each track
lands with Rust tests and, where the wire is touched, a fixture in `core/fixtures`. Gate: CI green
on `core.yml`.

**Phase 1: Rust core runs a Mac (G10–G13).** macOS update in place; Swift → Rust takeover so the
switch keeps running agents; video and Keychain. Gate: `RustCoreTests`/`RustOrchestratorTests`
(today opt-in via `AGENTBOARD_RUST_CORE`) run on a Mac and pass; the chaos benchmark passes against
the Rust core.

**Phase 2: the app launches Rust (G14–G18).** Launch `agentboard-host core`; sidebar gauge by the
new binary; Mac host mode; `Git.*` calls become intents to the local core; tests start the Rust
binary instead of `InProcessCore`. Gate: `swift build`, `scripts/test-safe`, manual run on the Mac,
a release to one machine first.

**Phase 3: delete the Swift core.** `Sources/AgentBoardCore`, the server half of
`Sources/Orchestration` and `Sources/AgentRuntime` (`CoreServer`, `CoreHandoff`, `ToolServer`,
`Orchestrator*`, tools, relays), the `AgentBoardCore` target, the Swift takeover shim once every
installed copy has switched. Docs (`docs/core.md`, `GOAL.md`) follow.

## Decisions

- D1 video on a Mac (decided): the Rust core calls AVFoundation through the objc2 crates on
  macOS, as the Swift core does; Linux keeps ffmpeg. Nothing to install, nothing bundled.
- D2 the switch (decided): Rust takes over from a running Swift core (the `CoreHandoff` protocol
  over `SCM_RIGHTS`), so no running agent dies.

## Progress

- Phase 0 done (G1-G9 on `teste-2`, CI green on Linux and macOS). Also: clone progress for
  projects made from the phone (`createProject` sends git's lines as `progress`).
- Phase 1 done (G10-G13, CI green on Linux and macOS): videos through AVFoundation on a Mac;
  Keychain login per organization; `agentboard core --restart` (exec in place, no service
  manager; refuses a Swift core); `agentboard core --take-over` (adopts a running Swift core's
  programs, lock, listener and state; tested against a Rust-written fake Swift sender only).
- Phase 2 done: the app runs `Contents/Helpers/agentboard core` (`.build/Helpers` for ./run) and
  replaces an older running core (Rust or Swift) with `core --take-over`; "This Mac as host"
  relays to it. The app keeps its own `Git` and `ProcessInspector` helpers on the Mac (G16, G18:
  not core work). Tested on the user's Mac through test dmgs 0.3.10-0.3.12.
- Phase 3 done: the Swift core is deleted (`AgentBoardCore`, Orchestrator, tools, relays,
  `CoreServer`, `CoreHandoff`, `ToolServer`, `InProcessCore`). Kept for apps up to 0.3.9: the
  Rust takeover from a Swift core, and `Contents/MacOS/AgentBoardCore` as a script running
  `agentboard core` for their update.sh. Swift tests that need a core start the Rust binary.

## How the work runs

A coordinator (Opus) slices tracks; implementers (Sonnet) each work in their own git worktree on
one track; the coordinator reviews every diff against this table and the repo rules (`CLAUDE.md`),
asks for fixes, merges into `teste-2`, and pushes for CI. Rust is tested by CI, not on this machine
(`cargo check` only). Swift work needs the Mac (`mac_build`).
