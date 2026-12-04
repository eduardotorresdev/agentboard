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
- **Data never goes through Cloudflare.** The relay (`/connect`, `/accept`, `/spare`) is no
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
    /// Whether this board can use it now, and if not, why (shown in the host's row).
    func availability() -> TransportAvailability
    /// A connected byte stream to `host`, from what the host registered for this transport
    /// (`paths[id]`), within `timeout`; nil when it can't be reached that way.
    func dial(_ host: HostRecord, timeout: Double) -> TransportStream?
}

public enum TransportAvailability: Sendable, Equatable {
    case ready
    case unavailable(reason: String)   // e.g. "Not connected" (tailscaled down, VPN off)
}

/// What `HostChannel` runs the handshake over: framed messages in each direction.
public protocol TransportStream: AnyObject {
    func send(_ message: Data, timeout: Double) -> Bool
    func receive(timeout: Double?) -> Data?
    func close()
}
```

- `HostChannel.open` takes the transports in order of preference, asks each available one to
  `dial`, and runs the handshake ("admit") on the first stream it gets. The `took` callback
  reports the transport's `id` instead of `.direct` / `.relay`.
- Over a TCP stream, messages keep today's framing for the direct path: a 4-byte big-endian
  length, then the message.
- A transport that just failed for a host is skipped for that host for 45 seconds, as the
  direct path is today (`unreachable`).

### Host side (Rust, `core/crates/host`)

```rust
/// A way boards reach this host: where it listens, and what it registers so they can find it.
pub trait Transport: Send + Sync {
    /// The same name the board side uses.
    fn id(&self) -> &'static str;
    /// What goes into `paths[id]` of `PUT /v1/hosts/:id`; None when this transport isn't up.
    fn advertise(&self) -> Option<serde_json::Value>;
    /// Accepted streams, each handed to the same channel code (`direct::serve`) that runs the
    /// handshake, the ticket, the proof and the bridge to the core.
    fn incoming(&self) -> Box<dyn Iterator<Item = Box<dyn TransportStream>> + Send>;
}
```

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
- The host listens on its Tailscale addresses only (the `tailscale0` interface: its
  `100.64.0.0/10` IPv4 and `fd7a:115c:a1e0::/48` IPv6), port 47470 or any free one. Nothing
  listens on the LAN or public interfaces: with Tailscale as the only transport, the host
  opens no port outside the tailnet.
- It advertises `{"addresses": ["<tailscale ip>:<port>", …], "dns_name": "<MagicDNS name>"}`,
  read from `tailscale status --json` (`Self.TailscaleIPs`, `Self.DNSName`). Without Tailscale
  up it advertises nothing for it, and `agentboard status` says so.

### On the Mac and the phone

- The user installs Tailscale and signs in to the same tailnet as the host, once per device.
  On iOS that is the Tailscale app (a system VPN); the board app needs no Tailscale code.
- `availability()` is `ready` when this device has an address in `100.64.0.0/10` on an
  interface that is up (a `utun` interface on macOS and iOS); otherwise `unavailable` with
  "Tailscale isn't connected on this device." No call to Tailscale's API is needed for this.
- `dial` connects to the advertised addresses at once (IPv4 and IPv6), 2 seconds at most each,
  and keeps the first that answers; `dns_name` is tried only when no address answers (MagicDNS
  may be off).
- Tailscale picks the path: direct on the same LAN, direct through NAT traversal, or through
  its DERP relays. The host's row says "via Tailscale"; whether Tailscale itself is relaying
  isn't shown (the app can't tell without its API).

### What the user sees

- Host row and its cards when the host can't be reached: the reason from the transport, e.g.
  "Tailscale isn't connected on this device." or "Not reachable over Tailscale. Is the host
  signed in to the same tailnet?". Provider names appear here because the user must act on
  them (see "UI copy" in CLAUDE.md).
- No mention of the relay anywhere.

## What changes in the code

| Place | Today | With this design |
|---|---|---|
| `Sources/AgentRuntime/HostChannel.swift` | direct over `addresses`, then the relay over WebSocket | dials through `HostTransport`s; no relay branch |
| New `Sources/AgentRuntime/Transports/TailscaleTransport.swift` | — | `availability()` and `dial` as above |
| `Sources/AgentBoard/Account/HostStores.swift` | `retryDirect` every minute while relayed | gone; reconnect when the transport's availability changes (`NWPathMonitor`) |
| `core/crates/host/src/direct.rs` | listens on every reachable interface, registers up to 8 addresses | the Tailscale transport: listens and advertises on Tailscale's interface only |
| `core/crates/host/src/relay.rs` | `accept` and `spare` channels on the relay | not started (the `listen` line stays: online state and tickets) |
| `core/crates/host/src/setup.rs` | installs agents' tools | also installs Tailscale and runs `tailscale up` |
| `server/src/index.ts` | `addresses`; relay endpoints | `paths`; relay endpoints kept for older builds, unused by new ones |
| docs/hosts.md | "The direct path", relay in "How it is built" | points here for how channels travel |

## Rollout

1. **Interface, no behavior change.** Introduce `HostTransport` / `Transport` and move today's
   direct path behind it as a transport named `direct`; the relay stays as the last fallback.
   Tests keep passing as they are.
2. **Tailscale transport.** Host: listen and advertise on Tailscale; `setup` installs it.
   Server: `paths`. Board: `TailscaleTransport` first in the order.
3. **Tailscale only.** Remove `direct` and the relay from the board's order; the host stops
   listening outside Tailscale and stops opening relay channels. Behind
   `AGENTBOARD_TRANSPORTS` (a comma-separated order, default `tailscale`) for a release, so a
   build can still be pointed back at the old paths while this settles.
4. **Clean up.** Remove `retryDirect`, the `direct` transport and the relay client code from
   the app; the server's relay endpoints go once no supported build uses them.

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
- The channel tests (`HostChannel`, `direct.rs`) run over a loopback transport, so the
  handshake, ticket and proof are tested once for every transport.
- Pilot (`HostPilotTests`): a real Ubuntu host and this Mac on one tailnet; a key's echo over
  Tailscale direct on a LAN, and with the Mac on another network.
