# Workspace sandbox

How a host keeps its workspaces apart: each one free to install and run what its agents need
(packages, browsers, emulators, Docker, a VPN), and none able to reach another workspace, the
host's own data, or the machine beyond what it was given.

Status: design. Today's sandbox (`core/crates/orchestration/src/sandbox.rs`, "Sandbox" in
docs/hosts.md) is described first; the rest replaces it step by step.

## Today

Every program a workspace runs (agents, runners, the git a board runs about its project) is
started inside bubblewrap, as the host's user:

| What the program sees | How |
|---|---|
| The system (`/usr`, `/etc`, …) | read-only |
| Its worktree and its repository's `.git` | read-write |
| Other worktrees under `~/agentboard` | hidden (tmpfs) |
| The host's data folder (account token, tools key, core socket) | hidden; `attachments`, `tools` and `agent-plugin` bound back read-only, `organizations` read-write |
| The host's service, `~/.ssh`, `~/.gitconfig`, `~/.config/git`, the shell's start files | read-only |
| Home (`~`) | read-write, **shared by every workspace** |
| `/tmp` | read-write, shared |
| Network | **the host's**, shared |
| Docker | reachable unless `AGENTBOARD_SANDBOX_DOCKER=0` |
| Processes | own PID namespace: the core and other workspaces can't be seen or signalled |

The core puts each program in a cgroup of its own, so a host short of memory loses the
greediest program, not the core.

As the module itself says, this keeps workspaces out of each other's way; it is not a wall
against a program that means harm.

### What that leaves open

The threat that matters is not a stranger: it is an agent that was misled (instructions hidden
in a repository, an issue, a web page) running something harmful with everything its workspace
can reach. Today such an agent can:

1. **Read every secret on the host.** Home is shared and readable: `~/.ssh` private keys
   (read-only, not hidden), `gh`'s token, the MCP servers' keys the vault wrote, every agent's
   login.
2. **Send them anywhere.** The network is the host's, unrestricted.
3. **Reach into other workspaces through home.** Global packages (`npm -g`, `pip --user`),
   Playwright's browsers in `~/.cache`, agents' settings: one workspace can break or poison
   what another runs.
4. **Leave the sandbox through Docker,** whose socket mounts anything.
5. **Collide with other workspaces** on ports: two dev servers on 5173 can't both run.

And it can't do what it legitimately needs: the system is read-only and there is no root, so
`apt install` fails; whatever it installs lands in the shared home.

The ways in from outside are sound: a board needs a ticket, the host's signature and a board
key the host trusts (docs/hosts.md, "Board identity"). The weak point is that agents run as the
same user that administers the machine over SSH: an agent that escaped would be that user,
with its `sudo` if it has one.

## Goals

- **Free inside.** A workspace can install system packages, browsers, emulators, language
  toolchains and containers, and run servers on any port.
- **Nothing outside.** It can't see or change other workspaces, the host's data, the host's
  secrets or its configuration, and nothing it installs outlives it unless asked.
- **Its own network.** Its own `localhost`, its own ports, its own DNS, and, when asked, its own
  VPN, none of which affects the host or other workspaces.
- **Bounded.** A runaway build or a leak in one workspace can't take the host down.
- **Disposable.** Removing a workspace removes everything it made.

## Design

### 1. Filesystem: layers and a home of its own

```
┌───────────────────────────────────────────────┐
│ workspace layer (read-write, its own)         │  apt install, npm -g, pip, browsers…
├───────────────────────────────────────────────┤
│ shared caches (read-only)                     │  npm, pip, Playwright browsers
├───────────────────────────────────────────────┤
│ host toolchain (read-only)                    │  what `agentboard setup` installed
├───────────────────────────────────────────────┤
│ host system (read-only)                       │
└───────────────────────────────────────────────┘
```

- Each workspace runs in a **user namespace** where it is root (uid 0 inside, the host's
  unprivileged user outside), over an **overlay** of the host's system: `apt install` and any
  write to `/usr` or `/etc` land in the workspace's layer, under the host's data folder
  (`workspaces/<id>/layer`), never in the real system.
- Each workspace has its **own home**, made from a template on creation: the agents'
  settings and the synced skills (`~/.claude`, written by the vault) are copied in, logins are
  not (see "Secrets" below).
- **Shared caches, read-only:** package caches and Playwright's browsers are bound read-only
  from one place on the host, so a workspace doesn't download what another already has; what it
  adds goes to its layer. A cache is refreshed by the core, not by workspaces.
- The worktree and its repository's `.git` stay bound read-write, as today. Other worktrees, the
  host's home and data folder are not there at all.
- Removing the workspace removes its layer and its home. Keeping a layer across worktrees of the
  same project (for heavy toolchains) is an explicit per-project setting.

Tools: bubblewrap with `--unshare-user`, overlayfs in the user namespace (kernel 5.11+), or
rootless Podman with the same layout; no daemon running as root either way.

### 2. Network: a namespace per workspace

- Each workspace gets its **own network namespace**: its own loopback, interfaces, routes,
  firewall and `/etc/resolv.conf`. Ten workspaces can each serve on `localhost:5173`.
- **Way out:** a user-mode bridge (`pasta`, or `slirp4netns`) gives it outbound internet through
  the host. No inbound connection reaches it from outside.
- **Ports to the board:** the board reaches a workspace's ports through the core, which forwards
  into the namespace (the `tcp:<port>` tunnel the board's browsers already use, docs/hosts.md).
  The workspace never listens on the host's interfaces.
- **Egress policy, per project:** open (default), or an allowlist of hosts (package registries,
  GitHub, the project's own APIs) enforced in the namespace, to limit what a misled agent can
  send out.
- The host's own connections (Tailscale, the account server, the core) are outside every
  workspace's namespace and unaffected by anything a workspace does to its network.

### 3. VPN per workspace

A workspace can be put on a VPN: a client's network, a company's, a staging environment
reachable only through one. Only that workspace goes through it.

```
host
 ├─ host network ───────────── Tailscale (to boards), account server, core
 ├─ workspace "fix-login"  ─── own namespace ── internet (through the bridge)
 └─ workspace "client-x"   ─── own namespace ── tun0 (VPN) ── the client's network
                                               └─ the VPN's own traffic leaves through the bridge
```

- **Profiles** are kept once, like secrets: a name, a kind (OpenVPN, WireGuard, OpenConnect,
  Tailscale), the configuration and its credentials (in the vault, or a reference to a password
  manager). A workspace picks a profile in its settings.
- **The core brings the VPN up, not the workspace.** It starts the VPN client inside the
  workspace's network namespace but outside its filesystem view: the workspace uses the tunnel
  and never sees the profile, its certificates or its password.
- **No privilege on the host:** the client creates its `tun` device and routes inside the
  workspace's namespace, where it holds those capabilities; the host only exposes
  `/dev/net/tun` to it. WireGuard runs as `wireguard-go` (userspace) so no kernel module is
  needed; Tailscale runs as `tailscaled --tun=userspace-networking` with its own state, separate
  from the host's tailnet.
- **Routing, per profile:** full tunnel (everything through the VPN) or split (only the
  profile's networks, e.g. `10.20.0.0/16`; the rest direct).
- **DNS** comes from the VPN and is set in the workspace's own `/etc/resolv.conf`, so the
  client's internal names resolve there and nowhere else.
- **Kill switch, per profile:** when on, the namespace's firewall allows out only the VPN's own
  traffic to its server; if the tunnel drops, the workspace has no internet until it is back.
- **Ports keep working:** the board reaches the workspace's ports through the core's forwarding,
  not through the VPN, so its browser cards and runner links work whatever the VPN does.
- **State** (connecting, connected with its address, dropped and why) is reported by the core
  and shown on the workspace (below).

### 4. Containers, browsers, emulators

- **Docker:** the host's socket is never mounted. A workspace that needs containers gets
  rootless Podman (Docker-compatible CLI and socket) inside it, whose containers live in its
  layer and its network namespace.
- **Browsers** (Chromium for Playwright) run inside the workspace, on its network, from the
  shared read-only cache.
- **Android emulator:** needs `/dev/kvm`; the core binds that one device into workspaces whose
  project enables it. Emulator images come from a shared read-only cache; their writable disks
  live in the workspace's layer.

### 5. Resources

- A **cgroup per workspace**, with each program in a child of it (as today per program):
  limits on memory, CPU weight, number of processes and, through the layer's filesystem, disk.
- Defaults leave room for the host and the core; a project can raise them.
- Out of memory, the system ends the greediest program of the workspace that went over, never
  the core or another workspace.

### 6. Secrets inside the sandbox

The full design of secrets is its own document; what the sandbox guarantees:

- Nothing of the host's own credentials is visible inside: not `~/.ssh`, not the host's `gh`
  login, not the vault's key, not the account token.
- A workspace gets only what it was given, and preferably uses it without reading it: SSH
  through an agent socket the core holds per workspace, API tokens added by a proxy in the
  core on the way out, VPN credentials used by the core's VPN client. Files with secrets, when
  unavoidable, are mounted in memory, read-only, for that workspace only.
- The agents' own logins live in each workspace's home, so one workspace's login can't be read
  from another; signing an agent in once per host and copying that login into new workspaces is
  an explicit setting.

### 7. The host itself

What `agentboard setup` sets up or checks, so that escaping a workspace gets little:

- **A dedicated user** (`agentboard`) runs the service and every workspace, with no `sudo`; the
  machine is administered from another user.
- **SSH by key only,** no passwords, no root login; a warning when that isn't so.
- **No inbound ports:** with Tailscale as the transport (docs/transports.md) the host listens
  only on its Tailscale address; the firewall denies everything else inbound.
- **Security updates** applied automatically (`unattended-upgrades` or the system's equivalent).
- The user namespaces, overlay and `tun` access the sandbox needs, enabled where the
  distribution restricts them (Ubuntu's AppArmor rule for unprivileged user namespaces, as
  `setup` already does for bubblewrap).

### 8. Strong isolation, optional

For workspaces that run code nobody vetted, a project can choose a microVM per workspace
(Firecracker or Kata) or gVisor instead of namespaces: a kernel of its own, at the cost of
memory and start time. Same layout, same network and VPN model, same ports through the core.

## In the app

- **Workspace settings → Environment:** egress (open or allowlist), VPN profile with routing
  and kill switch, devices (KVM), resource limits, and whether its layer is kept across
  worktrees of the project. Each option says in one line what it does.
- **On the workspace:** a small indicator for its VPN (connecting, connected with its address,
  dropped) and for limits reached (out of memory, disk full), with the reason.
- **Profiles** (VPN) are managed with secrets, once per organization, and picked per workspace.

## What changes in the code

| Place | Change |
|---|---|
| `core/crates/orchestration/src/sandbox.rs` | user and network namespaces, overlay layer and home per workspace, no shared home, no Docker socket |
| new `core/crates/orchestration/src/workspace_network.rs` | namespace setup, bridge, egress policy, port forwarding for `tcp:<port>` |
| new `core/crates/orchestration/src/vpn.rs` | profiles, starting clients in a namespace, routes, DNS, kill switch, state |
| `core/crates/runtime` (cgroups) | a cgroup per workspace with limits, programs as children |
| `core/crates/host/src/setup.rs` | dedicated user, SSH and firewall checks, namespaces and `tun` enabled, Podman, `pasta` |
| `Sources/AgentBoard` | Environment settings, VPN and limits indicators, profiles |
| docs/hosts.md | "Sandbox" points here |

## Rollout

1. **Secrets out of reach.** Stop exposing `~/.ssh`, `gh`'s token and the vault's MCP keys to
   workspaces; hand SSH through a per-workspace agent socket. Closes the largest real risk with
   no change in what agents can do.
2. **Home and layer per workspace,** in a user namespace: `apt install` works, nothing leaks
   between workspaces.
3. **Network namespace per workspace,** with the bridge out and ports forwarded by the core.
4. **VPN per workspace,** on top of 3.
5. **Podman instead of Docker,** and the Docker socket off by default.
6. **Cgroup limits per workspace.**
7. **Host hardening in `setup`.**
8. **MicroVMs as an option,** later.

Each step is behind the existing switch (`AGENTBOARD_SANDBOX=0` turns the sandbox off) and
falls back to today's sandbox where the kernel or distribution can't do what it needs, saying so
in `agentboard status`.

## Testing

- Unit tests of the bubblewrap arguments, as today: what is bound, hidden and read-only per
  workspace.
- On a Linux host (CI and the pilot): a workspace can `apt install` and the host's system is
  unchanged; it can't read another workspace's files, `~/.ssh`, or the data folder; two
  workspaces serve on the same port; the board reaches both through the core.
- VPN: a WireGuard test server; the workspace reaches a host only on the VPN's network while
  the host and another workspace don't; DNS resolves the VPN's names only inside; with the kill
  switch on, dropping the tunnel cuts the workspace off.
- Limits: a workspace that exhausts its memory loses its own program; the core and another
  workspace keep running.
