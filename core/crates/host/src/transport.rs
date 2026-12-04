//! "Transports" in docs/transports.md: the ways boards reach this host, and what this host
//! registers so they can find it over each.

use std::net::{IpAddr, SocketAddr};
use std::process::Command;

use serde_json::{json, Map, Value};

use crate::direct;

/// A way boards reach this host: what it registers so they can find it.
/// shortcut: no `incoming()` yet: every transport so far shares the direct listener (wildcard
/// bind) and `direct::serve`; it comes with the first transport that accepts on its own.
pub trait Transport: Send + Sync {
    /// The same name the board side uses.
    fn id(&self) -> &'static str;
    /// What goes into `paths[id]` of `PUT /v1/hosts/:id`; None when this transport isn't up.
    fn advertise(&self) -> Option<Value>;
}

/// The host on its tailnet, reached on the direct port at its Tailscale addresses.
pub struct Tailscale {
    pub port: u16,
}

impl Transport for Tailscale {
    fn id(&self) -> &'static str {
        "tailscale"
    }

    fn advertise(&self) -> Option<Value> {
        let output = Command::new("tailscale").args(["status", "--json"]).output().ok()?;
        advertised(&serde_json::from_slice(&output.stdout).ok()?, self.port)
    }
}

/// `{"addresses": [...], "dns_name": ...}` from `tailscale status --json`, while it is running.
pub fn advertised(status: &Value, port: u16) -> Option<Value> {
    if status["BackendState"].as_str().is_some_and(|state| state != "Running") {
        return None;
    }
    let addresses: Vec<String> = status["Self"]["TailscaleIPs"].as_array()?.iter()
        .filter_map(|ip| ip.as_str()?.parse::<IpAddr>().ok())
        .filter(|ip| is_tailscale(*ip))
        .map(|ip| SocketAddr::new(ip, port).to_string())
        .collect();
    if addresses.is_empty() {
        return None;
    }
    // MagicDNS names end in a dot.
    let name = status["Self"]["DNSName"].as_str().map(|name| name.trim_end_matches('.')).filter(|name| !name.is_empty());
    Some(json!({ "addresses": addresses, "dns_name": name }))
}

/// Whether `address` is one Tailscale hands out: `100.64.0.0/10` or `fd7a:115c:a1e0::/48`.
pub fn is_tailscale(address: IpAddr) -> bool {
    match address {
        IpAddr::V4(v4) => v4.octets()[0] == 100 && v4.octets()[1] & 0xc0 == 64,
        IpAddr::V6(v6) => v6.segments()[..3] == [0xfd7a, 0x115c, 0xa1e0] || v6.to_ipv4_mapped().is_some_and(|v4| is_tailscale(IpAddr::V4(v4))),
    }
}

/// The transports this host advertises, in `AGENTBOARD_TRANSPORTS` order (default
/// "tailscale,direct,relay"). `direct` and `relay` are always served for older boards; only
/// their place in the order matters, for which addresses come first.
pub fn order() -> Vec<String> {
    parse_order(std::env::var("AGENTBOARD_TRANSPORTS").ok().as_deref())
}

fn parse_order(setting: Option<&str>) -> Vec<String> {
    setting.unwrap_or("tailscale,direct,relay").split(',').map(|id| id.trim().to_string()).filter(|id| !id.is_empty()).collect()
}

/// What this host registers: `addresses` for older boards (Tailscale's first, when it comes
/// before `direct`) and `paths` for new ones.
pub fn places(port: u16) -> (Vec<String>, Value) {
    let transports: Vec<Box<dyn Transport>> = vec![Box::new(Tailscale { port })];
    combined(&order(), &transports, direct::addresses(port))
}

fn combined(order: &[String], transports: &[Box<dyn Transport>], direct: Vec<String>) -> (Vec<String>, Value) {
    let mut paths = Map::new();
    let mut addresses: Vec<String> = Vec::new();
    for id in order {
        if id == "direct" {
            addresses.extend(direct.iter().cloned());
        } else if let Some(transport) = transports.iter().find(|transport| transport.id() == id) {
            if let Some(entry) = transport.advertise() {
                addresses.extend(entry["addresses"].as_array().into_iter().flatten().filter_map(|address| address.as_str().map(String::from)));
                paths.insert(id.clone(), entry);
            }
        }
    }
    // `direct` left out of the order still lists its addresses, last: older boards need them.
    addresses.extend(direct);
    let mut seen = std::collections::HashSet::new();
    addresses.retain(|address| seen.insert(address.clone()));
    addresses.truncate(direct::MOST_ADDRESSES);
    (addresses, Value::Object(paths))
}

/// One line for `agentboard status`.
pub fn status_line(port: u16) -> String {
    match (Tailscale { port }).advertise() {
        Some(entry) => format!(
            "up as {} ({})",
            entry["dns_name"].as_str().unwrap_or("no MagicDNS name"),
            entry["addresses"].as_array().into_iter().flatten().filter_map(|a| a.as_str()).collect::<Vec<_>>().join(", ")
        ),
        None => "not up (run `agentboard setup`, or `tailscale up`)".into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Fixed(&'static str, Option<Value>);
    impl Transport for Fixed {
        fn id(&self) -> &'static str {
            self.0
        }
        fn advertise(&self) -> Option<Value> {
            self.1.clone()
        }
    }

    #[test]
    fn tailscale_sources_are_its_two_ranges_only() {
        for yes in ["100.64.0.1", "100.101.102.103", "100.127.255.255", "fd7a:115c:a1e0::1", "fd7a:115c:a1e0:ab12::ffff", "::ffff:100.100.1.1"] {
            assert!(is_tailscale(yes.parse().unwrap()), "{yes}");
        }
        for no in ["100.63.255.255", "100.128.0.0", "10.0.0.1", "192.168.1.2", "127.0.0.1", "fd7a:115c:a1e1::1", "fd00::1", "2001:db8::1", "::ffff:10.0.0.1"] {
            assert!(!is_tailscale(no.parse().unwrap()), "{no}");
        }
    }

    #[test]
    fn advertises_what_tailscale_status_says() {
        // Trimmed from a real `tailscale status --json`.
        let status: Value = serde_json::from_str(r#"{
            "Version": "1.76.1", "BackendState": "Running",
            "Self": { "HostName": "home-linux", "DNSName": "home-linux.tail1234.ts.net.",
                      "TailscaleIPs": ["100.101.102.103", "fd7a:115c:a1e0::4501:6667"] },
            "Peer": { "nodekey:abc": { "TailscaleIPs": ["100.90.1.2"] } }
        }"#).unwrap();
        assert_eq!(advertised(&status, 47470), Some(json!({
            "addresses": ["100.101.102.103:47470", "[fd7a:115c:a1e0::4501:6667]:47470"],
            "dns_name": "home-linux.tail1234.ts.net",
        })));

        let mut stopped = status.clone();
        stopped["BackendState"] = json!("NeedsLogin");
        assert_eq!(advertised(&stopped, 47470), None);
        assert_eq!(advertised(&json!({}), 47470), None);
        assert_eq!(advertised(&json!({ "Self": { "TailscaleIPs": ["192.168.1.2"] } }), 47470), None, "not a Tailscale address");
        assert_eq!(advertised(&json!({ "Self": { "TailscaleIPs": ["100.64.0.9"] } }), 1), Some(json!({ "addresses": ["100.64.0.9:1"], "dns_name": null })));
    }

    #[test]
    fn order_comes_from_the_setting() {
        assert_eq!(parse_order(None), ["tailscale", "direct", "relay"]);
        assert_eq!(parse_order(Some(" direct , relay,")), ["direct", "relay"]);
    }

    #[test]
    fn tailscale_addresses_come_first_within_the_limit_and_in_paths() {
        let tailscale: Vec<Box<dyn Transport>> = vec![Box::new(Fixed("tailscale", Some(json!({ "addresses": ["100.64.0.9:47470"], "dns_name": "h.ts.net" }))))];
        let lan: Vec<String> = (1..=9).map(|n| format!("192.168.1.{n}:47470")).collect();
        let order = |text: &str| parse_order(Some(text));

        let (addresses, paths) = combined(&order("tailscale,direct,relay"), &tailscale, lan.clone());
        assert_eq!(addresses.len(), 8);
        assert_eq!(addresses[0], "100.64.0.9:47470");
        assert_eq!(addresses[1..], lan[..7]);
        assert_eq!(paths, json!({ "tailscale": { "addresses": ["100.64.0.9:47470"], "dns_name": "h.ts.net" } }));

        // Pointed back: direct first, Tailscale still listed after it.
        let (addresses, _) = combined(&order("direct,tailscale"), &tailscale, lan[..2].to_vec());
        assert_eq!(addresses, ["192.168.1.1:47470", "192.168.1.2:47470", "100.64.0.9:47470"]);
        // Tailscale left out: no paths, the direct addresses still listed.
        assert_eq!(combined(&order("relay"), &tailscale, lan[..1].to_vec()), (vec!["192.168.1.1:47470".to_string()], json!({})));
        // Tailscale down: nothing advertised for it.
        let down: Vec<Box<dyn Transport>> = vec![Box::new(Fixed("tailscale", None))];
        assert_eq!(combined(&order("tailscale,direct"), &down, lan[..1].to_vec()), (vec!["192.168.1.1:47470".to_string()], json!({})));
    }
}
