# Transports

How a board (the Mac app, the phone) reaches a host's core. The account server keeps doing
what only it can (accounts, the host list, identity keys, tickets, the vault); the bytes of a
channel travel over a **transport**, chosen behind one interface. Today there is exactly one
transport: **Tailscale**. Others (Iroh, a direct LAN path, a relay) plug in behind the same
interface later, without the rest of the app changing.

Status: design. Today's code reaches a host directly over its registered addresses, or through
the account server's relay (`HostChannel.open`, "The direct path" in docs/hosts.md). This
document replaces both with the transport interface below and Tailscale as its only
implementation.

## Decisions

- **Cloudflare stays the account manager.** Login (GitHub device flow), `GET /v1/hosts`, the
  identity keys hosts register, `POST /v1/hosts/:id/ticket`, the `listen` line (online state,
  tickets) and the vault are unchanged. See docs/hosts.md.
- **Channel bytes never go through Cloudflare.** (The vault still lives there.) The relay (`/connect`, `/accept`, `/spare`) is no
  longer used for channels. A host that can't be reached over a transport reads as unreachable,
  with a reason; there is no silent fallback to the relay.
- **Tailscale is the only transport, for now.** Both ends are on the user's tailnet; a channel
  is a TCP connection to the host's Tailscale address. Tailscale gives the path (LAN shortcut,
  NAT traversal, its own DERP relays when no direct path exists, network changes); the app
  gives identity and trust.
- **The channel's security doesn't depend on the transport.** The handshake, the host's
  identity signature, the ticket and the board's proof ("The channel" and "Board identity" in
  docs/hosts.md) run over every transport, unchanged. A transport is a pipe that may be hostile;
  Tailscale's own encryption is a second layer, not the one relied on.
- **One interface, many transports later.** Iroh (dial a host by its key), a LAN path found by
  Bonjour, or a relay are future implementations of the same interface; picking among them is
  the interface's job, not the callers'.

## The interface

A transport answers three questions for a host: can I be used here, where is the host on me,
and give me a byte stream to it. Everything above it (`CoreClient`, the `boards` and `vault`
channels, `HostProxy`'s `tcp:<port>` channels) only ever sees the stream.

### Board side (Swift, `Sources/AgentRuntime`)

```swift
/// A way to reach a host's core: a pipe, not a source of trust. The channel's handshake and
/// the board's proof run over whatever it gives.
public protocol HostTransport: Sendable {
    /// Stable name, as hosts register it ("tailscale", later "iroh", "lan").
    var id: String { get }
    /// Display name, defined once by the transport (e.g. `TailscaleTransport.title`); every
    /// user-facing sentence about the transport is built from it.
    var title: String { get }
    /// Whether the host's handshake needs a ticket on this transport (the relay's doesn't).
    var needsTicket: Bool { get }
    /// Whether this board can use it now, and if not, why (shown in the host's row).
    func availability() -> TransportAvailability
    /// A connected byte stream to `host`, from what the host registered for this transport
    /// (`paths[id]`), within `timeout`; nil when it can't be reached that way.
    func dial(_ host: HostRecord, timeout: Double) -> HostChannel.Line?
}

public enum TransportAvailability: Sendable, Equatable {
    case ready
    case unavailable(reason: String)   // e.g. "<title> isn't connected on this device."
}
```

- A transport hands back today's `HostChannel.Line` (`send`, `receive`, `close`, `dispose`), with
  its contract unchanged: `close` wakes any waiting reader and may be called more than once,
  `dispose` runs once. The core path keeps turning the line into a socketpair as today.

- `HostChannel.open` takes the available transports in order of preference, dials them, runs
  one handshake ("admit") per stream, and keeps the first that completes; the others are
  closed and their tickets wasted. The `took` callback
  reports the transport's `id` instead of `HostChannel.Path` (`.direct` / `.relay`); its
  consumers in `HostStores` move to the id too.
- `HostChannel.open` asks for a ticket (`POST /v1/hosts/:id/ticket`) per attempt, for each
  transport whose `needsTicket` is true, and hands it to that attempt's handshake: a ticket is
  spent by one handshake, so transports dialed in parallel each need one. A ticket still needs
  the host on the `listen` line: a host reachable over Tailscale whose `listen` line is down
  reads as offline. That is accepted: the account server stays the source of online state.
- Over a TCP stream, messages keep today's framing for the direct path: a 4-byte big-endian
  length, then the message.
- A transport that just failed for a host is skipped for that host for 45 seconds, as the
  direct path is today (`unreachable`), unless its `availability()` or the device's network
  path changed since: then the skip is cleared, so turning the VPN on reconnects at once.
- The board's cap on the handshake (`min(timeout, 5)` in `admit`) goes to 10 seconds, the longest
  the host gives (a Tailscale source).

### Host side (Rust, `core/crates/host`)

```rust
/// A way boards reach this host: where it listens, and what it registers so they can find it.
pub trait Transport: Send + Sync {
    /// The same name the board side uses.
    fn id(&self) -> &'static str;
    /// What goes into `paths[id]` of `PUT /v1/hosts/:id`; None when this transport isn't up.
    fn advertise(&self) -> Option<serde_json::Value>;
    /// Accepted connections, each handed to the channel code (`relay::serve`, moved to
    /// `channel.rs`) that runs the handshake, the ticket, the proof and the bridge to the core.
    fn incoming(&self) -> Box<dyn Iterator<Item = Wire> + Send>;
}
```

- The stream type stays `Wire` (`wire.rs`), which owns a `TcpStream` that `bridge` uses.
  Every transport so far is TCP; a non-TCP one (Iroh) first makes `Wire` and `bridge`
  generic over a read/write stream.
- The limits `direct::serve` puts on strangers and boards apply to every transport's accepts.

- The host registers again whenever what a transport advertises changes (an address moved,
  Tailscale came up), as it already does when its addresses change.
- Accepting is shared: a ticket heard on `listen` is valid on any transport, once, within 30
  seconds, as today.

### Registry (account server)

`PUT /v1/hosts/:id` gains `paths`: what each transport needs to dial the host, by transport id.

```json
{
  "name": "home-linux",
  "platform": "linux",
  "version": "…",
  "public_key": "<base64>",
  "paths": {
    "tailscale": { "addresses": ["100.101.102.103:47470"], "dns_name": "home-linux.tail1234.ts.net" }
  }
}
```

- `GET /v1/hosts` returns `paths` as registered. The server stores it as opaque JSON per host,
  at most 4 KiB, and validates only its shape (an object of objects); each transport validates
  its own entry when dialing.
- `addresses` stays accepted from older hosts and is ignored by boards that read `paths`.
- The server never adds to `paths` (unlike `addresses`, where it adds the address it sees the
  host come from: that address is no Tailscale one).

## Tailscale

### On the host

- `agentboard setup` installs Tailscale (the official package) and runs `tailscale up`, which
  prints a login URL; `agentboard status` says whether Tailscale is up and the host's
  Tailscale name and address.
- The host keeps today's wildcard bind (port 47470 or any free one). Until rollout step 4 it
  keeps accepting and listing today's addresses for older boards; from step 4 it drops, at `accept`,
  any connection whose source isn't a Tailscale address (`100.64.0.0/10` or
  `fd7a:115c:a1e0::/48`). Binding to the Tailscale IP itself would fail when Tailscale comes up
  after the host, die when `tailscaled` restarts, and miss macOS hosts (`utun`, no
  `tailscale0`) and Linux in userspace mode (no interface at all). Pair it with a host
  firewall if the port must not even answer outside the tailnet.
- Its addresses come from `tailscale status --json`, not from `interfaces()` / `reachable()`
  (which keep only global IPv6 and would drop the `fd7a:` ULA). It advertises `{"addresses": ["<tailscale ip>:<port>", …], "dns_name": "<MagicDNS name>"}`,
  read from `tailscale status --json` (`Self.TailscaleIPs`, `Self.DNSName`). Without Tailscale
  up it advertises nothing for it, and `agentboard status` says so.

### On the Mac and the phone

- The user installs Tailscale and signs in to the same tailnet as the host, once per device.
  On iOS that is the Tailscale app (a system VPN); the board app needs no Tailscale code.
- `availability()` is `ready` when an up `utun` interface has an address in
  `fd7a:115c:a1e0::/48` (Tailscale's own range), or failing that in `100.64.0.0/10`;
  otherwise `unavailable` with "\(title) isn't connected on this device." No call to
  Tailscale's API. It is a hint: `100.64.0.0/10` is CGNAT space other VPNs use too, so the
  reason the user sees after a failed attempt comes from `dial`, not from `availability()`.
- `dial` connects to the advertised addresses at once (IPv4 and IPv6), 2 seconds at most each
  (today's `reach` waits 1 s: DERP across continents needs more),
  and keeps the first that answers; `dns_name` is tried only when no address answers (MagicDNS
  may be off).
- Tailscale picks the path: direct on the same LAN, direct through NAT traversal, or through
  its DERP relays. A connection from a Tailscale source gets 10 seconds to finish the
  handshake (today 5 s) for the same reason; any other source keeps 5 s. `MOST_STRANGERS`
  limits both alike. The host's row doesn't name the transport while there is only one.

### What the user sees

- Host row and its cards when the host can't be reached: the reason from the transport, e.g.
  "\(title) isn't connected on this device." or "Not reachable over \(title). Is the host
  signed in to the same tailnet?". The name comes from the transport's `title`, never written
  into the sentence (see "UI copy" in CLAUDE.md); it appears because the user must act on it.
- No mention of the relay anywhere.

## What changes in the code

| Place | Today | With this design |
|---|---|---|
| `Sources/AgentRuntime/HostChannel.swift` | direct over `addresses`, then the relay over WebSocket; `admit` capped at 5 s | dials through `HostTransport`s, a ticket per attempt that needs one; no relay branch; `admit` capped at 10 s |
| New `Sources/AgentRuntime/Transports/TailscaleTransport.swift` | — | `availability()` and `dial` as above |
| `Sources/AgentBoard/Account/HostStores.swift` | `retryDirect` every minute while relayed; reads `HostChannel.Path` | gone; reads the transport id; reconnects on `NWPathMonitor` changes, on returning to the foreground, and on a backoff after a failure (a VPN going up or down doesn't always change the path) |
| `core/crates/host/src/direct.rs` | listens on every reachable interface, registers up to 8 addresses | the Tailscale transport: wildcard bind, accepts only Tailscale sources from step 4, advertises from `tailscale status --json` |
| `core/crates/host/src/relay.rs` | the `listen` line, registration, `serve` (handshake), `spare` and the `/accept` notices | `spare` and `/accept` handling dropped (step 4); `listen` and registration stay; `serve` moves to `channel.rs` |
| `core/crates/host/src/setup.rs` | installs agents' tools | also installs Tailscale and runs `tailscale up` |
| `server/src/index.ts` | `addresses` (plus the address it sees the host come from); relay endpoints | a `paths` column (D1 migration, `HOST_COLUMNS`, the upsert); relay endpoints kept for older builds, unused by new ones |
| docs/hosts.md | "The direct path", relay in "How it is built" | points here for how channels travel |

## Rollout

1. **Interface, no behavior change.** Introduce `HostTransport` / `Transport` and move today's
   direct path and the relay behind it as transports named `direct` and `relay`, in that
   order. Tests keep passing as they are.
2. **Tailscale transport.** Host: listen and advertise on Tailscale; `setup` installs it.
   Server: `paths`. Board: `TailscaleTransport` first in the order.
3. **Tailscale only, on new boards.** New boards drop `direct` and `relay` from their order.
   The host keeps serving older builds: it also lists its Tailscale addresses in `addresses`,
   first, inside the limit of 8 (an old board on the tailnet reaches them over today's direct
   path), and keeps answering on the relay. The order is a hidden user default (`transports`, default `tailscale`) on the
   board and `AGENTBOARD_TRANSPORTS` on the host, so a build can be pointed back while this
   settles.
4. **Clean up**, once no supported build reads `addresses` or uses the relay: the host accepts
   only Tailscale sources and stops `spare` and `/accept`; the app loses `retryDirect`, the
   `direct` transport and the relay client; the server stops adding the address it sees the
   host come from, then drops `addresses` and the relay endpoints.

## Adding a transport later

A new transport is an implementation of `HostTransport` and `Transport` plus its entry in
`paths`; nothing above `HostChannel` changes. Expected candidates:

- **Iroh**: dial a host by its Ed25519 key (the same kind of key as the host's identity), with
  its own discovery, hole punching and relays. `paths.iroh` would hold the node id and, when
  known, relay URL and direct addresses. No tailnet or VPN needed on the devices.
- **LAN**: a host announced over Bonjour/mDNS on the same network, dialed without the account
  server; useful when the internet is down.
- **Relay**: today's account-server relay, back as an explicit last resort if wanted.

Order and selection: try available transports in the configured order, in parallel when more
than one is ready, and keep the first stream that completes the handshake. A better transport
coming up later (the LAN, say) may replace the stream at the next reconnect; moving a live
channel between transports is out of scope here.

## Testing

- Unit: `TailscaleTransport.availability()` against fake interface lists; `dial` against a
  local listener; the host's `advertise()` against a sample `tailscale status --json`.
- The channel tests (`HostChannel`, `channel.rs`) run over a loopback transport, so the
  handshake, ticket and proof are tested once for every transport.
- Pilot (`HostPilotTests`): a real Ubuntu host and this Mac on one tailnet; a key's echo over
  Tailscale direct on a LAN, and with the Mac on another network.
