use std::collections::HashMap;
use std::io::{self, Read, Write};
use std::net::{Ipv4Addr, Shutdown, SocketAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::os::fd::{AsRawFd, FromRawFd, RawFd};
use std::sync::{mpsc, Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use hmac::{Hmac, Mac};
use sha2::Sha256;

use crate::Uuid;

/// What an agent posted, and to which of the server's paths.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RequestKind {
    /// `ToolServer::PATH`: a JSON-RPC message, for `ToolCatalog::respond`.
    Rpc,
    /// `ToolServer::CONTEXT_PATH`: a hook's input, for `ToolCatalog::context`.
    Context,
    /// `ToolServer::QUESTION_PATH`: the questions an agent is about to ask. The reply is the
    /// hook's output, once the developer answered; none leaves them to the agent's terminal.
    Question,
    /// `ToolServer::ATTENTION_PATH`: an attention hook's input. Already answered; nothing to reply.
    Attention,
    /// `ToolServer::HOOKS_PREFIX` + an event source's id: a webhook from a program on this
    /// machine, unauthenticated here (the source checks its signature). `caller` is the source,
    /// `headers` the request's; answer with `reply_hook`.
    Hook,
}

/// One request from an authenticated element, handed to the server's handler. The agent's
/// connection waits until `reply` is called, however long that takes.
pub struct Request {
    pub caller: Uuid,
    pub kind: RequestKind,
    /// The body as posted: JSON-RPC, or a hook's input.
    pub body: Vec<u8>,
    /// The headers, lowercased, of a `Hook`; empty for the rest.
    pub headers: HashMap<String, String>,
    reply: mpsc::Sender<Option<Vec<u8>>>,
}

impl Request {
    /// A request and where its reply arrives, as the server makes them.
    pub fn new(caller: Uuid, kind: RequestKind, body: Vec<u8>) -> (Request, mpsc::Receiver<Option<Vec<u8>>>) {
        let (reply, answer) = mpsc::channel();
        (Request { caller, kind, body, headers: HashMap::new(), reply }, answer)
    }

    /// Answers with a JSON body. None is "no answer": 202 for a JSON-RPC notification, `{}`
    /// for a hook.
    pub fn reply(self, answer: Option<Vec<u8>>) {
        let _ = self.reply.send(answer);
    }

    /// Answers a `Hook` with a status and headers, no body.
    pub fn reply_hook(self, status: u16, headers: &[(&str, String)]) {
        // Carried as `<status>\n<name>: <value>\n…`, read back by `hook_answer`.
        let text = headers.iter().fold(status.to_string(), |text, (name, value)| format!("{text}\n{name}: {value}"));
        self.reply(Some(text.into_bytes()));
    }
}

/// A `reply_hook` answer: the status and headers; 500 when the owner dropped it.
fn hook_answer(answer: Option<Vec<u8>>) -> (u16, Vec<(String, String)>) {
    let text = String::from_utf8(answer.unwrap_or_default()).unwrap_or_default();
    let mut lines = text.split('\n');
    let status = lines.next().and_then(|status| status.parse().ok()).unwrap_or(500);
    (status, lines.filter_map(|line| line.split_once(": ")).map(|(name, value)| (name.to_string(), value.to_string())).collect())
}

/// Called on a connection's thread for each request: pass it to the thread that owns the board
/// (through a channel) and return.
pub type Handler = Arc<dyn Fn(Request) + Send + Sync>;

/// Carries tool calls to agents over MCP's Streamable HTTP transport, on 127.0.0.1 only.
/// Each element gets its own bearer token, which is how a request says who is asking; a request
/// without a known token is refused. Answers are plain JSON. An agent's GET opens an event
/// stream, on which `notify_tools_changed` tells it to list the tools again.
///
/// Given a `secret`, tokens are derived from it and the element's id, and `start` tries the port
/// it had before: an agent launched by an earlier run of the core then reaches the new one with
/// the URL and token it was launched with.
///
/// One thread accepts, one per connection reads requests one at a time, one writes the events.
///
/// Before the core execs a newer binary (see `Drain`), it stops accepting, lets the calls being
/// answered finish and interrupts those still open; the listening socket goes on to the new core.
pub struct ToolServer {
    shared: Arc<Shared>,
    running: Mutex<Option<Running>>,
}

const TOOLS_CHANGED: &[u8] = b"data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\n";

struct Shared {
    handler: Handler,
    secret: Option<Vec<u8>>,
    on_request: Option<Arc<dyn Fn(String) + Send + Sync>>,
    keep_alive_interval: Duration,
    tokens: Mutex<Tokens>,
    /// Open connections by a number of their own, and whether each is an event stream.
    connections: Mutex<HashMap<u64, (TcpStream, bool)>>,
    next_connection: AtomicU64,
    calls: Mutex<Calls>,
    /// Signalled when a call ends or draining stops.
    calls_changed: Condvar,
    /// Taken over from an older core: agents listed that one's tools, so a new stream starts by
    /// saying they changed.
    inherited: AtomicBool,
}

/// The calls being answered, by connection, and whether the server drains.
#[derive(Default)]
struct Calls {
    open: HashMap<u64, Call>,
    draining: bool,
}

struct Call {
    reply: mpsc::Sender<Option<Vec<u8>>>,
    kind: RequestKind,
    /// A JSON-RPC request's id; none for a notification or a hook.
    id: Option<serde_json::Value>,
    started: Instant,
}

impl Call {
    /// What answers the call when it is interrupted, `message` saying why.
    fn interrupted(&self, message: String) -> Option<Vec<u8>> {
        match self.kind {
            RequestKind::Rpc => {
                let id = self.id.clone()?;
                let result = serde_json::json!({"content": [{"type": "text", "text": message}], "isError": true});
                serde_json::to_vec(&serde_json::json!({"jsonrpc": "2.0", "id": id, "result": result})).ok()
            }
            RequestKind::Hook => Some(b"503".to_vec()),
            // Questions are left to the agent's terminal; context and attention get nothing new.
            _ => None,
        }
    }
}

#[derive(Default)]
struct Tokens {
    callers: HashMap<String, Uuid>,
    tokens: HashMap<Uuid, String>,
}

struct Running {
    address: SocketAddr,
    /// The listening socket (the accepting thread has a copy), for an exec to pass on.
    listener: TcpListener,
    stopped: Arc<AtomicBool>,
    accepting: JoinHandle<()>,
    /// Each send is a "tools changed" event to write; dropping it ends the events thread.
    events: mpsc::Sender<()>,
}

impl ToolServer {
    pub const PATH: &'static str = "/mcp";
    /// Where an agent's hooks fetch what it should have in context (see `ToolCatalog::context`).
    pub const CONTEXT_PATH: &'static str = "/mcp/context";
    /// Where an agent's hook posts the questions it is about to ask (AskUserQuestion) and waits
    /// for the developer's answers.
    pub const QUESTION_PATH: &'static str = "/mcp/question";
    /// Where an agent's hooks post that it waits on the developer, or works again.
    pub const ATTENTION_PATH: &'static str = "/mcp/attention";
    /// Where event sources' webhooks are posted, followed by the source's id.
    pub const HOOKS_PREFIX: &'static str = "/hooks/";
    pub const MAXIMUM_HOOK_BODY: usize = 256 * 1024;

    /// A stream with nothing on it this long is sent a comment, or clients time it out.
    const KEEP_ALIVE_INTERVAL: Duration = Duration::from_secs(25);
    /// A stream that takes no bytes for this long is gone.
    const STREAM_WRITE_TIMEOUT: Duration = Duration::from_secs(5);
    const MAXIMUM_HEADER: usize = 64 * 1024;
    const MAXIMUM_BODY: usize = 4 * 1024 * 1024;

    pub fn new(handler: Handler, secret: Option<Vec<u8>>) -> Self {
        Self::with(handler, secret, None, Self::KEEP_ALIVE_INTERVAL)
    }

    /// As `new`, hearing of each request (`<caller> <method>`) and stream opened, for a log.
    pub fn logging(handler: Handler, secret: Option<Vec<u8>>, on_request: Arc<dyn Fn(String) + Send + Sync>) -> Self {
        Self::with(handler, secret, Some(on_request), Self::KEEP_ALIVE_INTERVAL)
    }

    fn with(handler: Handler, secret: Option<Vec<u8>>, on_request: Option<Arc<dyn Fn(String) + Send + Sync>>, keep_alive_interval: Duration) -> Self {
        let shared = Shared {
            handler,
            secret,
            on_request,
            keep_alive_interval,
            tokens: Mutex::default(),
            connections: Mutex::default(),
            next_connection: AtomicU64::new(0),
            calls: Mutex::default(),
            calls_changed: Condvar::new(),
            inherited: AtomicBool::new(false),
        };
        Self { shared: Arc::new(shared), running: Mutex::new(None) }
    }

    /// Starts listening on `preferred_port`, or a free port when that one is taken. Returns the
    /// endpoint URL, or none if it couldn't start (or already runs).
    pub fn start(&self, preferred_port: Option<u16>) -> Option<String> {
        if self.running.lock().unwrap().is_some() {
            return None;
        }
        // std sets SO_REUSEADDR and close-on-exec, as the Swift server does by hand.
        let listen = |port: u16| TcpListener::bind((Ipv4Addr::LOCALHOST, port)).ok();
        let listener = listen(preferred_port.unwrap_or(0)).or_else(|| preferred_port.and_then(|_| listen(0)))?;
        self.start_on(listener)
    }

    /// Starts on the listening socket `fd`, handed over by the core this one was exec'd from:
    /// the agents' calls waiting in its backlog are answered here.
    pub fn start_inherited(&self, fd: RawFd) -> Option<String> {
        self.stop();
        self.shared.inherited.store(true, Ordering::SeqCst);
        // SAFETY: the old core handed the descriptor over to be owned here, once.
        self.start_on(unsafe { TcpListener::from_raw_fd(fd) })
    }

    fn start_on(&self, listener: TcpListener) -> Option<String> {
        let mut running = self.running.lock().unwrap();
        if running.is_some() {
            return None;
        }
        let address = listener.local_addr().ok()?;
        let accepting_copy = listener.try_clone().ok()?;
        let stopped = Arc::new(AtomicBool::new(false));
        let (events, pending) = mpsc::channel();

        let (shared, stop) = (self.shared.clone(), stopped.clone());
        let accepting = thread::spawn(move || {
            for stream in accepting_copy.incoming() {
                if stop.load(Ordering::SeqCst) {
                    break;
                }
                if let Ok(stream) = stream {
                    let serving = shared.clone();
                    thread::spawn(move || serving.serve(stream));
                }
                // Draining: what connects next waits in the backlog, for the core exec'd next.
                let calls = shared.calls.lock().unwrap();
                drop(shared.calls_changed.wait_while(calls, |calls| calls.draining && !stop.load(Ordering::SeqCst)).unwrap());
            }
        });
        let shared = self.shared.clone();
        thread::spawn(move || shared.write_events(pending));

        *running = Some(Running { address, listener, stopped, accepting, events });
        Some(format!("http://127.0.0.1:{}{}", address.port(), Self::PATH))
    }

    /// The listening socket, for an exec to hand on (see `start_inherited`).
    pub fn listener(&self) -> Option<RawFd> {
        self.running.lock().unwrap().as_ref().map(|running| running.listener.as_raw_fd())
    }

    /// Ends and starts draining from any thread (see `Drain`).
    pub fn drain(&self) -> Drain {
        Drain(self.shared.clone(), self.running.lock().unwrap().as_ref().map(|running| running.address))
    }

    /// Stops listening and closes every connection. The port is free when this returns.
    pub fn stop(&self) {
        let Some(running) = self.running.lock().unwrap().take() else { return };
        running.stopped.store(true, Ordering::SeqCst);
        self.drain().end();
        // The accept thread sleeps in `accept`: a connection wakes it to see it stopped.
        if TcpStream::connect(running.address).is_ok() {
            let _ = running.accepting.join();
        }
        for (stream, _) in self.shared.connections.lock().unwrap().values() {
            let _ = stream.shutdown(Shutdown::Both);
        }
    }

    /// Tells every agent with a stream open to list the tools again.
    pub fn notify_tools_changed(&self) {
        if let Some(running) = &*self.running.lock().unwrap() {
            let _ = running.events.send(());
        }
    }

    /// The token `element` authenticates with; the same one every time until revoked.
    pub fn token(&self, element: Uuid) -> String {
        let mut all = self.shared.tokens.lock().unwrap();
        if let Some(token) = all.tokens.get(&element) {
            return token.clone();
        }
        let token = match &self.shared.secret {
            Some(secret) => {
                let mut code = Hmac::<Sha256>::new_from_slice(secret).expect("HMAC takes a key of any length");
                code.update(element.to_string().as_bytes());
                code.finalize().into_bytes().iter().map(|byte| format!("{byte:02x}")).collect()
            }
            None => format!("{}{}", Uuid::new(), Uuid::new()),
        };
        all.tokens.insert(element, token.clone());
        all.callers.insert(token.clone(), element);
        token
    }

    pub fn revoke(&self, element: Uuid) {
        let mut all = self.shared.tokens.lock().unwrap();
        if let Some(token) = all.tokens.remove(&element) {
            all.callers.remove(&token);
        }
    }
}

impl Drop for ToolServer {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Lets the calls being answered finish before an exec: see `wait`.
pub struct Drain(Arc<Shared>, Option<SocketAddr>);

impl Drain {
    /// Stops taking calls (new connections wait in the backlog; idle ones and event streams are
    /// closed, so agents reconnect there), waits up to `wait` for the calls being answered,
    /// then answers each one still open with `interrupted(seconds it ran)` (a tool error, for
    /// a tool call) and returns once those answers are written. Blocks: call it off the main
    /// loop, which answers the calls.
    pub fn wait(&self, wait: Duration, interrupted: impl Fn(u64) -> String) {
        let shared = &self.0;
        let deadline = Instant::now() + wait;
        let mut calls = shared.calls.lock().unwrap();
        calls.draining = true;
        for (id, (stream, _)) in shared.connections.lock().unwrap().iter() {
            if !calls.open.contains_key(id) {
                let _ = stream.shutdown(Shutdown::Both);
            }
        }
        // The accepting thread sleeps in `accept`: a connection wakes it to see it drains.
        drop(calls);
        drop(self.1.map(TcpStream::connect));
        calls = shared.calls.lock().unwrap();
        calls = shared.calls_changed.wait_timeout_while(calls, deadline.saturating_duration_since(Instant::now()), |calls| !calls.open.is_empty()).unwrap().0;
        for call in calls.open.values() {
            let _ = call.reply.send(call.interrupted(interrupted(call.started.elapsed().as_secs())));
        }
        // Until the connections wrote those answers; one that can't take them is gone anyway.
        drop(shared.calls_changed.wait_timeout_while(calls, Duration::from_secs(5), |calls| !calls.open.is_empty()).unwrap());
    }

    /// Takes calls again (the exec failed).
    pub fn end(&self) {
        self.0.calls.lock().unwrap().draining = false;
        self.0.calls_changed.notify_all();
    }
}

/// One whole HTTP request, taken off a connection's buffer.
#[derive(Debug, PartialEq)]
enum Parsed {
    /// More bytes are needed.
    Incomplete,
    /// Not a request this server takes: answered with this status, and the connection closed.
    Refused(u16, &'static str),
    Request { method: String, path: String, headers: HashMap<String, String>, body: Vec<u8> },
}

fn parse(buffer: &mut Vec<u8>) -> Parsed {
    let Some(header_end) = buffer.windows(4).position(|window| window == b"\r\n\r\n") else {
        return if buffer.len() > ToolServer::MAXIMUM_HEADER { Parsed::Refused(431, "Request Header Fields Too Large") } else { Parsed::Incomplete };
    };
    let head = String::from_utf8_lossy(&buffer[..header_end]).into_owned();
    let mut lines = head.split("\r\n");
    let request_line: Vec<&str> = lines.next().unwrap_or("").split(' ').filter(|part| !part.is_empty()).collect();
    let mut headers = HashMap::new();
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            headers.insert(name.trim().to_lowercase(), value.trim().to_string());
        }
    }
    let length = headers.get("content-length").map_or(Some(0), |length| length.parse::<usize>().ok());
    let (Some(length), true) = (length.filter(|length| *length <= ToolServer::MAXIMUM_BODY), request_line.len() >= 2) else {
        return Parsed::Refused(400, "Bad Request");
    };
    let body_start = header_end + 4;
    if buffer.len() - body_start < length {
        return Parsed::Incomplete;
    }
    let body = buffer[body_start..body_start + length].to_vec();
    let method = request_line[0].to_string();
    let path = request_line[1].split('?').find(|part| !part.is_empty()).unwrap_or("").to_string();
    buffer.drain(..body_start + length);
    Parsed::Request { method, path, headers, body }
}

fn reply(stream: &mut TcpStream, status: u16, reason: &str, headers: &[(&str, &str)], body: &[u8], close: bool) -> io::Result<()> {
    let mut head = format!("HTTP/1.1 {status} {reason}\r\nContent-Length: {}\r\n", body.len());
    head += if close { "Connection: close\r\n" } else { "Connection: keep-alive\r\n" };
    for (name, value) in headers {
        head += &format!("{name}: {value}\r\n");
    }
    let mut bytes = (head + "\r\n").into_bytes();
    bytes.extend_from_slice(body);
    stream.write_all(&bytes)
}

const JSON: [(&str, &str); 1] = [("Content-Type", "application/json")];

fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        410 => "Gone",
        413 => "Content Too Large",
        415 => "Unsupported Media Type",
        429 => "Too Many Requests",
        _ => "Error",
    }
}

impl Shared {
    fn caller(&self, authorization: Option<&String>) -> Option<Uuid> {
        let authorization = authorization?;
        // Matched on the bytes, so an odd header can't split a character.
        if !authorization.as_bytes().get(..7)?.eq_ignore_ascii_case(b"bearer ") {
            return None;
        }
        let token = authorization.get(7..)?.trim_matches(crate::is_inline_space);
        self.tokens.lock().unwrap().callers.get(token).copied()
    }

    /// `request` is being answered on connection `id`.
    fn begin(&self, id: u64, request: &Request, rpc_id: Option<serde_json::Value>) {
        self.calls.lock().unwrap().open.insert(id, Call { reply: request.reply.clone(), kind: request.kind, id: rpc_id, started: Instant::now() });
    }

    /// The call on connection `id` was answered.
    fn end(&self, id: u64) {
        self.calls.lock().unwrap().open.remove(&id);
        self.calls_changed.notify_all();
    }

    /// One TCP connection: HTTP/1.1 requests read one at a time, kept alive between them.
    fn serve(&self, mut stream: TcpStream) {
        let id = self.next_connection.fetch_add(1, Ordering::Relaxed);
        if let Ok(copy) = stream.try_clone() {
            self.connections.lock().unwrap().insert(id, (copy, false));
        }
        let _ = self.exchange(&mut stream, id);
        self.connections.lock().unwrap().remove(&id);
        let _ = stream.shutdown(Shutdown::Both);
    }

    /// Answers the connection's requests until it closes; an error is the agent gone.
    fn exchange(&self, stream: &mut TcpStream, id: u64) -> io::Result<()> {
        let mut buffer = Vec::new();
        let mut chunk = vec![0; 65536];
        let mut peer_closed = false;
        loop {
            let (method, path, headers, body) = match parse(&mut buffer) {
                Parsed::Incomplete if peer_closed => return Ok(()),
                Parsed::Incomplete => {
                    match stream.read(&mut chunk) {
                        Ok(count) if count > 0 => buffer.extend_from_slice(&chunk[..count]),
                        Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                        _ => peer_closed = true,
                    }
                    continue;
                }
                Parsed::Refused(status, reason) => return reply(stream, status, reason, &[], b"", true),
                Parsed::Request { method, path, headers, body } => (method, path, headers, body),
            };
            let close = headers.get("connection").is_some_and(|value| value.eq_ignore_ascii_case("close")) || peer_closed;
            if let Some(source) = path.strip_prefix(ToolServer::HOOKS_PREFIX) {
                let (status, extra) = self.hook(&method, source, headers, body);
                let extra: Vec<(&str, &str)> = extra.iter().map(|(name, value)| (name.as_str(), value.as_str())).collect();
                reply(stream, status, reason(status), &extra, b"", close)?;
                if close {
                    return Ok(());
                }
                continue;
            }
            let kind = match path.as_str() {
                ToolServer::PATH => Some(RequestKind::Rpc),
                ToolServer::CONTEXT_PATH => Some(RequestKind::Context),
                ToolServer::QUESTION_PATH => Some(RequestKind::Question),
                ToolServer::ATTENTION_PATH => Some(RequestKind::Attention),
                _ => None,
            };
            let caller = self.caller(headers.get("authorization"));
            match (kind, caller) {
                (None, _) => reply(stream, 404, "Not Found", &[], b"", close)?,
                (_, None) => reply(stream, 401, "Unauthorized", &[], b"", close)?,
                (Some(_), Some(caller)) if method == "GET" && headers.get("accept").is_some_and(|accept| accept.contains("text/event-stream")) => {
                    return self.stream(stream, id, caller);
                }
                (Some(_), Some(_)) if method != "POST" => reply(stream, 405, "Method Not Allowed", &[("Allow", "GET, POST")], b"", close)?,
                (Some(kind), Some(caller)) => {
                    if let (RequestKind::Rpc, Some(log)) = (kind, &self.on_request) {
                        let message: Option<serde_json::Value> = serde_json::from_slice(&body).ok();
                        let name = message.as_ref().and_then(|message| message.get("method")?.as_str()).unwrap_or("?");
                        log(format!("{caller} {name}"));
                    }
                    let rpc_id = if kind == RequestKind::Rpc { serde_json::from_slice::<serde_json::Value>(&body).ok().and_then(|message| message.get("id").cloned()) } else { None };
                    let (request, answer) = Request::new(caller, kind, body);
                    // An attention hook is heard, not waited for.
                    let answer = if kind == RequestKind::Attention {
                        (self.handler)(request);
                        Ok(None)
                    } else {
                        self.begin(id, &request, rpc_id);
                        (self.handler)(request);
                        answer.recv()
                    };
                    // Draining: the agent's next call goes to a new connection, which waits in the backlog.
                    let close = close || self.calls.lock().unwrap().draining;
                    let written = match (kind, answer) {
                        (_, Ok(Some(answer))) => reply(stream, 200, "OK", &JSON, &answer, close),
                        (RequestKind::Rpc, Ok(None)) => reply(stream, 202, "Accepted", &[], b"", close),
                        // The owner dropped the call unanswered.
                        (RequestKind::Rpc, Err(_)) => reply(stream, 500, "Internal Server Error", &[], b"", true).and(Err(io::ErrorKind::Other.into())),
                        _ => reply(stream, 200, "OK", &JSON, b"{}", close),
                    };
                    // Ended once its answer is written: a drain waits for that before the exec.
                    self.end(id);
                    written?;
                }
            }
            if close {
                return Ok(());
            }
        }
    }

    /// An event source's webhook. Never any Access-Control-* header: a browser page can't
    /// preflight (OPTIONS is refused), and one that posts anyway sends an Origin, refused too.
    fn hook(&self, method: &str, source: &str, headers: HashMap<String, String>, body: Vec<u8>) -> (u16, Vec<(String, String)>) {
        if method != "POST" {
            return (405, vec![("Allow".into(), "POST".into())]);
        }
        if body.len() > ToolServer::MAXIMUM_HOOK_BODY {
            return (413, Vec::new());
        }
        if headers.contains_key("origin") {
            return (403, Vec::new());
        }
        if !headers.get("content-type").is_some_and(|kind| kind.to_lowercase().starts_with("application/json")) {
            return (415, Vec::new());
        }
        let Some(source) = Uuid::parse(source) else { return (404, Vec::new()) };
        let (mut request, answer) = Request::new(source, RequestKind::Hook, body);
        request.headers = headers;
        // Not a connection's own number: hooks are counted down from the top.
        let call = u64::MAX - self.next_connection.fetch_add(1, Ordering::Relaxed);
        self.begin(call, &request, None);
        (self.handler)(request);
        let answer = answer.recv().ok().flatten();
        self.end(call);
        hook_answer(answer)
    }

    /// Answers with an event stream that stays open: the head now, events as they come. Nothing
    /// more is expected from the agent on it; it ends when the agent goes.
    fn stream(&self, stream: &mut TcpStream, id: u64, caller: Uuid) -> io::Result<()> {
        if let Some(log) = &self.on_request {
            log(format!("{caller} opened a stream"));
        }
        stream.set_write_timeout(Some(ToolServer::STREAM_WRITE_TIMEOUT))?;
        // Events go only after the head, and from the moment it went: the head is written holding the lock.
        {
            let mut connections = self.connections.lock().unwrap();
            stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n")?;
            if self.inherited.load(Ordering::SeqCst) {
                stream.write_all(TOOLS_CHANGED)?;
            }
            if let Some(connection) = connections.get_mut(&id) {
                connection.1 = true;
            }
        }
        let mut chunk = [0; 4096];
        loop {
            match stream.read(&mut chunk) {
                Ok(0) => return Ok(()),
                Err(error) if error.kind() != io::ErrorKind::Interrupted => return Err(error),
                _ => {}
            }
        }
    }

    /// Writes to every stream what `pending` asks for, and a comment every keep-alive interval,
    /// until the server stops. On a thread of its own, so a stream that stalls holds up no caller.
    fn write_events(&self, pending: mpsc::Receiver<()>) {
        let mut next_keep_alive = Instant::now() + self.keep_alive_interval;
        loop {
            let event: &[u8] = match pending.recv_timeout(next_keep_alive.saturating_duration_since(Instant::now())) {
                Ok(()) => TOOLS_CHANGED,
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    next_keep_alive += self.keep_alive_interval;
                    b": keep-alive\n\n"
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => return,
            };
            let streams: Vec<TcpStream> =
                self.connections.lock().unwrap().values().filter(|(_, is_stream)| *is_stream).filter_map(|(stream, _)| stream.try_clone().ok()).collect();
            for mut stream in streams {
                if stream.write_all(event).is_err() {
                    // Its connection's thread sees the end and forgets it.
                    let _ = stream.shutdown(Shutdown::Both);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_hook_answer_carries_its_status_and_headers() {
        let (request, answer) = Request::new(Uuid::new(), RequestKind::Hook, Vec::new());
        request.reply_hook(429, &[("Retry-After", "12".into())]);
        assert_eq!(hook_answer(answer.recv().unwrap()), (429, vec![("Retry-After".to_string(), "12".to_string())]));
        // Dropped unanswered.
        assert_eq!(hook_answer(None), (500, Vec::new()));
    }

    #[test]
    fn parses_requests_one_at_a_time() {
        let mut buffer = b"POST /mcp?x=1 HTTP/1.1\r\nContent-Length: 2\r\nAUTHORIZATION:  Bearer t \r\n\r\n{}GET /mcp HT".to_vec();
        let Parsed::Request { method, path, headers, body } = parse(&mut buffer) else { panic!("no request") };
        assert_eq!((method.as_str(), path.as_str(), body.as_slice()), ("POST", "/mcp", b"{}".as_slice()));
        assert_eq!(headers["authorization"], "Bearer t");
        assert_eq!(parse(&mut buffer), Parsed::Incomplete);
        assert_eq!(buffer, b"GET /mcp HT");

        assert_eq!(parse(&mut b"POST /mcp HTTP/1.1\r\nContent-Length: 5\r\n\r\n{}".to_vec()), Parsed::Incomplete);
        assert_eq!(parse(&mut b"POST /mcp HTTP/1.1\r\nContent-Length: x\r\n\r\n".to_vec()), Parsed::Refused(400, "Bad Request"));
        assert_eq!(parse(&mut b"POST /mcp HTTP/1.1\r\nContent-Length: 4194305\r\n\r\n".to_vec()), Parsed::Refused(400, "Bad Request"));
        assert_eq!(parse(&mut b"POST\r\n\r\n".to_vec()), Parsed::Refused(400, "Bad Request"));
        assert_eq!(parse(&mut vec![b'a'; ToolServer::MAXIMUM_HEADER + 1]), Parsed::Refused(431, "Request Header Fields Too Large"));
    }

    /// An idle stream is sent a comment, so clients don't time it out.
    #[test]
    fn idle_streams_are_kept_alive() {
        let server = ToolServer::with(Arc::new(|_| {}), None, None, Duration::from_millis(50));
        let url = server.start(None).unwrap();
        let token = server.token(Uuid::new());
        let mut stream = TcpStream::connect(url.trim_start_matches("http://").trim_end_matches("/mcp")).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        write!(stream, "GET /mcp HTTP/1.1\r\nAuthorization: Bearer {token}\r\nAccept: text/event-stream\r\n\r\n").unwrap();
        let mut received = Vec::new();
        let mut chunk = [0; 256];
        while !String::from_utf8_lossy(&received).contains("\r\n\r\n: keep-alive\n\n: keep-alive\n\n") {
            let count = stream.read(&mut chunk).unwrap();
            assert!(count > 0, "the stream closed");
            received.extend_from_slice(&chunk[..count]);
        }
    }

    /// After an update in place, an agent that reconnects lists the new core's tools.
    #[test]
    fn a_stream_on_an_inherited_socket_starts_with_the_tools_changed() {
        use std::os::fd::IntoRawFd;
        let server = ToolServer::new(Arc::new(|_| {}), None);
        let url = server.start_inherited(TcpListener::bind("127.0.0.1:0").unwrap().into_raw_fd()).unwrap();
        let token = server.token(Uuid::new());
        let mut stream = TcpStream::connect(url.trim_start_matches("http://").trim_end_matches("/mcp")).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        write!(stream, "GET /mcp HTTP/1.1\r\nAuthorization: Bearer {token}\r\nAccept: text/event-stream\r\n\r\n").unwrap();
        let mut received = String::new();
        let mut chunk = [0; 256];
        while !received.contains("tools/list_changed") {
            let count = stream.read(&mut chunk).unwrap();
            assert!(count > 0, "the stream closed");
            received += &String::from_utf8_lossy(&chunk[..count]);
        }
    }

    /// A drain lets a quick call finish, interrupts one still open at the deadline with a tool
    /// error, and leaves the next connection in the backlog until it ends.
    #[test]
    fn a_drain_interrupts_the_calls_still_open_at_its_deadline() {
        let held = Arc::new(Mutex::new(Vec::new()));
        let holding = held.clone();
        let server = ToolServer::new(Arc::new(move |request: Request| holding.lock().unwrap().push(request)), None);
        let url = server.start(None).unwrap();
        let address = url.trim_start_matches("http://").trim_end_matches("/mcp").to_string();
        let token = server.token(Uuid::new());
        let call = |id: u32| {
            let mut stream = TcpStream::connect(&address).unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
            let body = format!(r#"{{"jsonrpc":"2.0","id":{id},"method":"tools/call","params":{{"name":"wait"}}}}"#);
            write!(stream, "POST /mcp HTTP/1.1\r\nAuthorization: Bearer {token}\r\nContent-Length: {}\r\n\r\n{body}", body.len()).unwrap();
            stream
        };
        let answer = |mut stream: TcpStream| {
            let mut text = String::new();
            let _ = stream.read_to_string(&mut text);
            text
        };
        let open = call(7);
        while held.lock().unwrap().is_empty() {
            thread::sleep(Duration::from_millis(5));
        }
        let drain = server.drain();
        let draining = thread::spawn(move || drain.wait(Duration::from_millis(300), |seconds| format!("Interrupted after {seconds} s; call it again.")));
        thread::sleep(Duration::from_millis(100));
        let waiting = call(8);
        draining.join().unwrap();
        let text = answer(open);
        assert!(text.starts_with("HTTP/1.1 200") && text.contains("Connection: close"), "{text}");
        let body: serde_json::Value = serde_json::from_str(text.split("\r\n\r\n").nth(1).unwrap()).unwrap();
        assert_eq!(body["id"], 7);
        assert_eq!(body["result"]["isError"], true);
        assert_eq!(body["result"]["content"][0]["text"], "Interrupted after 0 s; call it again.");
        // The one that came during the drain waits in the backlog until it ends.
        assert_eq!(held.lock().unwrap().len(), 1);
        server.drain().end();
        while held.lock().unwrap().len() < 2 {
            thread::sleep(Duration::from_millis(5));
        }
        held.lock().unwrap().pop().unwrap().reply(Some(b"{}".to_vec()));
        assert!(answer(waiting).starts_with("HTTP/1.1 200"));
    }
}
