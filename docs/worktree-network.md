# Worktree network

A worktree on a Linux host can get a network of its own, so that a VPN (OpenConnect) reaches
only that worktree's agents, runners and terminals. The host, its other worktrees, the core
and the host's transports (Tailscale, pairing) keep the host's network.

Status: design. Linux hosts only: macOS has no network namespaces, and a Mac host (or the Mac's
local host) does not offer this mode.

## Decisions

- **The VPN runs inside the worktree's sandbox, never on the host.** OpenConnect changes routes
  and DNS for whatever network it runs in; in the host's it would capture every worktree and
  could take Tailscale's routes, cutting the boards off.
- **One network namespace per worktree that asks for one.** The existing bubblewrap sandbox
  (docs/hosts.md, "Sandbox") gains `--unshare-net` for it. Worktrees without it keep sharing the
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

A worktree's network is one of:

| Mode       | Network                                                      |
|------------|--------------------------------------------------------------|
| `host`     | The host's (default, today's behavior).                      |
| `isolated` | Its own namespace with plain outbound access, no VPN.        |
| `vpn`      | Its own namespace whose only way out is the VPN tunnel.      |

## Inside the namespace

```
host network ── pasta ── ns: eth0 ──► VPN server only
                            tun0 ──► everything else (default route)
                            lo   ──► the worktree's own localhost
```

1. The sandbox starts with `--unshare-net`. `pasta` (passt project, rootless) attaches to it and
   gives it an `eth0` with NAT to the host's network. `isolated` stops here.
2. For `vpn`, the host starts `openconnect` inside the namespace with
   `--passwd-on-stdin` (or `--cookie-on-stdin` after SSO), `--protocol` from the profile
   (`anyconnect`, `gp`, `pulse`, `nc`, `fortinet`), and its own `--script` instead of
   `vpnc-script`. That script:
   - routes the VPN server's address through `eth0` and everything else through `tun0`;
   - writes the worktree's own `resolv.conf` (bind-mounted at `/etc/resolv.conf` in the
     sandbox) with the VPN's DNS servers and search domains;
   - honors split tunneling when the server sends it, but by default falls back to nothing:
     with the tunnel down there is no default route (kill switch), so nothing leaks onto the
     host's network.
3. Programs of the worktree start only once the network is `up`; a worktree whose VPN is not up
   shows that on its cards instead of running agents with no network.

## Reaching a worktree's localhost

Browser cards and runner links reach the host's loopback today (`HostProxy`). A worktree with
its own namespace has its own loopback, so the core starts, with the sandbox, a small helper
inside the namespace, connected to the core over a Unix socket. A connection to
`<host>.localhost:<port>` for that worktree becomes a request to the helper, which dials
`127.0.0.1:<port>` inside and splices the bytes. Nothing listens on the host's ports.

## Sign-in and MFA

- Password or token: asked once in the app, sent to the host over the paired channel, kept in
  its secret store.
- SAML or SSO: the host runs `openconnect --authenticate` inside the namespace; the login page is
  opened as a browser card on the board (whose traffic goes through that worktree's network),
  and the resulting cookie goes to `openconnect` on stdin.
- An OTP or a push to approve shows the card as "waiting for you" (`Theme.you`), with a field
  for the code.

## Life cycle

- The VPN comes up when the worktree's first program starts and goes down when its last ends
  (or stays up while the worktree is open, per profile).
- A tunnel that drops is reconnected with backoff; meanwhile programs stay running but see no
  network. After the cookie expires the card asks for sign-in again.
- `openconnect` runs in its own cgroup leaf (`vpn-<worktree>`), like agents, so OOM handling
  never takes it with the core.

## Storage

In the host's `agentboard.db`, local tables (never replicated):

- `vpn_profiles(id, name, server, protocol, username, auth, created)`: `auth` is
  `password | token | sso`. No secret in the database.
- `worktree_network(worktree, mode, profile?, keep_up)`.

The secret goes in the host's secret store keyed by profile id. Boards see a worktree's mode and
state (`down`, `connecting`, `needs_auth`, `up`, `failed`) as part of the worktree's status,
never the profile's server or secret.

## Requirements on the host

- Unprivileged user namespaces enabled (Ubuntu 24.04 with AppArmor's restriction needs the
  profile `agentboard setup` installs for `bwrap`).
- `/dev/net/tun` present.
- `openconnect` and `passt` (`pasta`) installed: `agentboard setup` adds them.

## Commands

```
agentboard vpn add <name> --server vpn.example.com --protocol anyconnect --user me
agentboard vpn login <name>          # asks for the password or runs the SSO flow
agentboard worktree network <worktree> vpn <name>
agentboard worktree network <worktree> host
agentboard vpn status
```

## Open questions

- Docker inside a `vpn` worktree: the daemon is the host's, so containers would use the host's
  network. Either deny Docker in `vpn` mode or run rootless Docker inside the namespace.
- Several worktrees on the same VPN: one tunnel each (simple, more sessions on the server) or a
  shared namespace per profile.
