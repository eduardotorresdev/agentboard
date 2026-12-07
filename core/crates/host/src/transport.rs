//! "Transports" in docs/transports.md: the ways boards reach this host, and what this host
//! registers so they can find it over each.

use std::net::{IpAddr, SocketAddr};
use std::process::Command;

use serde_json::{json, Map, Value};

/// A way boards reach this host: what it registers so they can find it.
/// shortcut: no `incoming()` yet: the one transport so far is served by the direct listener
/// (wildcard bind, Tailscale sources only) and `direct::serve`; it comes with a second one.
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
        // An app opened from Finder gets launchd's PATH, without the CLI's usual places.
        let output = TAILSCALE.iter().find_map(|program| Command::new(program).args(["status", "--json"]).output().ok())?;
        advertised(&serde_json::from_slice(&output.stdout).ok()?, self.port)
    }
}

/// Where the Tailscale CLI may be: on PATH, then where macOS installs put it.
const TAILSCALE: [&str; 4] = ["tailscale", "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"];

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

/// What this host registers as `paths`: each transport that is up, by its id.
pub fn paths(port: u16) -> Value {
    let transports: Vec<Box<dyn Transport>> = vec![Box::new(Tailscale { port })];
    Value::Object(transports.iter().filter_map(|transport| Some((transport.id().to_string(), transport.advertise()?))).collect::<Map<_, _>>())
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
}
