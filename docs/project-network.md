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
