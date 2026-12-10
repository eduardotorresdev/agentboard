//! The text files a namespace gets (`hosts`, `resolv.conf`) and the text the engine reads
//! (`tailscale status --json`, `/proc/<pid>/net/tcp`).

use std::collections::BTreeSet;

use serde_json::Value;

/// `resolv.conf` of an `isolated` namespace: pasta's DNS forward answers for the host's resolvers.
pub(super) const ISOLATED_RESOLV: &str = "# Project network: DNS goes through the host.\nnameserver 169.254.0.53\n";

/// `resolv.conf` of a `vpn` namespace before the tunnel is up (and after it drops): no server, so
/// a lookup fails at once instead of waiting on a route that isn't there.
pub(super) const WAITING_RESOLV: &str = "# Project network: waiting for the VPN.\n";

/// A tailnet machine for the `hosts` file: its addresses and the names it answers to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Peer {
    pub addresses: Vec<String>,
    pub names: Vec<String>,
}

/// The machines of `tailscale status --json`: `Self` and every `Peer`, by their MagicDNS name
/// (`laptop.tail1234.ts.net`) and its first label (`laptop`).
pub(super) fn tailscale_peers(json: &str) -> Vec<Peer> {
    let Ok(status) = serde_json::from_str::<Value>(json) else { return Vec::new() };
    let machines = status.get("Self").into_iter().chain(status.get("Peer").and_then(Value::as_object).into_iter().flat_map(|peers| peers.values()));
    machines
        .filter_map(|machine| {
            let addresses: Vec<String> = machine.get("TailscaleIPs")?.as_array()?.iter().filter_map(|address| address.as_str().map(String::from)).collect();
            let full = machine.get("DNSName").and_then(Value::as_str)?.trim_end_matches('.').to_string();
            if addresses.is_empty() || full.is_empty() {
                return None;
            }
            let short = full.split('.').next().unwrap_or(&full).to_string();
            let names = if short == full { vec![full] } else { vec![full, short] };
            Some(Peer { addresses, names })
        })
        .collect()
}

/// The host's `/etc/hosts` followed by the tailnet's machines, so names under the tailnet
/// resolve inside the namespace with no resolver of its own.
pub(super) fn hosts_text(host_hosts: &str, peers: &[Peer]) -> String {
    let mut text = host_hosts.trim_end().to_string();
    text.push('\n');
    let mut seen = BTreeSet::new();
    let mut block = String::new();
    for peer in peers {
        for address in &peer.addresses {
            if seen.insert((address.clone(), peer.names.clone())) {
                block.push_str(&format!("{address} {}\n", peer.names.join(" ")));
            }
        }
    }
    if !block.is_empty() {
        text.push_str("\n# Tailnet machines, from the host's Tailscale.\n");
        text.push_str(&block);
    }
    text
}

/// Whether `/proc/<pid>/net/tcp` (or `tcp6`) says something listens on `port` on the loopback
/// or on every address.
pub(super) fn listens_on(table: &str, port: u16) -> bool {
    const LISTEN: &str = "0A";
    table.lines().skip(1).any(|line| {
        let mut fields = line.split_whitespace();
        let (_, Some(local), _, Some(state)) = (fields.next(), fields.next(), fields.next(), fields.next()) else { return false };
        let Some((address, number)) = local.split_once(':') else { return false };
        state == LISTEN && u16::from_str_radix(number, 16) == Ok(port) && is_loopback_or_any(address)
    })
}

fn is_loopback_or_any(address: &str) -> bool {
    matches!(
        address.to_ascii_uppercase().as_str(),
        "0100007F" | "00000000" | "00000000000000000000000000000000" | "00000000000000000000000001000000" | "0000000000000000FFFF00000100007F" | "0000000000000000FFFF000000000000"
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    const STATUS: &str = r#"{
        "Self": {"DNSName": "host.tail1234.ts.net.", "TailscaleIPs": ["100.64.0.1", "fd7a:115c:a1e0::1"]},
        "Peer": {
            "nodekey:a": {"DNSName": "laptop.tail1234.ts.net.", "TailscaleIPs": ["100.64.0.2"]},
            "nodekey:b": {"DNSName": "", "TailscaleIPs": ["100.64.0.3"]},
            "nodekey:c": {"DNSName": "ghost.tail1234.ts.net.", "TailscaleIPs": []}
        }
    }"#;

    #[test]
    fn tailscale_status_gives_names_and_addresses() {
        let peers = tailscale_peers(STATUS);
        assert_eq!(peers.len(), 2);
        assert_eq!(peers[0].addresses, ["100.64.0.1", "fd7a:115c:a1e0::1"]);
        assert_eq!(peers[0].names, ["host.tail1234.ts.net", "host"]);
        assert_eq!(peers[1].names, ["laptop.tail1234.ts.net", "laptop"]);
        assert!(tailscale_peers("not json").is_empty());
        assert!(tailscale_peers("{}").is_empty());
    }

    #[test]
    fn hosts_keep_the_hosts_own_and_add_the_tailnet() {
        let text = hosts_text("127.0.0.1 localhost\n::1 localhost\n", &tailscale_peers(STATUS));
        assert!(text.starts_with("127.0.0.1 localhost\n::1 localhost\n"));
        assert!(text.contains("\n100.64.0.2 laptop.tail1234.ts.net laptop\n"));
        assert!(text.contains("\nfd7a:115c:a1e0::1 host.tail1234.ts.net host\n"));
        assert_eq!(hosts_text("127.0.0.1 localhost", &[]), "127.0.0.1 localhost\n");
    }

    #[test]
    fn listening_sockets_are_read_from_the_proc_tables() {
        let tcp = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n\
   0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 1 1 0\n\
   1: 0100007F:0050 0100007F:9C40 01 00000000:00000000 00:00000000 00000000  1000        0 2 1 0\n\
   2: 0A00020F:0BB8 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 3 1 0\n";
        assert!(listens_on(tcp, 8080));
        assert!(!listens_on(tcp, 80), "an established connection is not a listener");
        assert!(!listens_on(tcp, 3000), "a listener on a LAN address only is not the loopback");
        let tcp6 = "  sl  local_address rem_address st\n   0: 00000000000000000000000001000000:0BB8 00000000000000000000000000000000:0000 0A 0:0 0:0 0 0 0 1\n";
        assert!(listens_on(tcp6, 3000));
        assert!(!listens_on("", 3000));
    }
}
