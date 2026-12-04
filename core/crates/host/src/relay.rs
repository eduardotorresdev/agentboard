//! The host's standing line to the account server (docs/hosts.md): it keeps this host online,
//! registers where boards find it and hears their tickets. Boards themselves connect straight
//! to this host over its tailnet (`direct`).

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use base64::{engine::general_purpose::STANDARD, Engine};
use ed25519_dalek::SigningKey;
use tungstenite::Message;
use zeroize::Zeroizing;

use crate::account::Api;
use crate::config::{self, Config};
use crate::direct::{self, Door, Tickets};
use crate::wire::{connect, ready, wait, Refused};

pub struct Timing {
    /// The server reads a host silent for 150 seconds as offline.
    pub alive: Duration,
    pub ping: Duration,
    pub backoff: Duration,
    pub backoff_cap: Duration,
    /// A line that stayed up this long starts over from the first backoff when it drops.
    pub stable: Duration,
}

impl Default for Timing {
    fn default() -> Timing {
        Timing { alive: Duration::from_secs(60), ping: Duration::from_secs(25), backoff: Duration::from_secs(1), backoff_cap: Duration::from_secs(60), stable: Duration::from_secs(30) }
    }
}

/// Why the line stopped, until the account on disk changes (or because it did).
#[derive(Debug, PartialEq, Eq)]
pub enum Stop {
    SignedOut,
    Forgotten,
    Changed,
}

enum Ended {
    Stop(Stop),
    Retry(String),
}

fn log(message: &str) {
    eprintln!("relay[{}] {message}", std::process::id());
}

struct Line<'a> {
    server: &'a str,
    config: &'a Config,
    token: &'a str,
    timing: &'a Timing,
    /// Told whether the line is up.
    up: &'a (dyn Fn(bool) + Sync),
    /// Where boards may reach this host (`paths`), asked again with every `alive`.
    paths: &'a (dyn Fn() -> serde_json::Value + Sync),
    /// Where the tickets the server announces go.
    tickets: &'a Tickets,
    /// Whether the account on disk is no longer `config`: a new login.
    changed: &'a (dyn Fn() -> bool + Sync),
}

/// Keeps the line open, reconnecting when it drops, until the server says this host is
/// signed out or forgotten, or the account changed.
fn run(line: &Line) -> Stop {
    let mut backoff = line.timing.backoff;
    loop {
        let started = Instant::now();
        let ended = listen(line);
        (line.up)(false);
        match ended {
            Ended::Stop(stop) => return stop,
            Ended::Retry(why) => log(&format!("the line to the account server is down ({why}); trying again")),
        }
        if started.elapsed() >= line.timing.stable {
            backoff = line.timing.backoff;
        }
        // Between half and all of it, so hosts cut off together don't come back together.
        let mut random = [0u8; 1];
        let _ = getrandom::getrandom(&mut random);
        std::thread::sleep(backoff / 2 + (backoff / 2).mul_f64(random[0] as f64 / 255.0));
        backoff = (backoff * 2).min(line.timing.backoff_cap);
    }
}

fn status(status: u16) -> Option<Ended> {
    match status {
        401 => Some(Ended::Stop(Stop::SignedOut)),
        404 => Some(Ended::Stop(Stop::Forgotten)),
        _ => None,
    }
}

/// One life of the line: registers, then listens for tickets.
fn listen(line: &Line) -> Ended {
    // On every start, so the account shows this build's version and the current name.
    let api = Api::new(line.server);
    let mut paths = (line.paths)();
    if let Err(failed) = api.register(line.config, line.token, &paths) {
        return status(failed.status).unwrap_or(Ended::Retry(failed.to_string()));
    }
    let mut link = match connect(line.server, &format!("/v1/hosts/{}/listen", line.config.id), line.token) {
        Ok(link) => link,
        Err(Refused::Status(code)) => return status(code).unwrap_or(Ended::Retry(format!("the server said {code}"))),
        Err(Refused::Other(error)) => return Ended::Retry(error),
    };
    (line.up)(true);

    let start = Instant::now();
    let (mut ping_at, mut alive_at, mut unanswered) = (start + line.timing.ping, start + line.timing.alive, 0);
    loop {
        loop {
            match ready(&mut link.ws) {
                Ok(None) => break,
                Ok(Some(Message::Text(text))) if text == "pong" => unanswered = 0,
                Ok(Some(Message::Text(text))) => {
                    let notice: serde_json::Value = serde_json::from_str(&text).unwrap_or_default();
                    let mut ticket = Zeroizing::new([0u8; 32]);
                    if notice["ticket"].as_str().is_some_and(|text| text.len() == 44 && STANDARD.decode_slice(text, &mut *ticket) == Ok(32)) {
                        line.tickets.add(*ticket);
                    }
                }
                Ok(Some(Message::Close(frame))) => {
                    let code = frame.map_or(1005, |frame| u16::from(frame.code));
                    return if code == 4404 { Ended::Stop(Stop::Forgotten) } else { Ended::Retry(format!("the server closed it, {code}")) };
                }
                Ok(Some(_)) => {}
                Err(error) => return Ended::Retry(error.to_string()),
            }
        }
        let now = Instant::now();
        let mut say = |text: &str| link.ws.send(Message::Text(text.into()));
        if now >= ping_at {
            if unanswered >= 2 {
                return Ended::Retry("the server stopped answering".into());
            }
            unanswered += 1;
            ping_at = now + line.timing.ping;
            if let Err(error) = say("ping") {
                return Ended::Retry(error.to_string());
            }
        }
        if now >= alive_at {
            alive_at = now + line.timing.alive;
            if let Err(error) = say("alive") {
                return Ended::Retry(error.to_string());
            }
            if (line.changed)() {
                return Ended::Stop(Stop::Changed);
            }
            // The machine changed networks: boards must hear where it is now.
            let current = (line.paths)();
            if current != paths {
                match api.register(line.config, line.token, &current) {
                    Ok(()) => paths = current,
                    // Anything else is tried again with the next `alive`.
                    Err(failed) => {
                        if let Some(ended) = status(failed.status) {
                            return ended;
                        }
                    }
                }
            }
        }
        wait(&link.tcp, Some(ping_at.min(alive_at).saturating_duration_since(now)));
    }
}

pub fn status_file(folder: &Path) -> PathBuf {
    folder.join("relay.status")
}

/// Runs inside the daemon, forever: keeps this host online for its account and serves the
/// boards that connect over its tailnet, bridging each to the core on `core_socket`.
pub fn serve_relay(core_socket: &Path) -> ! {
    let folder = config::data_folder();
    let up = |up: bool| {
        // `agentboard status` reads this; the process id tells a stale file from a live daemon.
        let _ = std::fs::write(status_file(&folder), format!("{} {}\n", if up { "up" } else { "down" }, std::process::id()));
    };
    let written = || std::fs::metadata(folder.join("host.json")).and_then(|file| file.modified()).ok();
    let tickets = Arc::new(Tickets::new(Duration::from_secs(30)));
    // The port boards connect to directly, once this host has an identity to answer them with.
    let mut port = None;
    loop {
        up(false);
        let before = written();
        match Config::load(&folder) {
            Ok(config) => {
                if port.is_none() {
                    port = config.identity().ok().and_then(|identity| open_door(identity, core_socket, &folder, tickets.clone()));
                }
                match config.token.clone().map(Zeroizing::new) {
                    Some(token) => {
                        // A file made by this very load is not a change.
                        let before = before.or_else(written);
                        let paths = || port.map(crate::transport::paths).unwrap_or_else(|| serde_json::json!({}));
                        let line = Line { server: &config::server(), config: &config, token: &token, timing: &Timing::default(), up: &up, paths: &paths, tickets: &tickets, changed: &|| written() != before };
                        match run(&line) {
                            Stop::SignedOut => log("the account server no longer takes this host's token: run `agentboard login`"),
                            Stop::Forgotten => log("this host was removed from the account: run `agentboard login` to add it again"),
                            Stop::Changed => continue,
                        }
                    }
                    None => log("not signed in: run `agentboard login`"),
                }
            }
            Err(error) => log(&error),
        }
        // Nothing to try again until a login rewrites the account.
        while written() == before {
            std::thread::sleep(Duration::from_secs(5));
        }
    }
}

/// Starts serving boards that connect from the tailnet; the port, or None when none could be had.
fn open_door(identity: SigningKey, core: &Path, boards: &Path, tickets: Arc<Tickets>) -> Option<u16> {
    let (listeners, port) = direct::listeners().map_err(|error| log(&format!("no port for boards: {error}"))).ok()?;
    // Tailscale's relays may be across a continent: the handshake gets 10 seconds.
    let door = Arc::new(Door { identity, core: core.to_path_buf(), boards: boards.to_path_buf(), tickets, patience: Duration::from_secs(10), admits: crate::transport::is_tailscale });
    for listener in listeners {
        let door = door.clone();
        std::thread::spawn(move || direct::serve(listener, door));
    }
    Some(port)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{read_request, temporary};
    use std::io::{self, Write};
    use std::net::TcpListener;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::mpsc::{channel, Receiver, Sender};
    use std::sync::Mutex;
    use tungstenite::handshake::server::{ErrorResponse, Request, Response};
    use tungstenite::protocol::frame::coding::CloseCode;
    use tungstenite::protocol::CloseFrame;

    const TOKEN: &str = "good-token";
    const SOON: Duration = Duration::from_secs(5);

    enum Command {
        Say(String),
        Close(u16),
        Drop,
    }

    /// The server's end of a `listen` socket, served by a thread of the stub.
    struct Listen {
        path: String,
        commands: Sender<Command>,
        alive: Arc<AtomicUsize>,
        pings: Arc<AtomicUsize>,
        answers: Arc<AtomicBool>,
    }

    /// The account server as a host sees it: `PUT /v1/hosts/:id` and `listen`.
    struct Stub {
        url: String,
        listens: Receiver<Listen>,
        registrations: Arc<AtomicUsize>,
        /// The `paths` of each registration.
        registered: Arc<Mutex<Vec<serde_json::Value>>>,
    }

    fn stub() -> Stub {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let (listens, listened) = channel();
        let registrations = Arc::new(AtomicUsize::new(0));
        let counted = registrations.clone();
        let registered = Arc::new(Mutex::new(Vec::new()));
        let bodies = registered.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let (mut stream, listens, counted, bodies) = (stream.unwrap(), listens.clone(), counted.clone(), bodies.clone());
                std::thread::spawn(move || {
                    let mut start = [0u8; 4];
                    stream.peek(&mut start).unwrap();
                    if &start == b"PUT " {
                        let request = read_request(&mut stream);
                        let known = request.contains(&format!("authorization: bearer {TOKEN}\r\n")) || request.contains(&format!("Authorization: Bearer {TOKEN}\r\n"));
                        let reply = if known { "200 OK\r\nContent-Length: 2\r\n\r\n{}" } else { "401 Unauthorized\r\nContent-Length: 24\r\n\r\n{\"error\":\"unauthorized\"}" };
                        let body: serde_json::Value = serde_json::from_str(request.split_once("\r\n\r\n").unwrap().1).unwrap();
                        assert!(body.get("addresses").is_none(), "no addresses are registered");
                        bodies.lock().unwrap().push(body["paths"].clone());
                        counted.fetch_add(1, Ordering::SeqCst);
                        stream.write_all(format!("HTTP/1.1 {reply}").as_bytes()).unwrap();
                        return;
                    }
                    stream.set_nodelay(true).unwrap();
                    let mut path = String::new();
                    let check = |request: &Request, response: Response| -> Result<Response, ErrorResponse> {
                        path = request.uri().path().to_string();
                        let known = request.headers().get("Authorization").is_some_and(|value| value.to_str().unwrap() == format!("Bearer {TOKEN}"));
                        if known { Ok(response) } else { Err(Response::builder().status(401).body(None).unwrap()) }
                    };
                    let Ok(mut ws) = tungstenite::accept_hdr(stream, check) else { return };
                    assert!(path.ends_with("/listen"), "the host opens nothing but its line: {path}");
                    let (commands, commanded) = channel();
                    let (alive, pings, answers) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)), Arc::new(AtomicBool::new(true)));
                    listens.send(Listen { path, commands, alive: alive.clone(), pings: pings.clone(), answers: answers.clone() }).unwrap();
                    ws.get_ref().set_read_timeout(Some(Duration::from_millis(5))).unwrap();
                    loop {
                        match ws.read() {
                            Ok(Message::Text(text)) if text == "ping" => {
                                pings.fetch_add(1, Ordering::SeqCst);
                                if answers.load(Ordering::SeqCst) {
                                    ws.send(Message::Text("pong".into())).unwrap();
                                }
                            }
                            Ok(Message::Text(text)) if text == "alive" => drop(alive.fetch_add(1, Ordering::SeqCst)),
                            Ok(other) => panic!("unexpected on listen: {other:?}"),
                            Err(tungstenite::Error::Io(error)) if matches!(error.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => {}
                            Err(_) => return,
                        }
                        for command in commanded.try_iter() {
                            match command {
                                Command::Say(text) => ws.send(Message::Text(text)).unwrap(),
                                Command::Close(code) => {
                                    let _ = ws.close(Some(CloseFrame { code: CloseCode::from(code), reason: "".into() }));
                                    let _ = ws.flush();
                                }
                                Command::Drop => return,
                            }
                        }
                    }
                });
            }
        });
        Stub { url, listens: listened, registrations, registered }
    }

    /// A host's line running against the stub.
    struct Host {
        stub: Stub,
        id: String,
        up: Arc<Mutex<Vec<bool>>>,
        stopped: Receiver<Stop>,
        tickets: Arc<Tickets>,
        paths: Arc<Mutex<serde_json::Value>>,
        changed: Arc<AtomicBool>,
    }

    fn host(token: &'static str) -> Host {
        let stub = stub();
        let folder = temporary("relay");
        let config = Config::load(&folder).unwrap();
        let id = config.id.clone();
        let tickets = Arc::new(Tickets::new(Duration::from_secs(30)));
        let paths = Arc::new(Mutex::new(serde_json::json!({ "tailscale": { "addresses": ["100.64.0.7:47470"] } })));
        let changed = Arc::new(AtomicBool::new(false));

        let up = Arc::new(Mutex::new(Vec::new()));
        let (stop, stopped) = channel();
        let (server, seen, held, places, renewed) = (stub.url.clone(), up.clone(), tickets.clone(), paths.clone(), changed.clone());
        std::thread::spawn(move || {
            let timing = Timing { alive: Duration::from_millis(100), ping: Duration::from_millis(40), backoff: Duration::from_millis(10), backoff_cap: Duration::from_millis(40), stable: Duration::ZERO };
            let line = Line { server: &server, config: &config, token, timing: &timing, up: &move |up| seen.lock().unwrap().push(up), paths: &move || places.lock().unwrap().clone(), tickets: &held, changed: &move || renewed.load(Ordering::SeqCst) };
            let _ = stop.send(run(&line));
        });
        Host { stub, id, up, stopped, tickets, paths, changed }
    }

    impl Host {
        /// What the line said of itself so far; it says "up" a moment after the server sees it.
        fn up_is(&self, expected: &[bool]) {
            let deadline = Instant::now() + SOON;
            while *self.up.lock().unwrap() != expected && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(5));
            }
            assert_eq!(*self.up.lock().unwrap(), expected);
        }

        fn listen(&self) -> Listen {
            let listen = self.stub.listens.recv_timeout(SOON).expect("the host listens");
            assert_eq!(listen.path, format!("/v1/hosts/{}/listen", self.id));
            listen
        }
    }

    #[test]
    fn says_alive_pings_and_comes_back_when_the_line_drops() {
        let host = host(TOKEN);
        let listen = host.listen();
        std::thread::sleep(Duration::from_millis(450));
        // Every 100 ms and every 40 ms, on a machine that may be busy.
        let (alive, pings) = (listen.alive.load(Ordering::SeqCst), listen.pings.load(Ordering::SeqCst));
        assert!((2..=5).contains(&alive), "{alive} alive");
        assert!((5..=12).contains(&pings), "{pings} pings");
        assert!(host.stub.listens.try_recv().is_err(), "answered pings keep the line");

        // The server stops answering: after two unanswered pings the host starts over.
        listen.answers.store(false, Ordering::SeqCst);
        let second = host.listen();
        assert_eq!(host.stub.registrations.load(Ordering::SeqCst), 2, "registers on every start");

        // The server drops the socket.
        second.commands.send(Command::Drop).unwrap();
        let third = host.listen();
        // A newer listen replaced this one (4409): the host comes back as well.
        third.commands.send(Command::Close(4409)).unwrap();
        let fourth = host.listen();
        host.up_is(&[true, false, true, false, true, false, true]);

        // The host was forgotten (4404): it stops for good.
        fourth.commands.send(Command::Close(4404)).unwrap();
        assert_eq!(host.stopped.recv_timeout(SOON), Ok(Stop::Forgotten));
        std::thread::sleep(Duration::from_millis(150));
        assert!(host.stub.listens.try_recv().is_err());
        assert_eq!(host.stub.registrations.load(Ordering::SeqCst), 4);
    }

    #[test]
    fn hears_tickets_and_registers_where_it_is() {
        let host = host(TOKEN);
        let listen = host.listen();
        let first = host.paths.lock().unwrap().clone();
        assert_eq!(*host.stub.registered.lock().unwrap(), [first.clone()]);

        let ticket = [7u8; 32];
        listen.commands.send(Command::Say(format!(r#"{{"ticket":"{}"}}"#, STANDARD.encode(ticket)))).unwrap();
        // Not tickets: too short, and not base64.
        listen.commands.send(Command::Say(r#"{"ticket":"AAAA"}"#.into())).unwrap();
        listen.commands.send(Command::Say(format!(r#"{{"ticket":"{}"}}"#, "!".repeat(44)))).unwrap();
        let deadline = Instant::now() + SOON;
        while !host.tickets.take(&ticket) {
            assert!(Instant::now() < deadline, "the host keeps the ticket it heard");
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(!host.tickets.take(&ticket) && !host.tickets.take(&[0; 32]));

        // The machine moved: the next `alive` registers the new paths, once.
        let moved = serde_json::json!({ "tailscale": { "addresses": ["100.64.0.8:47470", "[fd7a:115c:a1e0::8]:47470"] } });
        *host.paths.lock().unwrap() = moved.clone();
        let deadline = Instant::now() + SOON;
        while host.stub.registered.lock().unwrap().len() < 2 {
            assert!(Instant::now() < deadline, "the host registers again");
            std::thread::sleep(Duration::from_millis(5));
        }
        std::thread::sleep(Duration::from_millis(250));
        assert_eq!(*host.stub.registered.lock().unwrap(), [first, moved]);
        assert!(host.stub.listens.try_recv().is_err(), "on the same line");

        // A new login on disk: the line ends, to start over with it.
        host.changed.store(true, Ordering::SeqCst);
        assert_eq!(host.stopped.recv_timeout(SOON), Ok(Stop::Changed));
    }

    #[test]
    fn stops_when_the_token_is_refused() {
        let host = host("old-token");
        assert_eq!(host.stopped.recv_timeout(SOON), Ok(Stop::SignedOut));
        assert_eq!(host.stub.registrations.load(Ordering::SeqCst), 1);
        assert_eq!(*host.up.lock().unwrap(), [false]);
        // The WebSocket's own 401, which a token ended between the two calls gets.
        let refused = connect(&host.stub.url, &format!("/v1/hosts/{}/listen", host.id), "old-token");
        assert!(matches!(refused, Err(Refused::Status(401))));
        assert!(matches!(status(401), Some(Ended::Stop(Stop::SignedOut))) && matches!(status(404), Some(Ended::Stop(Stop::Forgotten))));
    }
}
