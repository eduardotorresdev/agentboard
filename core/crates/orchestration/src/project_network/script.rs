//! `openconnect --script`: what the tunnel's address, routes and DNS become inside the namespace.
//!
//! Planning is a pure function of openconnect's environment (`plan`); `script_main` runs it.
//!
//! Routing policy (the kill switch): the namespace has no default route but the VPN's.
//! - The server sends no split-include: the default route (v4, and v6 when it gave an address)
//!   goes through the tunnel. Everything leaves through the VPN.
//! - The server sends split-include networks: only those go through the tunnel and the rest (the
//!   internet, the agent's own API included) goes out through `eth0` as it would on the host: the
//!   script puts `eth0`'s default route back once the tunnel is up and takes it away again when the
//!   tunnel goes down, so nothing leaves while the VPN is reconnecting.
//! - Split-exclude networks are ignored: a full tunnel takes everything.
//! - The tailnet's ranges and the gateway's own addresses already go out through `eth0` (routes
//!   set before openconnect starts, see `tunnel.rs`); a pushed route equal to a tailnet range is
//!   skipped so it can't replace that one, any more specific one wins as routes do.
//! - The tunnel's address is added as `/32` (`/128`), as `vpnc-script` does; the network of its
//!   netmask is routed through the tunnel only when the server names it (`INTERNAL_IP4_NETADDR`).
//!
//! `openvpn` runs this too (`--up`, `--route-up`, `--down`, with `--ifconfig-noexec`; openvpn adds the routes itself): its
//! environment (`script_type`, `dev`, `ifconfig_*`, `route_network_<n>`, `foreign_option_<n>`)
//! is planned by `openvpn_plan` under the same policy: only a pushed `redirect-gateway` (or a
//! pushed default route) puts the default route on the tunnel; otherwise it is a split tunnel.

use std::collections::HashMap;
use std::net::Ipv4Addr;
use std::path::Path;

use serde::{Deserialize, Serialize};

use super::files::WAITING_RESOLV;
use super::system::{find_tool, now};

/// What the script leaves in `state.json` for the core to read.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct ScriptState {
    /// `down`, `connecting`, `needs_auth`, `up` or `failed` (the names of `NetworkState`): the
    /// supervisor writes every transition, the script `up` and `down`.
    pub state: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub since: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub address: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub dns: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct Plan {
    /// Commands to run in order (`ip ...`); a failing one is logged, and only fails the script
    /// when the tunnel can't have its address.
    pub commands: Vec<Vec<String>>,
    /// The namespace's `resolv.conf`, when the event changes it.
    pub resolv_conf: Option<String>,
    /// Whether the internet goes out through `eth0` (true: a split tunnel is up) or nowhere
    /// (false: the tunnel went down, the kill switch is back); None leaves it as it is.
    pub direct: Option<bool>,
}

const TAILNET: [&str; 2] = ["100.64.0.0/10", "fd7a:115c:a1e0::/48"];

fn value<'a>(env: &'a HashMap<String, String>, name: &str) -> Option<&'a str> {
    env.get(name).map(|text| text.trim()).filter(|text| !text.is_empty())
}

fn ip(arguments: &[&str]) -> Vec<String> {
    std::iter::once("ip").chain(arguments.iter().copied()).map(String::from).collect()
}

/// Prefix length of a dotted netmask (`255.255.255.0` -> 24).
fn prefix_of_mask(mask: &str) -> Option<u32> {
    mask.parse::<Ipv4Addr>().ok().map(|mask| u32::from(mask).count_ones())
}

/// The networks the server asked to send through the tunnel: `(address, prefix)`.
fn split_include(env: &HashMap<String, String>, count_name: &str, prefix_name: &str) -> Vec<(String, u32)> {
    let count = value(env, count_name).and_then(|text| text.parse::<usize>().ok()).unwrap_or(0).min(1024);
    (0..count)
        .filter_map(|index| {
            let address = value(env, &format!("{prefix_name}_{index}_ADDR"))?;
            let length = value(env, &format!("{prefix_name}_{index}_MASKLEN")).and_then(|text| text.parse().ok()).or_else(|| value(env, &format!("{prefix_name}_{index}_MASK")).and_then(prefix_of_mask))?;
            Some((address.to_string(), length))
        })
        .collect()
}

fn resolv_conf(env: &HashMap<String, String>) -> Option<String> {
    let servers: Vec<&str> = ["INTERNAL_IP4_DNS", "INTERNAL_IP6_DNS"].iter().filter_map(|name| value(env, name)).flat_map(|list| list.split([' ', ',', '\t'])).filter(|server| !server.is_empty()).take(3).collect();
    if servers.is_empty() {
        return None;
    }
    let mut domains: Vec<&str> = Vec::new();
    for name in ["CISCO_DEF_DOMAIN", "CISCO_SPLIT_DNS"] {
        for domain in value(env, name).into_iter().flat_map(|list| list.split([' ', ',', '\t'])).filter(|domain| !domain.is_empty()) {
            if !domains.contains(&domain) {
                domains.push(domain);
            }
        }
    }
    let mut text = String::from("# Written by the project's VPN.\n");
    for server in servers {
        text.push_str(&format!("nameserver {server}\n"));
    }
    if !domains.is_empty() {
        text.push_str(&format!("search {}\n", domains.join(" ")));
    }
    Some(text)
}

/// What to do for one openconnect event.
pub(super) fn plan(env: &HashMap<String, String>) -> Plan {
    if value(env, "script_type").is_some() {
        return openvpn_plan(env);
    }
    let device = value(env, "TUNDEV").unwrap_or("tun0");
    match value(env, "reason").unwrap_or("") {
        "connect" | "reconnect" => connect_plan(env, device),
        "disconnect" => Plan { commands: vec![ip(&["addr", "flush", "dev", device])], resolv_conf: Some(WAITING_RESOLV.to_string()), direct: Some(false) },
        // `pre-init` loads the tun module (the namespace already has /dev/net/tun) and
        // `attempt-reconnect` precedes a retry that keeps the tunnel as it is.
        _ => Plan::default(),
    }
}

fn connect_plan(env: &HashMap<String, String>, device: &str) -> Plan {
    let mut commands = Vec::new();
    let mut split = false;
    let mut link = vec!["link", "set", "dev", device];
    let mtu = value(env, "INTERNAL_IP4_MTU").filter(|mtu| mtu.parse::<u32>().is_ok());
    if let Some(mtu) = mtu {
        link.extend(["mtu", mtu]);
    }
    link.push("up");
    commands.push(ip(&link));

    // IPv4.
    if let Some(address) = value(env, "INTERNAL_IP4_ADDRESS") {
        commands.push(ip(&["addr", "replace", &format!("{address}/32"), "dev", device]));
        let length = value(env, "INTERNAL_IP4_NETMASKLEN").and_then(|text| text.parse::<u32>().ok()).or_else(|| value(env, "INTERNAL_IP4_NETMASK").and_then(prefix_of_mask));
        if let (Some(network), Some(length)) = (value(env, "INTERNAL_IP4_NETADDR"), length.filter(|&length| length < 32)) {
            commands.push(ip(&["route", "replace", &format!("{network}/{length}"), "dev", device]));
        }
        let include = split_include(env, "CISCO_SPLIT_INC", "CISCO_SPLIT_INC");
        split |= !include.is_empty();
        if include.is_empty() {
            commands.push(ip(&["route", "replace", "default", "dev", device]));
        }
        for (network, length) in include {
            let route = format!("{network}/{length}");
            if !TAILNET.contains(&route.as_str()) {
                commands.push(ip(&["route", "replace", &route, "dev", device]));
            }
        }
    }

    // IPv6.
    if let Some(address) = value(env, "INTERNAL_IP6_ADDRESS") {
        let (address, own_length) = address.split_once('/').map_or((address, None), |(address, length)| (address, length.parse::<u32>().ok()));
        let length = own_length.or_else(|| value(env, "INTERNAL_IP6_NETMASK").and_then(|mask| mask.split_once('/')).and_then(|(_, length)| length.parse().ok())).unwrap_or(128);
        commands.push(ip(&["-6", "addr", "replace", &format!("{address}/{length}"), "dev", device]));
        let include = split_include(env, "CISCO_IPV6_SPLIT_INC", "CISCO_IPV6_SPLIT_INC");
        split |= !include.is_empty();
        if include.is_empty() {
            commands.push(ip(&["-6", "route", "replace", "default", "dev", device]));
        }
        for (network, length) in include {
            let route = format!("{network}/{length}");
            if !TAILNET.contains(&route.as_str()) {
                commands.push(ip(&["-6", "route", "replace", &route, "dev", device]));
            }
        }
    }
    Plan { commands, resolv_conf: resolv_conf(env), direct: split.then_some(true) }
}

/// Whether openvpn's `script_type` is one that brings the tunnel up.
fn openvpn_up(script_type: &str) -> bool {
    matches!(script_type, "up" | "up-restart")
}

/// The DNS servers and search domains openvpn pushed, as `foreign_option_<n>`
/// (`dhcp-option DNS 10.8.0.1`, `dhcp-option DOMAIN corp.example.com`).
fn openvpn_dns(env: &HashMap<String, String>) -> (Vec<String>, Vec<String>) {
    let (mut servers, mut domains) = (Vec::new(), Vec::new());
    for index in 1..=256 {
        let Some(option) = value(env, &format!("foreign_option_{index}")) else { break };
        let words: Vec<&str> = option.split_whitespace().collect();
        if let ["dhcp-option", kind, text, ..] = words.as_slice() {
            match kind.to_ascii_uppercase().as_str() {
                "DNS" | "DNS6" if !servers.iter().any(|known| known == text) => servers.push(text.to_string()),
                "DOMAIN" | "DOMAIN-SEARCH" | "ADAPTER_DOMAIN_SUFFIX" if !domains.iter().any(|known| known == text) => domains.push(text.to_string()),
                _ => {}
            }
        }
    }
    (servers, domains)
}

fn openvpn_resolv_conf(env: &HashMap<String, String>) -> Option<String> {
    let (servers, domains) = openvpn_dns(env);
    if servers.is_empty() {
        return None;
    }
    let mut text = String::from("# Written by the project's VPN.\n");
    for server in servers.iter().take(3) {
        text.push_str(&format!("nameserver {server}\n"));
    }
    if !domains.is_empty() {
        text.push_str(&format!("search {}\n", domains.join(" ")));
    }
    Some(text)
}

/// What to do for one openvpn event (`script_type` `up`, `up-restart`, `route-up` or `down`).
///
/// openvpn adds the pushed routes itself (and gives `route-up` their `route_network_<n>`, plus
/// `redirect_gateway`; with `--route-noexec` it would give nothing at all): `up` sets the link, address
/// and DNS, `route-up` makes sure of the default route, and only `route-up` makes the tunnel `up`.
fn openvpn_plan(env: &HashMap<String, String>) -> Plan {
    let device = value(env, "dev").unwrap_or("tun0");
    let script_type = value(env, "script_type").unwrap_or("");
    if script_type == "down" {
        return Plan { commands: vec![ip(&["addr", "flush", "dev", device])], resolv_conf: Some(WAITING_RESOLV.to_string()), direct: Some(false) };
    }
    let routing = script_type == "route-up";
    if !openvpn_up(script_type) && !routing {
        return Plan::default();
    }
    // A tap device has no point-to-point way: its routes name their gateway.
    let tap = device.starts_with("tap");
    let mut commands = Vec::new();
    let mut link = vec!["link", "set", "dev", device];
    let mtu = value(env, "tun_mtu").filter(|mtu| mtu.parse::<u32>().is_ok());
    if let Some(mtu) = mtu {
        link.extend(["mtu", mtu]);
    }
    link.push("up");
    commands.push(ip(&link));

    if let Some(local) = value(env, "ifconfig_local") {
        if let Some(length) = value(env, "ifconfig_netmask").and_then(prefix_of_mask) {
            // topology subnet: the address with its network, whose route comes with it.
            commands.push(ip(&["addr", "replace", &format!("{local}/{length}"), "dev", device]));
        } else if let Some(remote) = value(env, "ifconfig_remote") {
            // topology net30 or p2p: a point-to-point pair.
            commands.push(ip(&["addr", "replace", local, "peer", &format!("{remote}/32"), "dev", device]));
        } else {
            commands.push(ip(&["addr", "replace", &format!("{local}/32"), "dev", device]));
        }
    }
    if let Some(local) = value(env, "ifconfig_ipv6_local") {
        let bits = value(env, "ifconfig_ipv6_netbits").and_then(|text| text.parse::<u32>().ok()).filter(|bits| *bits <= 128).unwrap_or(128);
        commands.push(ip(&["-6", "addr", "replace", &format!("{local}/{bits}"), "dev", device]));
    }

    if !routing {
        return Plan { commands, resolv_conf: openvpn_resolv_conf(env), direct: None };
    }
    commands.clear();

    // Routes the server pushed (openvpn numbers them from 1).
    let mut redirect = value(env, "redirect_gateway").is_some_and(|text| text != "0" && !text.eq_ignore_ascii_case("false"));
    let (mut half_low, mut half_high) = (false, false);
    for index in 1..=1024 {
        let Some(network) = value(env, &format!("route_network_{index}")) else { break };
        let Some(length) = value(env, &format!("route_netmask_{index}")).map_or(Some(32), prefix_of_mask) else { continue };
        if network.parse::<Ipv4Addr>().is_err() {
            continue;
        }
        match (network, length) {
            ("0.0.0.0", 0) => {
                redirect = true;
                continue;
            }
            ("0.0.0.0", 1) => half_low = true,
            ("128.0.0.0", 1) => half_high = true,
            _ => {}
        }
        let route = format!("{network}/{length}");
        if TAILNET.contains(&route.as_str()) {
            continue;
        }
        let gateway = value(env, &format!("route_gateway_{index}")).filter(|gateway| tap && gateway.parse::<Ipv4Addr>().is_ok());
        let mut command = vec!["route", "replace", &route];
        if let Some(gateway) = gateway {
            command.extend(["via", gateway]);
        }
        command.extend(["dev", device]);
        commands.push(ip(&command));
    }
    redirect |= half_low && half_high;
    for index in 1..=1024 {
        let Some(route) = value(env, &format!("route_ipv6_network_{index}")) else { break };
        let Some((network, bits)) = route.split_once('/') else { continue };
        if bits.parse::<u32>().is_err() || network.parse::<std::net::Ipv6Addr>().is_err() {
            continue;
        }
        if bits == "0" {
            redirect = true;
            continue;
        }
        if TAILNET.contains(&route) {
            continue;
        }
        commands.push(ip(&["-6", "route", "replace", route, "dev", device]));
    }
    if redirect {
        commands.push(ip(&["route", "replace", "default", "dev", device]));
        if value(env, "ifconfig_ipv6_local").is_some() {
            commands.push(ip(&["-6", "route", "replace", "default", "dev", device]));
        }
    }
    Plan { commands, resolv_conf: None, direct: (!redirect).then_some(true) }
}

/// The `state.json` an event leaves: up on connect, down on disconnect, nothing otherwise.
pub(super) fn state_for(env: &HashMap<String, String>, at: i64) -> Option<ScriptState> {
    if let Some(script_type) = value(env, "script_type") {
        return match script_type {
            "down" => Some(ScriptState { state: "down".into(), error: None, since: at, address: None, dns: Vec::new() }),
            "route-up" => Some(ScriptState { state: "up".into(), error: None, since: at, address: value(env, "ifconfig_local").or_else(|| value(env, "ifconfig_ipv6_local")).map(String::from), dns: openvpn_dns(env).0 }),
            _ => None,
        };
    }
    match value(env, "reason")? {
        "connect" | "reconnect" => {
            let dns = ["INTERNAL_IP4_DNS", "INTERNAL_IP6_DNS"].iter().filter_map(|name| value(env, name)).flat_map(|list| list.split([' ', ',', '\t'])).filter(|server| !server.is_empty()).map(String::from).collect();
            Some(ScriptState { state: "up".into(), error: None, since: at, address: value(env, "INTERNAL_IP4_ADDRESS").or_else(|| value(env, "INTERNAL_IP6_ADDRESS")).map(String::from), dns })
        }
        "disconnect" => Some(ScriptState { state: "down".into(), error: None, since: at, address: None, dns: Vec::new() }),
        _ => None,
    }
}

/// Writes `text` to `file` whole (a reader never sees half of it).
pub(super) fn write_atomically(file: &Path, text: &str) -> std::io::Result<()> {
    let temporary = file.with_extension(format!("tmp{}", std::process::id()));
    std::fs::write(&temporary, text)?;
    std::fs::rename(&temporary, file).inspect_err(|_| {
        let _ = std::fs::remove_file(&temporary);
    })
}

/// A command that must work for the tunnel to be of use: its link and its address.
fn is_essential(command: &[String]) -> bool {
    let words: Vec<&str> = command.iter().map(String::as_str).filter(|word| *word != "-6").collect();
    matches!(words.get(1), Some(&"link") | Some(&"addr")) && words.get(2) != Some(&"flush")
}

/// `eth0`'s default route back (a split tunnel is up) or away again (the kill switch).
fn direct_commands(gateways: &super::tunnel::Gateways, direct: bool) -> Vec<Vec<String>> {
    [("-4", &gateways.v4), ("-6", &gateways.v6)]
        .into_iter()
        .filter_map(|(family, gateway)| {
            let gateway = gateway.as_deref()?;
            Some(if direct { ip(&[family, "route", "replace", "default", "via", gateway, "dev", "eth0"]) } else { ip(&[family, "route", "del", "default", "dev", "eth0"]) })
        })
        .collect()
}

/// `agentboard network-script`.
pub fn run() -> i32 {
    let env: HashMap<String, String> = std::env::vars().collect();
    let Some(folder) = value(&env, super::FOLDER_VARIABLE).map(std::path::PathBuf::from) else {
        eprintln!("agentboard network-script: {} is not set", super::FOLDER_VARIABLE);
        return 1;
    };
    let mut plan = plan(&env);
    if let Some(direct) = plan.direct {
        let gateways = std::fs::read(folder.join("gateways.json")).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
        plan.commands.extend(direct_commands(&gateways, direct));
    }
    let mut status = 0;
    for command in &plan.commands {
        let program = find_tool(&command[0]).map(|path| path.to_string_lossy().into_owned()).unwrap_or_else(|| command[0].clone());
        match std::process::Command::new(&program).args(&command[1..]).output() {
            Ok(output) if output.status.success() => {}
            Ok(output) => {
                eprintln!("agentboard network-script: `{}` failed: {}", command.join(" "), String::from_utf8_lossy(&output.stderr).trim());
                if is_essential(command) {
                    status = 1;
                }
            }
            Err(error) => {
                eprintln!("agentboard network-script: couldn't run `{}`: {error}", command.join(" "));
                status = 1;
            }
        }
    }
    if let Some(text) = &plan.resolv_conf {
        if let Err(error) = write_atomically(&folder.join("resolv.conf"), text) {
            eprintln!("agentboard network-script: couldn't write resolv.conf: {error}");
        }
    }
    // Last: the core takes the tunnel for up once this file says so.
    if status == 0 {
        if let Some(state) = state_for(&env, now()) {
            if let Err(error) = write_atomically(&folder.join("state.json"), &serde_json::to_string(&state).unwrap_or_default()) {
                eprintln!("agentboard network-script: couldn't write state.json: {error}");
                status = 1;
            }
        }
    }
    status
}

#[cfg(test)]
mod tests {
    use super::*;

    fn environment(pairs: &[(&str, &str)]) -> HashMap<String, String> {
        pairs.iter().map(|(name, text)| (name.to_string(), text.to_string())).collect()
    }

    fn lines(plan: &Plan) -> Vec<String> {
        plan.commands.iter().map(|command| command.join(" ")).collect()
    }

    #[test]
    fn a_full_tunnel_takes_the_default_route() {
        let plan = plan(&environment(&[
            ("reason", "connect"),
            ("TUNDEV", "tun0"),
            ("INTERNAL_IP4_ADDRESS", "10.9.8.7"),
            ("INTERNAL_IP4_NETMASK", "255.255.255.0"),
            ("INTERNAL_IP4_MTU", "1400"),
            ("INTERNAL_IP4_DNS", "10.0.0.1 10.0.0.2"),
            ("CISCO_DEF_DOMAIN", "corp.example.com"),
        ]));
        assert_eq!(lines(&plan), ["ip link set dev tun0 mtu 1400 up", "ip addr replace 10.9.8.7/32 dev tun0", "ip route replace default dev tun0"]);
        assert_eq!(plan.resolv_conf.unwrap(), "# Written by the project's VPN.\nnameserver 10.0.0.1\nnameserver 10.0.0.2\nsearch corp.example.com\n");
    }

    #[test]
    fn split_include_routes_only_those_and_leaves_no_default() {
        let plan = plan(&environment(&[
            ("reason", "connect"),
            ("INTERNAL_IP4_ADDRESS", "10.9.8.7"),
            ("INTERNAL_IP4_NETADDR", "10.9.8.0"),
            ("INTERNAL_IP4_NETMASKLEN", "24"),
            ("CISCO_SPLIT_INC", "3"),
            ("CISCO_SPLIT_INC_0_ADDR", "10.0.0.0"),
            ("CISCO_SPLIT_INC_0_MASKLEN", "8"),
            ("CISCO_SPLIT_INC_1_ADDR", "172.16.0.0"),
            ("CISCO_SPLIT_INC_1_MASK", "255.240.0.0"),
            ("CISCO_SPLIT_INC_2_ADDR", "100.64.0.0"),
            ("CISCO_SPLIT_INC_2_MASKLEN", "10"),
        ]));
        let text = lines(&plan);
        assert_eq!(text, ["ip link set dev tun0 up", "ip addr replace 10.9.8.7/32 dev tun0", "ip route replace 10.9.8.0/24 dev tun0", "ip route replace 10.0.0.0/8 dev tun0", "ip route replace 172.16.0.0/12 dev tun0"]);
        assert!(!text.iter().any(|line| line.contains("default")), "the tunnel takes no default route");
        assert_eq!(plan.direct, Some(true), "the rest goes out through eth0");
        assert!(plan.resolv_conf.is_none());
    }

    #[test]
    fn ipv6_gets_an_address_and_its_own_default() {
        let plan = plan(&environment(&[("reason", "reconnect"), ("INTERNAL_IP6_ADDRESS", "fd00::5"), ("INTERNAL_IP6_NETMASK", "fd00::/64"), ("INTERNAL_IP6_DNS", "fd00::1")]));
        assert_eq!(lines(&plan), ["ip link set dev tun0 up", "ip -6 addr replace fd00::5/64 dev tun0", "ip -6 route replace default dev tun0"]);
        assert!(plan.resolv_conf.unwrap().contains("nameserver fd00::1"));
    }

    #[test]
    fn disconnect_clears_dns_and_the_other_events_do_nothing() {
        let plan_down = plan(&environment(&[("reason", "disconnect"), ("TUNDEV", "tun3")]));
        assert_eq!(lines(&plan_down), ["ip addr flush dev tun3"]);
        assert_eq!(plan_down.direct, Some(false), "the kill switch is back");
        assert_eq!(plan_down.resolv_conf.as_deref(), Some(WAITING_RESOLV));
        for reason in ["pre-init", "attempt-reconnect", "", "something-new"] {
            assert_eq!(plan(&environment(&[("reason", reason)])), Plan::default(), "{reason}");
        }
    }

    #[test]
    fn state_follows_the_event() {
        let up = state_for(&environment(&[("reason", "connect"), ("INTERNAL_IP4_ADDRESS", "10.1.1.1"), ("INTERNAL_IP4_DNS", "10.0.0.1")]), 100).unwrap();
        assert_eq!(up, ScriptState { state: "up".into(), error: None, since: 100, address: Some("10.1.1.1".into()), dns: vec!["10.0.0.1".into()] });
        assert_eq!(state_for(&environment(&[("reason", "disconnect")]), 5).unwrap().state, "down");
        assert_eq!(state_for(&environment(&[("reason", "pre-init")]), 5), None);
    }

    #[test]
    fn a_split_tunnel_puts_eth0_default_back_and_down_takes_it_away() {
        let both = super::super::tunnel::Gateways { v4: Some("192.168.100.1".into()), v6: Some("fe80::1".into()) };
        let up: Vec<String> = direct_commands(&both, true).iter().map(|command| command.join(" ")).collect();
        assert_eq!(up, ["ip -4 route replace default via 192.168.100.1 dev eth0", "ip -6 route replace default via fe80::1 dev eth0"]);
        let down: Vec<String> = direct_commands(&both, false).iter().map(|command| command.join(" ")).collect();
        assert_eq!(down, ["ip -4 route del default dev eth0", "ip -6 route del default dev eth0"]);
        assert!(direct_commands(&Default::default(), true).is_empty(), "no gateway known: the kill switch stays");
    }

    #[test]
    fn only_the_address_and_link_commands_are_essential() {
        assert!(is_essential(&ip(&["link", "set", "dev", "tun0", "up"])));
        assert!(is_essential(&ip(&["-6", "addr", "replace", "fd00::1/64", "dev", "tun0"])));
        assert!(!is_essential(&ip(&["route", "replace", "default", "dev", "tun0"])));
        assert!(!is_essential(&ip(&["addr", "flush", "dev", "tun0"])));
    }

    #[test]
    fn an_openvpn_subnet_with_redirect_gateway_takes_the_default_route() {
        let pairs = [
            ("dev", "tun0"),
            ("tun_mtu", "1500"),
            ("ifconfig_local", "10.8.0.6"),
            ("ifconfig_netmask", "255.255.255.0"),
            ("ifconfig_ipv6_local", "fd00:8::6"),
            ("ifconfig_ipv6_netbits", "64"),
            ("redirect_gateway", "1"),
            ("route_network_1", "192.168.0.0"),
            ("route_netmask_1", "255.255.0.0"),
            ("route_gateway_1", "10.8.0.1"),
            ("route_network_2", "100.64.0.0"),
            ("route_netmask_2", "255.192.0.0"),
            ("foreign_option_1", "dhcp-option DNS 10.8.0.1"),
            ("foreign_option_2", "dhcp-option DNS 10.8.0.2"),
            ("foreign_option_3", "dhcp-option DOMAIN corp.example.com"),
            ("foreign_option_4", "dhcp-option WINS 10.8.0.9"),
        ];
        // `up` (before the routes: openvpn gives them to `route-up` only): the link, address, DNS.
        let up = plan(&environment(&[&[("script_type", "up")], &pairs[..]].concat()));
        assert_eq!(lines(&up), ["ip link set dev tun0 mtu 1500 up", "ip addr replace 10.8.0.6/24 dev tun0", "ip -6 addr replace fd00:8::6/64 dev tun0"]);
        assert_eq!(up.resolv_conf.unwrap(), "# Written by the project's VPN.\nnameserver 10.8.0.1\nnameserver 10.8.0.2\nsearch corp.example.com\n");
        // `route-up`: the routes.
        let routes = plan(&environment(&[&[("script_type", "route-up")], &pairs[..]].concat()));
        assert_eq!(lines(&routes), ["ip route replace 192.168.0.0/16 dev tun0", "ip route replace default dev tun0", "ip -6 route replace default dev tun0"]);
        assert_eq!(routes.resolv_conf, None);
    }

    #[test]
    fn an_openvpn_def1_redirect_or_a_pushed_default_is_a_default_route_and_nothing_else_is() {
        let net30 = plan(&environment(&[("script_type", "up"), ("ifconfig_local", "10.8.0.2"), ("ifconfig_remote", "10.8.0.1")]));
        assert_eq!(lines(&net30)[1], "ip addr replace 10.8.0.2 peer 10.8.0.1/32 dev tun0", "net30 is a point-to-point pair");
        let def1 = plan(&environment(&[("script_type", "route-up"), ("ifconfig_local", "10.8.0.2"), ("ifconfig_remote", "10.8.0.1"), ("route_network_1", "0.0.0.0"), ("route_netmask_1", "128.0.0.0"), ("route_network_2", "128.0.0.0"), ("route_netmask_2", "128.0.0.0")]));
        let text = lines(&def1);
        assert!(text.contains(&"ip route replace 0.0.0.0/1 dev tun0".to_string()) && text.contains(&"ip route replace 128.0.0.0/1 dev tun0".to_string()));
        assert_eq!(text.last().unwrap(), "ip route replace default dev tun0");
        let pushed_default = plan(&environment(&[("script_type", "route-up"), ("ifconfig_local", "10.8.0.2"), ("ifconfig_netmask", "255.255.255.0"), ("route_network_1", "0.0.0.0"), ("route_netmask_1", "0.0.0.0")]));
        assert_eq!(lines(&pushed_default).last().unwrap(), "ip route replace default dev tun0");
        assert_eq!(def1.direct, None, "a full tunnel keeps the kill switch");
        // No redirect: the pushed routes only, and the rest goes out through eth0.
        let split = plan(&environment(&[("script_type", "route-up"), ("ifconfig_local", "10.8.0.2"), ("ifconfig_netmask", "255.255.255.0"), ("route_network_1", "10.0.0.0"), ("route_netmask_1", "255.0.0.0"), ("route_network_2", "172.16.5.9"), ("route_ipv6_network_1", "fd00:1::/48")]));
        let text = lines(&split);
        assert_eq!(text, ["ip route replace 10.0.0.0/8 dev tun0", "ip route replace 172.16.5.9/32 dev tun0", "ip -6 route replace fd00:1::/48 dev tun0"]);
        assert!(!text.iter().any(|line| line.contains("default")));
        assert_eq!(split.direct, Some(true));
        assert!(split.resolv_conf.is_none());
        // A redirect flag of "0" is not one.
        assert!(!lines(&plan(&environment(&[("script_type", "route-up"), ("ifconfig_local", "10.8.0.2"), ("redirect_gateway", "0")]))).iter().any(|line| line.contains("default")));
    }

    #[test]
    fn openvpn_down_clears_and_its_state_follows() {
        let down = plan(&environment(&[("script_type", "down"), ("dev", "tun1")]));
        assert_eq!(lines(&down), ["ip addr flush dev tun1"]);
        assert_eq!(down.resolv_conf.as_deref(), Some(WAITING_RESOLV));
        assert_eq!(plan(&environment(&[("script_type", "route-pre-down")])), Plan::default());
        // The tunnel is up once its routes are: not at `up`, or programs would start with no way out.
        let up = state_for(&environment(&[("script_type", "route-up"), ("ifconfig_local", "10.8.0.6"), ("foreign_option_1", "dhcp-option DNS 10.8.0.1")]), 7).unwrap();
        assert_eq!(up, ScriptState { state: "up".into(), error: None, since: 7, address: Some("10.8.0.6".into()), dns: vec!["10.8.0.1".into()] });
        assert_eq!(state_for(&environment(&[("script_type", "down")]), 8).unwrap().state, "down");
        assert_eq!(state_for(&environment(&[("script_type", "up"), ("ifconfig_local", "10.8.0.6")]), 9), None);
        assert_eq!(state_for(&environment(&[("script_type", "up-restart"), ("ifconfig_local", "10.8.0.6")]), 9), None);
    }
}
