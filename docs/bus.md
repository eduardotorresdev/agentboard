# The bus

How a board and a core talk: one standing connection per core, carrying lanes of different
priority, over which the board sends **intents** (what it wants done) and the core answers and
pushes what changed. The same bus, the same intents and the same UI code serve a core on this
Mac and a core on another host; only the transport underneath differs (docs/transports.md).

Status: design. It changes `CoreProtocol` and `BoardProtocol` (a new major version), the board's
`CoreClient` and stores, and both cores (Swift and Rust).

## Why

What a board does today was written for a core on the same disk, and pays for it on a host:

- **Round trips per step.** Git, file trees and pictures go through `run` (one program on the
  host per question, one round trip each). Creating a worktree on a host is 10 to 15 of them
  in a row (`Git.createWorktree(on:)`): about 3 to 5 seconds of latency through a relay before
  git itself does anything.
- **Pulling instead of being told.** A picture an agent made on a host is fetched only when its
  card shows, over a connection opened then (`fetchMedia`, `runApart`), after asking where the
  host's data folder is. The host knew about the picture all along.
- **Binary in JSON.** `ran` and `run`'s input carry `Data` inside JSON: base64 (a third more
  bytes), decoded whole, with no progress and no streaming.
- **A channel per need.** Bulk, `boards`, `vault` and every browser connection (`tcp:<port>`)
  open their own channel, each with a full handshake; the bulk connection closes after 30
  seconds idle and is opened cold again.
- **Whole lists on every change.** `connections`, `attention`, `decisions`, `imageGroups`,
  `elements` and `runners` (whose stats change every second) are sent in full.
- **No liveness.** A channel has no heartbeat: a network that vanished without closing the
  socket goes unnoticed until the system gives up on it. A reconnect sends the whole state and
  every terminal's snapshot again.
- **Two code paths.** On this Mac the board reads the disk itself (`Git.*`, `ImageFiles`,
  `FileManager`); on a host it goes through `run`. What is fast locally is never exercised the
  way a host exercises it, and every feature is written twice.

## Principles

1. **One interface, local or remote.** The UI never touches the disk, git or a process to learn
   about a worktree. It asks its core, always, through intents; this Mac's core is just a core
   that happens to be near.
2. **Intents, not commands.** The board says what it wants (`worktree.create`), the core does
   every step where the files are and answers once.
3. **Push, don't poll.** The core tells boards what changed (a worktree appeared, a picture was
   made, a status changed) as it happens.
4. **Interactive traffic never waits behind bulk.** Keys and screens have their own lane and
   their own line; large transfers yield.
5. **Bytes as bytes.** Large payloads travel as raw binary in chunks, compressed only when that
   helps, named by content so nothing travels twice.
6. **Deltas after the first state.** The full state is sent once per connection; after that,
   only what changed. A reconnect resumes from what the board last saw.

## Lines and lanes

A board holds, per core, a **session** with two classes of traffic. Above the bus everything
addresses lanes; how lanes map onto connections is the transport's business.

### Interactive class: must never look stuck

| Lane | Carries | Priority |
|---|---|---|
| `terminal` | keys, terminal bytes, small snapshots | 1 |
| `status` | session status, host stats, heartbeat | 2 |
| `control` | intents and their answers, board events (deltas) | 3 |

- No message in this class is larger than 64 KiB. Anything larger (a big snapshot, a file, a
  picture) goes on the background class; the interactive message only refers to it.
- Within the class, a lower number always goes first.

### Background class: may take long, must never get in the way

| Lane | Carries | Priority |
|---|---|---|
| `tunnel` | `tcp:<port>` streams for browsers on the board, one sub-stream per connection | 1 |
| `bulk` | pictures, files, attachments, large snapshots, large command output | 2 |
| `sync` | the vault, prefetch, other background updates | 3 |

- Sent in chunks of 16 to 64 KiB (the smaller when the measured bandwidth is low).
- **Polite:** at most a few chunks in flight per lane, credit-based flow control (the receiver
  grants more as it consumes), and the class slows down when the interactive round trip rises
  more than 25 ms above its recent minimum, until it falls back.

### Mapping onto connections

- **One multiplexed connection** where the transport gives independent streams with one
  congestion controller (QUIC, a future transport): one stream per lane, the sender's scheduler
  serving the interactive class first.
- **Two connections** over byte-stream transports (TCP, Tailscale, a Unix socket): an
  interactive line and a background line, each multiplexing its own lanes. Two connections
  because one TCP stream would make a key wait behind a file (head-of-line blocking, the send
  buffer). The background line joins the session the interactive line opened (below), without a
  second full handshake.
- **This Mac's core:** two Unix-socket connections, same framing, same lanes.

### Framing

Every message on a line:

```
lane (1 byte) · flags (1 byte) · length (varint) · payload
flags: bit 0 compressed (zstd), bit 1 last chunk of a stream, bit 2 carries a sequence number
```

- `control` payloads are JSON (as `CoreProtocol`/`BoardProtocol` are today), so they stay easy
  to read and to pin with fixtures; a compact encoding (CBOR) can come later without changing
  lanes.
- `terminal`, `bulk` and `tunnel` payloads are raw bytes after a small binary header (the
  session or stream id, an offset where it matters). No base64 anywhere.
- On a sealed channel (relay, direct TCP) each framed message is sealed as today; on a
  transport that already encrypts with keys this protocol verified (QUIC with the host's pinned
  key) sealing again is unnecessary.

## Session, liveness and resuming

- **Session.** The interactive line's handshake ("The channel" and "Board identity" in
  docs/hosts.md) ends with the host giving a session id and a session key derived from the
  channel's keys. The background line opens with that id and a proof made with the session key:
  one round trip, no ticket, no second board proof.
- **Heartbeat.** Each side sends `ping` on `status` every 10 seconds of silence; a line with no
  traffic for 25 seconds is dead and is closed and reopened. The board also reopens at once when
  the system reports a network change (`NWPathMonitor`) or the Mac wakes.
- **Reconnecting.** Backoff from 0.5 seconds doubling to 30, reset by a network change.
  Interactive first; background follows.
- **Resuming.** Events on `control` carry a sequence number. A board reconnecting says the last
  one it applied; a core that still holds what came after sends only that (it keeps the last
  few thousand events, or the last minutes of them), and the full state otherwise. A terminal
  resumes by byte offset in its output the same way, and gets a snapshot only when the gap is no
  longer held.
- **Requests in flight** are idempotent by their request id: a board resends unanswered ones
  after resuming, and the core answers a repeated id with the answer it already gave.

## Intents

An intent is a request on `control` with an id, a name and arguments; its answer comes back on
`control` with the same id. Long work reports progress as events; large results stream on a
`bulk` sub-stream named in the answer.

```
request  {"id":"<uuid>","intent":"worktree.create","args":{…}}
progress {"id":"<uuid>","progress":{"step":"fetch","share":0.4}}
answer   {"id":"<uuid>","ok":{…}}  |  {"id":"<uuid>","error":{"code":"…","message":"…"}}
```

### Catalog

| Intent | Arguments | Answer | Replaces |
|---|---|---|---|
| `project.list` | — | projects this core has | listing on the board |
| `project.create` | `name`, `clone?` | `path` | `createProject` (already in `BoardProtocol`) |
| `worktree.list` | `project` | worktrees | `Git.worktrees` via `run`, `listHostWorktrees` |
| `worktree.check` | `project`, `name` | branch, folder, start, problem | `WorktreeDraft.inspect` (several `run`s per keystroke) |
| `worktree.create` | `project`, `branch`, `base?` | `path`, `branch`, `warning?` | `Git.createWorktree(on:)` (10–15 round trips) |
| `worktree.remove` | `worktree`, `force` | — | `Git.removeWorktree` via `run` |
| `worktree.pendingWork` | `worktree` | changed files, unpushed commits | `Git.pendingWork` via `run` |
| `workspace.create` | `organization`, `name?` | `path`, `workspaces` (the new one) | loose workspaces kept by the app |
| `workspace.list` | `organization?` | `workspaces` (`path`, `organization`, `title?`) | loose workspaces kept by the app |
| `workspace.remove` | `path` | — (the folder stays) | loose workspaces kept by the app |
| `workspace.rename` | `path`, `name` (empty clears) | — | `worktree_aliases` for loose workspaces |
| `git.status` | `worktree`, `files?` | branch, ahead, behind, changed; with `files`, each changed file's state (`M`, `A`, `D`, `U`) | the file tree's `git status` via `run` |
| `git.pull` | `worktree` | result | `Git.pull` via `run` |
| `git.commitAndPush` | `worktree`, `message` | result | `Git.commitAndPush` via `run` |
| `fs.list` | `path`, `depth` | entries (name, kind, size) | `HostFiles.list`, one `ls` per folder |
| `fs.stat` | `paths` | kind and size per path | `test -f`, `test -d` per path |
| `fs.read` | `path`, `range?` | `bulk` stream | `head -c` in JSON |
| `fs.index` | `path` | `paths`: every file git knows or would add | the file tree's `git ls-files` via `run` |
| `fs.write` | `path`, `bulk` stream; or `offset`, `size` per piece | `size` written so far (pieces); the file shows once whole | `cat >` in pieces |
| `media.get` | `hash` | `bulk` stream | `fetchMedia` |
| `attachment.put` | `name`, `bulk` stream | path on the core's machine | `attachmentPaths` upload |
| `run` | `executable`, `arguments`, … | status, output (`bulk` when large) | stays, for the rare case no intent covers |

- The core does each one with its own means (libgit2 or git, `std::fs`), inside the project's
  sandbox as `wrap_command` does today, with no program per question where it can avoid one.
- `worktree.check` is answered from the core's cached view of the project (branches,
  worktrees, folders), refreshed by the watcher below, so typing a name costs one round trip
  per pause and no git.
- `worktree.create` keeps the clone fresh in the background (a periodic `git fetch` of the
  project's clone on hosts), so creating rarely waits on the network.

### Pushed events

The core watches what boards care about and tells them; nothing polls.

| Event | When |
|---|---|
| `worktrees` (delta) | a worktree is added or removed (the core watches `.git/worktrees`, as `WorktreeWatcher` does on this Mac today) |
| `git` (delta) | a worktree's branch, ahead/behind or changed count moves (watched, throttled to once a second) |
| `image` / `media` | a picture or video is added, with its preview inline (below) |
| `cards`, `connections`, `attention`, `decisions`, `imageGroups`, `elements` | as today, but as deltas: `added`, `changed`, `removed` by id |
| `runners` | stats at most once a second, only for runners a board shows |

## Pictures and files

- **Named by content.** A picture, a video or an attachment is stored as its SHA-256; a board
  that has the hash never fetches it again, and an attachment pasted twice goes once.
- **Pushed with a preview.** When a picture or video is added, the core sends `image` on `control` with
  a preview inline (about 384 px, WebP or JPEG, a few tens of KB; a video's first frame) and its BlurHash, then the full file on
  `bulk` to every board that has the worktree open. The card shows the preview at once and
  swaps in the full picture, in place, when its last chunk arrives.
- **Streamed to disk.** Chunks are written to a `.part` file as they come and renamed when
  whole; memory stays flat whatever the size, and the card can show progress.
- **Limits** stay as they are (64 MiB a picture each way); larger files go on request
  (`fs.read`), never pushed.

## Terminals

- Output is coalesced into frames every 5 to 10 ms before it is sealed: fewer messages, the
  same feel.
- Snapshots over 64 KiB go on `bulk`; the terminal keeps showing the previous screen until the
  new one is in.
- On reconnect, output resumes from the last offset the board has; a snapshot only when the gap
  is gone.
- `observe` stays: the core reads output sooner for sessions some board shows.

## Compression

- zstd, one context per lane per direction, so repeated JSON keys and terminal sequences cost
  almost nothing after the first time.
- Only payloads over 512 bytes, and only when it makes them smaller (the flag says which, as the
  vault's first byte does today).
- Never on what is already compressed: pictures, video, archives (`bulk` streams say their
  content type; those are sent as they are).

## One interface for local and remote, in the UI

The UI is written once, against the bus:

- **Stores ask their core.** `ProjectStore`, `AgentStore`, the file tree, the new-worktree
  dialog and the image cards get every fact about a worktree from intents and events of the
  store's core, whether that core is this Mac's or a host's. `Git.*` calls, `FileManager`
  reads of worktrees and `ImageFiles` lookups leave the UI layer.
- **`Git.host` and `GitHost` go away.** Routing git to a host by a task-local value is replaced
  by the store's core doing the work. `HostFiles` is replaced by `fs.*` intents.
- **Pictures work one way.** On this Mac the core's `media.get` hands back a path on the same
  disk instead of streaming (the answer says `local_path`), so nothing is copied; on a host it
  streams. The card code is the same.
- **The same states, the same copy.** Progress, "on its way" and errors come from the same
  intents and events, so a worktree on a host looks and behaves like one here, only slower when
  the network is.
- **Phone and Mac converge.** The phone already relies on `createProject` and `createWorktree`
  because it can't run git; with intents the Mac takes the same path, and both boards share it.

## Migration

1. **Intents on the current protocol.** Add `worktree.*`, `git.*`, `fs.*` and `media.get` to
   `BoardProtocol` and both cores; move `ProjectStore`, the new-worktree dialog, removal, pull
   and the file tree onto them, for local and remote worktrees alike. `run` stays for the rest.
2. **Pushed media and events.** Content-addressed media with inline previews; the core pushes
   `worktrees` and `git` events; `fetchMedia` and `refreshHostWorktrees` go.
3. **Lines and lanes.** The framing, the interactive and background lines, the session the
   background line joins, binary `bulk` and `tunnel`, credit flow control and the polite
   background class. `runApart`, the per-request `boards` and `vault` channels and the
   per-connection `tcp:` channels become lanes.
4. **Liveness and resuming.** Heartbeat, network-change reconnects, backoff, sequence numbers,
   terminal offsets, idempotent requests.
5. **Deltas and compression.** Delta events for the list-shaped ones, throttled `runners`,
   coalesced terminal output, per-lane zstd.

Each step keeps a core of the previous protocol working: a board speaking the new version falls
back to today's requests for a core that doesn't (the `hello` already says which versions each
side speaks).

## Testing

- Every intent has fixtures generated from the Swift core and checked by the Rust one, as
  `core/fixtures/` does today.
- Store and UI tests run against an in-process core, so the same tests cover a local and a
  remote worktree.
- The bus has its own tests: lane priority (a key is sent before queued bulk chunks), flow
  control (no more in flight than granted), resuming (no event lost or applied twice across a
  dropped line), and chunked transfers (a file arrives whole or not at all).
