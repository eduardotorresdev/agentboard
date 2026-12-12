# Pairing

How hosts, boards (the Mac app, the phone) and organizations fit together without an account
server. Every host instance is its own identity; two of them talk once one asked and the other
accepted. A phone scans one host's code and gets that host and its siblings. Tailscale carries
the bytes, behind `HostTransport` (docs/transports.md), so it can be replaced later.

Status: design. It replaces the account server (`server/`, docs/hosts.md "Account server",
"Reaching the host", "The vault") and moves organizations (docs/organizations.md) into the core.

## Decisions

- **No account.** A host's identity key (the Ed25519 key it already has) is its identity. Boards
  have their own key, as today. Nothing signs in to a service.
- **Secrets stay with the user.** The app never moves a login, a token or a key between
  machines. Each host signs in to each agent provider itself, per organization. The vault goes.
- **The host decides who gets in**, by keys it pinned when it accepted them. Trust is local and
  explicit; no server vouches for anyone.
- **Transport is a pipe.** The channel's handshake and proofs run over any `HostTransport`.
  Tailscale is the only one now; Iroh, a LAN path or a relay can follow without changing this.
- **Only hosts own data.** A board's database is state of its own UI plus a cache of what hosts
  told it. Losing it loses nothing.
- **One central piece, optional: the push relay** (see "Push notifications"). It holds no
  accounts and no data; without it everything works except notifications on a phone whose app
  is closed.

## Layers

```
┌──────────────────────────────────────────────────────────────┐
│ Organizations and projects: replicated rows (lane `sync`)    │
├──────────────────────────────────────────────────────────────┤
│ Bus (docs/bus.md): lanes terminal, status, control, tunnel,  │
│ bulk, sync; intents and pushed deltas                        │
├──────────────────────────────────────────────────────────────┤
│ Admission: proof + the host's peer list + invites            │
├──────────────────────────────────────────────────────────────┤
│ Channel: X25519 + host identity signature + ChaCha20-Poly1305│
├──────────────────────────────────────────────────────────────┤
│ HostTransport: Tailscale (later others)                      │
└──────────────────────────────────────────────────────────────┘
```

Each layer is independent: the transport knows nothing of trust, pairing knows nothing of
organizations, and an organization never says who may connect.

| Concern | Layer |
|---|---|
| Moving bytes | Transport |
| Who may talk to whom | Pairing (admission) |
| Which agent account a card uses, which projects exist | Organizations and projects |
| Where a worktree and its agents run | The host that holds it |

## Nodes

- **Host**: a machine running a core. Holds worktrees, runs agents, owns their data. This Mac's
  core is a host like any other; it is reached over a local socket instead of a transport.
- **Board**: the Mac app or the phone. Shows hosts, sends intents, holds no data of its own.
- The Mac is both: a host (its core) and a board (the app).

Local and remote worktrees are the same thing to a board: the same bus, the same intents, the
same UI. Only the transport under a host differs.

## The channel

Unchanged from docs/hosts.md "The channel": the board's ephemeral X25519 key; the host's
ephemeral key and its identity signature; HKDF-SHA256 to two keys; ChaCha20-Poly1305 per chunk.

What changes is what follows the handshake: **no ticket**. The first sealed message is the
proof (docs/hosts.md "Board identity"), optionally followed by an invite or an introduction
(below). A host acting as a client signs the same proof with its identity key.

## Peers

The host's trust list grows from `boards.json` into SQLite tables (see "Storage" for the schema
and where the file lives): `peers` with their `peer_paths`, `pair_requests`, `invites` and
`push_grants`.

- `boards.json` is imported once: every entry becomes a peer of `kind = 'board'` with scopes
  `read`, `control`, `introduce`; the file is then renamed `boards.json.imported`.
- **Scopes.** `read`: see the board, stream terminals. `control`: act (intents that change
  things). `introduce`: vouch for boards to this host's siblings. A machine of someone else is
  paired without `introduce`.
- **Paths** are where a host peer is, per transport. With Tailscale a path is the node's name
  and its `100.x` address, never a LAN address: both stay the same when either machine changes
  network.
- Fingerprints, `agentboard trust` / `untrust` and the first-use window stay as they are.

### Admission

A connection with a valid proof is let in when:

1. its key is trusted; or
2. it brings an invite token that matches an unexpired invite (the invite is then used up and
   the key trusted with the invite's scopes); or
3. it brings an introduction from a trusted host with `introduce` (below).

Anything else is closed **without being recorded**. The invite takes over what the ticket did:
nobody on the tailnet can fill the pending list. `pending` stays only for keys approved at the
host's terminal (`agentboard trust <key>`), the way round for a lost invite.

## Pairing two hosts

Both machines run Tailscale, signed in to the same tailnet (or one shared with the other). That
is a requirement: Tailscale finds the other machine, keeps its address when either one changes
network (home, 4G, a café) and gets through NAT, directly or through its relays. The app adds
who may act, and nothing else.

```
A: discover   ask the local Tailscale for the tailnet's nodes; probe each on the agentboard port;
              those that answer give their name and public key
A → B         channel, proof of A, Pair.request { name }
A, B          both show the same 6-digit code, derived from both identity keys and the
              handshake (a short authentication string)
B             the user checks the code and accepts (app, CLI, or a board paired with B)
B → A         Pair.accept { scopes }
A, B          both record the other: key, name, kind host, paths, scopes
```

- Matching codes prove each side holds the key the other sees; nobody in between swapped it.
- A request waits 10 minutes, then is dropped. Requests are capped per source, so a node on
  the tailnet can't flood the list.
- The receiving side always accepts explicitly. A headless host accepts at its terminal or
  from a board already paired with it with `control`, where the request arrives as a
  notification.
- After pairing only the pinned keys matter. A host whose key later changes is refused, with
  "Trust new identity" as today.
- **Invite, for a node discovery can't see** (someone else's tailnet, another transport): B
  makes an invite `{ host key, paths, token, expires (10 min) }` as text or a QR code; A pastes
  it. The token was made on B just now, so no code check is needed. The phone's QR code is the
  same invite.

### Commands

The two machines, from nothing (the `tailscale` commands exist; the `agentboard` ones are this
design):

```bash
# both machines, once
sudo tailscale up                    # Linux; on the Mac, the Tailscale app
tailscale status                     # each node: a 100.x address and a name that never change

# Linux: the host listens on its Tailscale interface only
agentboard host start

# Mac (or any host): find and ask
$ agentboard hosts discover
linux-box     100.88.40.19   agentboard 0.9   not paired
macbook-pro   (this host)
$ agentboard pair linux-box
Asking linux-box…
Code: 482 913. Confirm it on linux-box.

# Linux: accept
$ agentboard pairs
REQUEST   FROM          CODE      EXPIRES
r-7f3a    macbook-pro   482 913   9 min
$ agentboard accept r-7f3a
Paired with macbook-pro (scopes: read, control).

# either: who I trust
$ agentboard peers
NAME          KIND   PATH                          STATUS
macbook-pro   host   tailscale:macbook-pro         online

# invites and undoing
agentboard invite [--qr] [--scopes read,control]   # text or QR for a node discovery can't see
agentboard pair <invite>
agentboard refuse <request>
agentboard unpair <name>
```

In the Mac app the same flow is "Add host": the discovered list, a Pair button, the code on
both screens.

## A phone scans a host

The host shows a QR code:

```
{ host key, paths, token, expires }
```

1. The phone makes its key (in the Keychain), dials the host by `paths`, sends its proof and
   the token. The user opened the code on this host just now, so it is accepted at once.
2. `peer.list` answers with the host itself and its siblings: `[{key, name, paths}]` of every
   paired host.
3. For each sibling the host signs an **introduction**:
   `agentboard introduce v1 ‖ phone key ‖ sibling key ‖ scopes ‖ expires`.
4. The phone dials each sibling and sends its proof with the introduction. The sibling checks
   the signature against the introducing host's pinned key and its `introduce` scope, and
   trusts the phone with `introduced_by` set.

One scan reaches every host of the mesh; each host still decides on its own. Forgetting a
board on one host can be passed on to the siblings that trusted it through that host.

The Mac app pairs the same way (a code shown, or pasted).

## Protocol

Over the bus (docs/bus.md), lane `control`. Replaces the `boards` channel.

| Intent | Arguments | Answer |
|---|---|---|
| `pair.invite` | `scopes`, `kind?` | `{ host key, paths, token, expires }` (shown as QR or text) |
| `pair.request` | `name`, `token?` | `accepted` with scopes, or `refused` (with a token: at once; without: after the user checks the code) |
| `pair.pending` | — | requests waiting, with their codes |
| `pair.accept` / `pair.refuse` | `request` | `ok` |
| `peer.list` | — | trusted and pending peers (siblings for a board with `read`) |
| `peer.introduce` | `key`, `scopes` | an introduction for each sibling |
| `peer.trust` / `peer.forget` | `key` | `ok` or an error |
| `push.grant` | a signed push grant | `ok` |

Pushed events: `peers` (delta). Online state is the heartbeat on lane `status`; there is no
`listen` line.

## Discovery

No list from a server.

- **New hosts:** the local Tailscale lists the tailnet's nodes (its local API, as
  `tailscale status --json` reads it); a node is a candidate when it answers on the agentboard
  port with its name and key. Discovery is a `HostTransport` call, so another transport brings
  its own.
- **Known hosts:** from `peers` and `peer_paths`. A board dials a host by the node name first,
  then its last `100.x` address, then whatever node Tailscale now reports for that name. The key
  decides; an address only says where to try.
- **Siblings:** any trusted host answers `peer.list` with the hosts it paired with.
- **Online:** a host answers on one of its paths; then the heartbeat on lane `status`. A path
  that worked updates `last_ok`, and a host that reports a new address updates its path on
  every peer.

## Organizations and projects

An organization isolates agent sessions and their accounts, and gathers its projects: in
organization A agents use the Claude account given by A; in B, a personal one.

```
Organization (A)     → agent accounts
 └─ Project (X)      → a repository
     └─ Worktree     → on one host, its agents use A's accounts
```

### Data

Replicated to every paired host with `control`:

```sql
organizations (id TEXT PRIMARY KEY, name, color, image_hash, hlc TEXT, deleted INTEGER)
projects      (id TEXT PRIMARY KEY, org_id, name, repo_url, default_branch, hlc TEXT, deleted INTEGER)
```

Local to each host, never replicated:

- worktrees (announced over the bus, not copied);
- the clone of each project (`<data folder>/projects/<id>`, made when a worktree is first
  created there, with the host's own git access);
- each organization's agent home (`OrganizationHome`, docs/organizations.md) and its logins.

### Rules

- An id (UUID) names an organization or project, not its name. Two "Acme" made offline on two
  hosts are two organizations; merging them is an explicit action.
- Every row carries a hybrid logical clock (time, counter, host key). Each field is
  last-writer-wins by it, ties broken by host key. A deletion is a tombstone that wins the
  same way. Order of arrival never matters; a host offline for a week converges when it is back.
- A local write and a row received from a peer go through the same `apply(row)`: kept only if
  its clock is newer. This is the logic tests cover.
- A new organization reaches other hosts **signed out**; `/login` in one of its agents'
  terminals on that host signs it in there, and only there. A host's row says which
  organizations are signed in, per provider.
- A worktree's agents use its project's organization; there is no account choice per worktree.
- Deleting an organization asks before a host removes its folder (it holds logins).
- Organizations are not synced with a peer that lacks `control` (someone else's machine).

### Sync (lane `sync`)

Anti-entropy on connect, then live:

| Intent | Answer |
|---|---|
| `sync.digest` | `{ table: { id: hlc } }` |
| `sync.pull` | `{ ids }` → full rows |
| `sync.push` | rows the sender holds newer |

Then each change is a pushed delta (`orgs`, `projects`). An organization's image travels by
hash on lane `bulk`.

## Storage

One schema for every node: no JSON files for state. The migrations live in `core/schema/`
(`001_identity.sql`, `002_peers.sql`, `003_orgs.sql`, …); the Rust core embeds them with
`include_str!`, the Mac and phone apps ship the same files as resources. `PRAGMA user_version`
is the schema version. A test on each side runs the migrations and compares the resulting
schema with a checked-in dump, so Rust and Swift can't drift.

| Node | Files | Role |
|---|---|---|
| Host (Linux core, this Mac's core) | `agentboard.db`, `trust.db` | source of truth |
| Mac app | `board.db`, `trust.db` | UI state, cache, the hosts it knows |
| Phone | `board.db`, `trust.db` | cache, the hosts it knows |

Every node applies every migration; a table a node doesn't use stays empty.

- `trust.db` holds the trust tables. On a host it stays where `boards.json` is now: the data
  folder, hidden from every sandbox, read by the host process; the core and the agents never
  open it.
- Private keys are never in a database: the Keychain on the Mac and the phone, a `0600` file on
  Linux. The database keeps only public keys.
- Tables are **replicated** (they carry `hlc` and `deleted` and travel on lane `sync`) or
  **local** (never leave the machine). Never both.

```sql
-- trust.db

CREATE TABLE identity (                -- this node
  id          INTEGER PRIMARY KEY CHECK (id = 1),
  public_key  BLOB NOT NULL,           -- Ed25519
  name        TEXT NOT NULL,
  kind        TEXT NOT NULL            -- host | board
);

CREATE TABLE peers (
  key           BLOB PRIMARY KEY,      -- pinned Ed25519 key
  name          TEXT NOT NULL,
  kind          TEXT NOT NULL,         -- host | board
  scopes        TEXT NOT NULL,         -- 'read,control,introduce'
  introduced_by BLOB REFERENCES peers(key),  -- null: paired directly
  paired_at     INTEGER NOT NULL,
  last_seen     INTEGER
);

CREATE TABLE peer_paths (
  peer_key   BLOB NOT NULL REFERENCES peers(key) ON DELETE CASCADE,
  transport  TEXT NOT NULL,            -- tailscale | ...
  address    TEXT NOT NULL,            -- 'linux-box', '100.88.40.19'
  priority   INTEGER NOT NULL DEFAULT 0,
  last_ok    INTEGER,
  PRIMARY KEY (peer_key, transport, address)
);

CREATE TABLE pair_requests (           -- waiting for the user
  id          TEXT PRIMARY KEY,
  peer_key    BLOB NOT NULL,
  name        TEXT NOT NULL,
  code        TEXT NOT NULL,           -- '482913'
  path        TEXT NOT NULL,
  expires_at  INTEGER NOT NULL
);

CREATE TABLE invites (
  token_hash  BLOB PRIMARY KEY,        -- never the token itself
  scopes      TEXT NOT NULL,
  expires_at  INTEGER NOT NULL,
  used_at     INTEGER
);

CREATE TABLE push_grants (
  peer_key    BLOB PRIMARY KEY REFERENCES peers(key) ON DELETE CASCADE,
  grant       BLOB NOT NULL,           -- signed by the phone
  relay       TEXT NOT NULL,
  expires_at  INTEGER NOT NULL
);

-- agentboard.db (and board.db as a cache)

CREATE TABLE organizations (           -- replicated
  id          TEXT PRIMARY KEY,        -- UUID
  name        TEXT NOT NULL,
  color       TEXT,
  image_hash  TEXT,
  hlc         TEXT NOT NULL,
  deleted     INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE projects (                -- replicated
  id              TEXT PRIMARY KEY,
  org_id          TEXT NOT NULL REFERENCES organizations(id),
  name            TEXT NOT NULL,
  repo_url        TEXT,                -- a URL, never a local path
  default_branch  TEXT,
  hlc             TEXT NOT NULL,
  deleted         INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE project_checkouts (       -- local: where the clone is on this host
  project_id  TEXT PRIMARY KEY REFERENCES projects(id),
  path        TEXT NOT NULL
);

CREATE TABLE org_logins (              -- local: this host's agent home per organization
  org_id      TEXT NOT NULL REFERENCES organizations(id),
  provider    TEXT NOT NULL,
  config_dir  TEXT NOT NULL,
  signed_in   INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (org_id, provider)
);
```

Cards, agents, runners and worktrees keep their current tables in the core's database, moved
under the same `core/schema/` migrations. A board writes replicated tables only through the
host: it sends an intent, the host applies it and the row comes back on lane `sync`. With an
empty `board.db` a board rebuilds everything over the bus; with an empty `trust.db` it pairs
again.

## Push notifications

### Mac

The app keeps each host's bus open in the background. An `attention` event ("waiting for
you") from any host becomes a local notification. No server. With the app closed, nothing
notifies.

### Phone

iOS suspends an app's connections in the background, so a notification needs APNs, and APNs
only takes requests signed with the published app's key (from its Apple developer account).
That key can't sit on every user's host: whoever held it could notify any user of the app.

None of these replace it: a socket kept open (suspended within seconds), Background App Refresh
(runs when iOS decides), Local Push Connectivity (named Wi-Fi networks only).

So the published app has a **push relay**: a small HTTP endpoint holding the APNs key, which
passes on what hosts send and keeps nothing.

```
Phone ──(pairing)──▶ Host: push grant, signed by the phone
Host ──POST /push { grant, sealed payload, host signature }──▶ Relay ──▶ APNs ──▶ Phone
                                       a Notification Service Extension opens it on the phone
```

1. **Grant.** On pairing (and when introduced to a sibling) the phone gives each host
   `{ apns token, phone key, host key, expires }`, signed with the phone's key. The host keeps it
   on the phone's peer entry; the phone renews it when it connects.
2. **Send.** On `attention` the host seals the text for the phone's key and posts the grant,
   the sealed payload and its own signature.
3. **Relay.** Checks the grant's signature (the phone's key is inside it; no database), checks
   that the caller is the grant's host, applies a rate limit per phone and per host, and
   passes it to APNs.
4. **Phone.** A Notification Service Extension opens the payload and shows the real text.

The relay holds no account, no list of hosts and no readable content. It sees metadata: the
host's address, the time, the phone's APNs token; its code is public and it keeps no logs.
Nobody can notify a phone without a grant that phone signed, and forgetting the phone on a host
drops its grant.

For an open source project this means the relay of the published app carries every push of
every user of that app. APNs is free; a Worker handling one request per notification fits a
free tier for a long time. If it is down, only notifications with the app closed stop.

- **Optional.** Without a grant a host never calls the relay. A user who wants no part of it
  doesn't turn push on.
- **Own build, own relay.** The relay URL is a build setting; whoever builds the app under
  their own bundle id and Apple account runs the same relay code with their key.
- Android is the same with FCM in place of APNs.

## What goes away

| Today (account server) | Instead |
|---|---|
| GitHub sign-in (device flow) | nothing: the instance is the identity |
| `GET /v1/hosts` | `peer.list` from any trusted host, the local peer list |
| Registering `public_key` | pinning at pairing |
| `POST /v1/hosts/:id/ticket`, the `listen` line | invites for new keys, heartbeat on lane `status` |
| The vault | nothing: secrets stay with the user |
| `server/` (Worker, D1, Durable Object) | removed; only the push relay remains, optional |

## Migration

1. `core/schema/` migrations shared by Rust and Swift; `trust.db` with `boards.json` imported
   into it.
2. Ticket optional in the handshake: a host lets a trusted key in without one.
3. `pair.*` and `peer.*` intents; Tailscale discovery and the 6-digit code; the `agentboard`
   commands; invite codes on the Mac and QR scanning on the phone; introductions.
4. Organizations and projects into the core, with sync on lane `sync`.
5. Turn off the vault, tickets and sign-in; remove `server/`.
6. Push: local notifications on the Mac; then the relay and grants for the phone.

## Open questions

- Can an organization hold more than one account of the same provider?
- Does any other data (agent settings, card templates) join the replicated tables? If so, sync
  stays generic: `table + id + hlc`.
- Losing every board of a host leaves pairing at its terminal (`agentboard pair`) as the only
  way back. Accepted, but it should be said in the install guide.
- Does the Mac's core share `agentboard.db` with the Mac app, or does the app keep its own
  `board.db` like the phone? (Leaning: separate files, the app reads the core over the bus.)
