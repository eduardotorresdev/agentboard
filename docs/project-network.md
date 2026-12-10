# Project network

A project on a Linux host can get a network of its own, so that a VPN (OpenConnect) reaches
only that project's git, worktrees, agents, runners and terminals. The host, its other
projects, the core and the host's transports (Tailscale, pairing) keep the host's network, and
the tailnet stays reachable from inside the project's network.

Status: design. Linux hosts only: macOS has no network namespaces, and a Mac host (or the Mac's
local host) does not offer this mode.

## Decisions

- **The VPN runs inside the project's sandbox, never on the host.** OpenConnect changes routes
  and DNS for whatever network it runs in; in the host's it would capture every worktree and
  could take Tailscale's routes, cutting the boards off.
- **The network belongs to the project, not the worktree.** A private repository behind a VPN
  must be cloned before any worktree exists, so the namespace is the project's: its clone, every
  git command about it and all its worktrees run there. One tunnel per project.
- **Every git command about a project runs in its network**, the first clone included. Today
  clones (`projects.rs`, `intents.rs`) and creates run on the host's network, outside any
  sandbox, which is why a repository only reachable over a VPN fails to clone.
- **The tailnet stays reachable.** The kill switch has one exception: Tailscale's ranges go out
  through the host, so agents in a VPN project still reach other hosts and services on the
  tailnet by name.
- **One network namespace per project that asks for one.** The existing bubblewrap sandbox
  (docs/hosts.md, "Sandbox") gains `--unshare-net` for it. Projects without it keep sharing the
  host's network, as today.
- **Rootless.** The sandbox's user namespace gives `CAP_NET_ADMIN` inside its own network
  namespace, which is enough to create `tun0` and set routes there. No root, no setuid helper.
- **The core never talks to a worktree over its network.** Programs are started by the core and
  their PTYs and pipes are file descriptors; a VPN that drops every route inside leaves the
  board, the terminals and the phone working.
- **Files stay on the host's disk.** The worktree is bind-mounted as today; Explorer, diff, git
  and pictures read the disk and never cross the VPN.
- **Secrets stay with the host.** The VPN password, token or cookie lives in the host's secret
  store (a 0600 file outside every sandbox, as the host's own key), and is handed to
  `openconnect` on its stdin. Agents in the worktree never read it. It is never synced.

## Modes

A project's network is one of (its worktrees inherit it):

| Mode       | Network                                                      |
|------------|--------------------------------------------------------------|
| `host`     | The host's (default, today's behavior).                      |
| `isolated` | Its own namespace with plain outbound access, no VPN.        |
| `vpn`      | Its own namespace whose only way out is the VPN tunnel.      |

## Inside the namespace

```
host network ── pasta ── ns: eth0 ──► VPN server
                                 ──► 100.64.0.0/10, fd7a:115c:a1e0::/48 (tailnet, via the host's tailscale0)
                            tun0 ──► everything else (default route)
                            lo   ──► the project's own localhost
```

1. The sandbox starts with `--unshare-net`. `pasta` (passt project, rootless) attaches to it and
   gives it an `eth0` with NAT to the host's network. `isolated` stops here.
2. For `vpn`, the host starts `openconnect` inside the namespace with
   `--passwd-on-stdin` (or `--cookie-on-stdin` after SSO), `--protocol` from the profile
   (`anyconnect`, `gp`, `pulse`, `nc`, `fortinet`), and its own `--script` instead of
   `vpnc-script`. That script:
   - routes the VPN server's address and the tailnet's ranges through `eth0` and everything
     else through `tun0`;
   - writes the project's own `resolv.conf` (bind-mounted at `/etc/resolv.conf` in the
     sandbox) with the VPN's DNS servers and search domains; names under the tailnet's domain
     (`*.ts.net`) go to MagicDNS (`100.100.100.100`) instead, through a small resolver in the
     namespace that splits by domain;
   - honors split tunneling when the server sends it, but by default falls back to nothing:
     with the tunnel down there is no default route (kill switch), so nothing leaks onto the
     host's network.
3. Programs of the project start only once the network is `up`; a project whose VPN is not up
   shows that on its cards instead of running agents with no network.
4. A VPN that pushes routes overlapping the tailnet (some use 100.64.0.0/10) wins only for the
   addresses it names; the tailnet's own peers keep their routes. The overlap is shown on the
   project as a warning.

## Creating a worktree on a private repository

1. Adding the project (by URL) with network `vpn` and a profile brings the tunnel up first; if
   it needs sign-in, the project waits in `needs_auth` and asks for it ("waiting for you").
2. `git clone` runs inside the project's sandbox and namespace, with the clone folder as its
   only writable path. The VPN's DNS resolves the repository's host; SSH keys and credential
   helpers work as today (home is shared).
3. New worktrees, fetch, pull and push run in the same namespace, so they reach the remote the
   same way.
4. Without a VPN profile, a clone that fails to resolve or connect says so and offers to pick
   one, instead of the bare git error.

## Reaching a project's localhost

Browser cards and runner links reach the host's loopback today (`HostProxy`). A project with
its own namespace has its own loopback, so the core starts, with the sandbox, a small helper
inside the namespace, connected to the core over a Unix socket. A connection to
`<host>.localhost:<port>` for one of its worktrees becomes a request to the helper, which dials
`127.0.0.1:<port>` inside and splices the bytes. Nothing listens on the host's ports.

## Sign-in and MFA

- Password or token: asked once in the app, kept in the Mac's Keychain, sent to each host over
  the paired channel, kept in its secret store.
- SAML or SSO: the host runs `openconnect --authenticate` inside the namespace; the login page is
  opened as a browser card on the board (whose traffic goes through that project's network),
  and the resulting cookie goes to `openconnect` on stdin.
- An OTP or a push to approve shows the card as "waiting for you" (`Theme.you`), with a field
  for the code.

## Life cycle

- The VPN comes up when the project's first git command or program starts and goes down when
  its last ends (or stays up while the project is open, per profile).
- A tunnel that drops is reconnected with backoff; meanwhile programs stay running but see no
  network. After the cookie expires the card asks for sign-in again.
- `openconnect` runs in its own cgroup leaf (`vpn-<project>`), like agents, so OOM handling
  never takes it with the core.

## Configured once, inherited by every host

The setting belongs to the project, and projects are replicated (docs/pairing.md,
"Organizations and projects"), so it is made once, from the Mac app or any board, and every
paired Linux host with a checkout of the project applies it. One Rust core runs everywhere
(docs/rust-core-everywhere.md): the code is the same on the Mac and on Linux, and the namespace
part is `cfg(target_os = "linux")`.

- **On the Mac app**: the project's settings get a Network section (host, isolated, VPN) and a
  VPN profiles list in the organization's settings. A Mac checkout of a `vpn` project shows
  "Needs a Linux host" and runs on the host's network; the Mac is where it is configured, not
  where it runs.
- **What is replicated** (lane `sync`, HLC like every replicated row): the profile without its
  secret, and the project's mode and profile. A host paired after the fact gets them with the
  rest of the organization.
- **The secret** (password or token) is never a replicated row. Saving it on the Mac keeps it in
  the Mac's Keychain and sends it, over the paired channel, to each host with `control` that has
  a checkout of the project; each keeps it in its own secret store. A new checkout on another
  host asks the Mac for it (or asks the user when no board holding it is online). Removing the
  profile or unpairing a host deletes it there.
- **SSO and MFA happen per host**, since the session cookie is the host's own. The login opens
  as a browser card on the Mac board whose traffic goes through that host's project network;
  the code prompt shows "waiting for you" on the board. No VPN client runs on the Mac.
- **State is per host**: each checkout reports `down`, `connecting`, `needs_auth`, `up` or
  `failed`; the project shows one per host.

## Storage

In `agentboard.db` (every host and the apps' cache):

- Replicated `vpn_profiles(id TEXT PRIMARY KEY, organization, name, server, protocol, username,
  auth, hlc TEXT, deleted INTEGER)`: `auth` is `password | token | sso`. No secret.
- Replicated `projects` gains `network TEXT` (`host | isolated | vpn`) and `vpn_profile TEXT`.
- Local `project_network_state(project, state, since, error)`, never replicated.

Secrets: the Mac's Keychain, and on each Linux host a 0600 store outside every sandbox, keyed by
profile id. Never in a database, never in a sync row.

## Requirements on the host

- Unprivileged user namespaces enabled (Ubuntu 24.04 with AppArmor's restriction needs the
  profile `agentboard setup` installs for `bwrap`).
- `/dev/net/tun` present.
- `openconnect` and `passt` (`pasta`) installed: `agentboard setup` adds them.

## Commands

```
# on a host, without the app (the same rows the app writes)
agentboard vpn add <name> --server vpn.example.com --protocol anyconnect --user me
agentboard vpn login <name>          # asks for the password or runs the SSO flow
agentboard project add <url> --network vpn:<name>   # clone through the VPN
agentboard project network <project> vpn <name>
agentboard project network <project> host
agentboard vpn status
```

## Open questions

- Docker inside a `vpn` project: the daemon is the host's, so containers would use the host's
  network. Either deny Docker in `vpn` mode or run rootless Docker inside the namespace.
- Two projects on the same VPN: one tunnel each (simple, two sessions on the server) or a
  namespace shared per profile.

## Implementation (v1)

What ships first; where it differs from the design above, this wins.

### Scope

- Auth: `password`, `totp` (password plus a TOTP seed; `openconnect --token-mode=totp` makes the
  codes) and `cookie` (a session cookie obtained elsewhere, on stdin). SSO through a browser card
  and interactive OTP prompts come later; a tunnel whose sign-in fails goes `needs_auth`.
- No sync engine yet (docs/pairing.md is not built): the Mac app is the source of truth and
  pushes profiles and project networks to each connected Linux host with intents, and sends a
  project's network with every intent about it. The host keeps what it was told.
- Tailnet names inside a namespace come from a `hosts` file written from `tailscale status
  --json` when the network comes up (no split DNS resolver yet).

### The namespace (Rust, `orchestration::project_network`)

Checked rootless on Ubuntu 24.04 (util-linux 2.39, passt, bubblewrap):

```
bwrap --unshare-user --uid 0 --gid 0 --unshare-net \
      --dev-bind / / -- sleep infinity                       # the holder (its sleep), pid H
pasta --config-net -t none -u none -T none -U none \
      --dns-forward 169.254.0.53 H                           # eth0 + NAT to the host
nsenter -t H -U -n --preserve-credentials ip ...              # routes (as the namespace's root)
nsenter -t H -U -n --preserve-credentials openconnect ...     # tun0, as the namespace's root
nsenter -t H -U -n --preserve-credentials \
  bwrap --unshare-user --uid <uid> --gid <gid> ...            # programs, as the real user
```

- `/dev/net/tun` must be usable by the user (0666 on stock Ubuntu).
- Inside, the namespace's root is the user mapped to 0, so programs run through a nested
  `bwrap --unshare-user --uid U --gid G` to be the user again (agents refuse to run as root).
- `pasta -t auto` would forward ports bound inside, but on every interface of the host, so it is
  not used: `dial_loopback` reaches a port through `agentboard network-connect` instead.
- Per project, `<data folder>/networks/<key hash>/`: `resolv.conf`, `hosts`, `state.json`,
  the holder's pid. Bound over `/etc/resolv.conf` and `/etc/hosts` in every program of it.
  `isolated`: `nameserver 169.254.0.53` (pasta's DNS forward). `vpn`: the VPN's DNS servers and
  search domains.
- `vpn`: before `openconnect` starts, the default route is deleted (kill switch); the gateway's
  addresses (resolved on the host, passed with `--resolve`) and the tailnet ranges
  (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`) are routed through `eth0`'s gateway. `openconnect
  --script '<agentboard> network-script' --non-inter --passwd-on-stdin` (or `--cookie-on-stdin`;
  `--token-mode=totp --token-secret=@<namespace folder>/token`, a 0600 file holding `base32:<seed>`, so the seed is not in the command line) sets `tun0`, the default route through it,
  split routes when the server sends them, and the DNS files. A tunnel that drops is restarted
  with backoff (1 s doubling to 60 s); a sign-in failure stops and goes `needs_auth`.
- Retry policy (`tunnel::Schedule`, kept in the entry, not in the supervisor's thread): attempts
  are spaced by a backoff of 1 s doubling to 60 s, and an attempt never starts before the
  entry's `next_attempt_at`, whichever supervisor wants it. 5 attempts in a row that never came
  up end in `failed` with the last error. A sign-in the server refuses is `needs_auth` and is
  never retried. Only a changed profile or secret (`network.profile.set` with the same data is a
  no-op) or a stop resets it. `ensure`/`start` on a `failed` network (a user action) allow one
  more attempt, at most once per 60 s; on `needs_auth` only after the profile changed.
  `ensure` returns the error of an attempt that ended instead of waiting out its patience.
- VPN programs run with `LC_ALL=C LANG=C LANGUAGE=` so their messages are English.
- `protocol: openvpn` runs `openvpn` with the imported `.ovpn` (`VpnSecret::config`), written to
  `<folder>/openvpn.conf` (0600; `remote` names replaced by addresses resolved on the host;
  `daemon`, `up`, `plugin` and similar directives dropped) and `<folder>/auth` (0600, user and
  password), both deleted when the attempt ends. Flags: `--dev tun0 --dev-type tun
  --auth-user-pass --auth-nocache --auth-retry none --script-security 2 --ifconfig-noexec
  --up-restart --up/--route-up/--down '<exe> network-script'`. openvpn adds the pushed routes itself
  (not `--route-noexec`: it hides them, `redirect-gateway` included, from the script); the script sets
  the address and DNS at `up` and marks the tunnel `up` at `route-up`, once the routes are in. Only a
  pushed `redirect-gateway` (or default route) leaves a default route on the tunnel; otherwise only the
  pushed routes work (kill switch). When openvpn restarts itself in place (the server restarted or
  went away) `down` makes the network leave `up` (`connecting`) and `route-up` brings it back.
  `AUTH_FAILED` is `needs_auth` (openvpn exits 0 on it, so it is read from its output) and is never
  retried. The profile's `server` is only a label. `openvpn` is needed only for such profiles.
- An `openconnect` failure that looks like a wrong protocol (a TLS handshake that fails, XML or
  404 answers) says: "Check the profile's protocol; for an OpenVPN server, import its .ovpn."
  A server that was never reached (name not found, connection refused, timeouts) is network
  trouble, retried and finally `failed`, not `needs_auth`: openconnect ends those with "Failed to
  complete authentication" too.
- Checked end to end against a real OpenVPN server in a container: `core/scripts/openvpn-e2e.sh`
  and the `smoke_openvpn_*` tests (see the header of `project_network.rs`'s tests).
- The supervisor writes `state.json` (`{"state", "error"?, "since"}`) on every transition. Starting
  a program (`sandbox::wrap`) never waits for a VPN: it starts the network (`Networks::start`) and
  the launch is `nsenter ... -- agentboard network-wait <folder> -- bwrap ...`, which polls
  `state.json` (250 ms), execs the program once `up`, exits 1 with the error on `needs_auth` or
  `failed`, and gives up after 120 s. `isolated` needs no waiter. Stopping a namespace also ends
  the processes still inside it (same net namespace, or descended from the holder).
- Holders, pasta and openconnect live in cgroup leaves of their own like other programs; a core
  restarting in place keeps them (they are not its threads' children that die with it).

### Storage on a host

`<data folder>/networks.db` (SQLite, `PRAGMA user_version` migrations):

- `vpn_profiles(id TEXT PRIMARY KEY, name, server, protocol, username, auth, updated)`
- `project_networks(key TEXT PRIMARY KEY, repository TEXT, mode, profile, updated)`

Secrets: `<data folder>/networks/secrets/<profile id>.json`, 0600, `VpnSecret`. The data folder
is hidden from every sandbox.

### Wire (intents, docs/bus.md)

`IntentArgs` gains `network: ProjectNetwork?` (sent with every `worktree.*` and `git.*` intent
about a project), `vpn_profile: VpnProfile?`, `vpn_secret: VpnSecret?` and `profile_id: String?`.
`IntentResult` gains `networks: [NetworkStatus]?`.

| Intent | Args | Does |
|---|---|---|
| `network.profile.set` | `vpn_profile`, `vpn_secret?` | Keeps the profile (and secret); restarts its tunnels. |
| `network.profile.remove` | `profile_id` | Forgets it; its projects go down. |
| `network.set` | `project`, `origin?`, `network` | Records the project's network (keyed by normalized origin, else folder) and applies it. |
| `network.status` | | `networks`: every project network here. |

Any intent carrying `network` records it first (as `network.set`). `worktree.create`'s clone and
fetch, and every git command a board runs about a project, run inside its namespace (`ensure`
first). A core that can't (`available` fails: a Mac, a host without the tools) answers `invalid`
with the reason, for a project whose mode isn't `host`.

JSON names are snake_case as in the Rust types (`vpn_profile`, `needs_auth`).

### Mac app

- VPN profiles per organization in the app's database; the secret in the Keychain.
- A project's network (host, isolated, a VPN profile) in the app's database, chosen in the
  project's menu.
- When a Linux host connects, and when a profile or a project's network changes: the profiles in
  use and each project's `network.set` go to every connected Linux host.
- A project not on `host` shows each host's state; `needs_auth` and `failed` show their error and
  let the user fix the profile. Creating a worktree of such a project on this Mac says it needs a
  Linux host.

### Command line (on a host)

```
agentboard network status
agentboard network profile add <id> --name N --server S --protocol P [--user U] [--auth password|totp|cookie]   # secret on stdin
agentboard network profile remove <id>
agentboard network project <origin or folder> host|isolated|vpn:<profile id>
```

`agentboard setup` installs `passt`, `openconnect` and `iproute2` with apt.
