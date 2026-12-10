//! `agentboard <command>`: one binary for everything the board runs outside itself.

mod core;
mod network;
mod restart;
mod take_over;

fn main() {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    match arguments.first().map(String::as_str) {
        Some("core") => core::run(&arguments[1..]),
        Some("host") => core::host(),
        Some("relay") => core::relay(&arguments[1..]),
        Some("version" | "--version" | "-V") => println!("{}", orchestration::update::installed().unwrap_or_else(|| "unknown (installed by hand)".into())),
        Some("data-folder") => println!("{}", runtime::data_folder::url().display()),
        Some("login") => finish(host::login().and_then(|()| host::install_service()).and_then(|()| host::first_board())),
        Some("logout") => finish(host::logout()),
        Some("setup") => finish(host::setup()),
        Some("status") => finish(host::status()),
        Some("vault") => match arguments.get(1).map(String::as_str) {
            Some("pull") => finish(host::vault_pull()),
            Some("status") => finish(host::vault_status()),
            _ => {
                eprintln!("{}", core::USAGE);
                std::process::exit(2);
            }
        },
        Some("boards") => finish(host::boards()),
        // A fingerprint's groups may come as separate arguments.
        Some("trust") => finish(host::trust(&arguments[1..].concat())),
        Some("untrust") => finish(host::untrust(&arguments[1..].concat())),
        Some("service") if arguments.get(1).map(String::as_str) == Some("remove") => finish(host::uninstall_service()),
        Some("service") => finish(host::install_service()),
        Some("update") => finish(core::update()),
        // What a project's network runs inside itself (docs/project-network.md): openconnect's script, and a splice to the namespace's loopback.
        Some("network-script") => std::process::exit(orchestration::project_network::script_main()),
        Some("network-connect") => match arguments.get(1).and_then(|port| port.parse::<u16>().ok()).filter(|port| *port != 0) {
            Some(port) => std::process::exit(orchestration::project_network::connect_main(port)),
            None => {
                eprintln!("usage: agentboard network-connect <port>");
                std::process::exit(2);
            }
        },
        // Between a project's `nsenter` and its sandbox: runs the command once the project's VPN is up.
        Some("network-wait") => std::process::exit(orchestration::project_network::wait_main(&arguments[1..])),
        Some("network") =>network::main(&arguments[1..]),
        _ => {
            eprintln!("{}", core::USAGE);
            std::process::exit(2);
        }
    }
}

fn finish(result: Result<(), String>) {
    if let Err(message) = result {
        eprintln!("{message}");
        std::process::exit(1);
    }
}
