//! The app's local API: JSON-RPC 2.0, one JSON object per line, over a Unix socket.
//! Streaming methods send notifications (`chat.delta`) before their result.

use serde_json::{json, Value};
use std::fmt;
use std::io::{self, BufRead, BufReader, ErrorKind, Read, Write};
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// The longest line read from the app (and, in `mindora mcp`, from its client). A longer one
/// fails its request instead of growing a buffer without bound.
pub const MAX_LINE: usize = 32 * 1024 * 1024;

/// How long mindora waits for the app, all in one place. A wait is for the next bytes to arrive,
/// so a reply that keeps streaming in keeps its request alive.
pub mod wait {
    use std::time::Duration;

    /// To connect. The socket is local, so anything slower means the app is stuck.
    pub const CONNECT: Duration = Duration::from_secs(5);
    /// A reply to most requests: `status`, `models`, `usage`, a save, most meeting tools.
    pub const REPLY: Duration = Duration::from_secs(30);
    /// `doctor`, which checks the engine and every model backend.
    pub const DOCTOR: Duration = Duration::from_secs(60);
    /// Between lines of a streamed reply (`chat` with `stream`), once the first has come.
    pub const STREAM_IDLE: Duration = Duration::from_secs(120);
    /// `meeting rewrite`, which queues a new summary.
    pub const SUMMARY: Duration = Duration::from_secs(120);
    /// `meeting import yogurt`, which first reads Yogurt's history through Yogurt's own MCP.
    pub const IMPORT: Duration = Duration::from_secs(300);
    /// A reply a model writes in one piece (`meeting ask`, or `chat` without `stream`), and the
    /// first line of a streamed one: a model loading, a long prompt or a reasoning model's
    /// thinking can come before it. The app allows a model this long too.
    pub const ANSWER: Duration = Duration::from_secs(600);
}

/// How long a request may go without sending anything: before its first line, and between lines
/// once its reply has started.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Wait {
    pub first: Duration,
    pub between: Duration,
}

impl Wait {
    fn same(duration: Duration) -> Self {
        Wait { first: duration, between: duration }
    }
}

/// How long `method` may go without sending anything before mindora gives up on it.
pub fn reply_timeout(method: &str, params: &Value) -> Wait {
    match method {
        "chat" if params["stream"].as_bool() == Some(true) => Wait { first: wait::ANSWER, between: wait::STREAM_IDLE },
        "chat" => Wait::same(wait::ANSWER),
        "doctor" => Wait::same(wait::DOCTOR),
        // A run waits on models and on your approvals; each event resets the wait.
        "agent.run" => Wait::same(wait::ANSWER),
        // Runs a whole scheduled task before it answers.
        "schedules.run" => Wait::same(wait::ANSWER),
        // The voice assistant thinks, then speaks its answer before it replies.
        "assistant.ask" => Wait::same(wait::ANSWER),
        "tools/call" => Wait::same(match params["name"].as_str() {
            Some("ask") => wait::ANSWER,
            Some("rewrite_summary") => wait::SUMMARY,
            Some("import_from_yogurt") => wait::IMPORT,
            _ => wait::REPLY,
        }),
        _ => Wait::same(wait::REPLY),
    }
}

/// "30 s", "2 min".
pub fn span(duration: Duration) -> String {
    let seconds = duration.as_secs();
    if seconds >= 120 && seconds.is_multiple_of(60) { format!("{} min", seconds / 60) } else { format!("{seconds} s") }
}

/// "32 MB".
pub fn size(bytes: usize) -> String {
    if bytes >= 1 << 20 { format!("{} MB", bytes >> 20) } else { format!("{bytes} bytes") }
}

#[derive(Debug)]
pub enum RpcError {
    /// Nothing is listening: the app isn't running.
    NotRunning(PathBuf),
    /// Nothing came for `waited`: the app is busy or stuck. `started`: part of the reply had come.
    Timeout { waited: Duration, started: bool },
    /// A line of the reply was over `MAX_LINE`.
    TooLong,
    Io(std::io::Error),
    /// The app answered with a JSON-RPC error (codes in docs/specs/M0.3.md).
    #[allow(dead_code)]
    Remote { code: i64, message: String },
    Protocol(String),
}

impl fmt::Display for RpcError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            RpcError::NotRunning(path) => write!(
                f,
                "Mindora isn't running (nothing at {}). Start it from ~/Applications or with `make run`.",
                path.display()
            ),
            RpcError::Timeout { waited, started: false } => write!(f, "Mindora didn't answer in {}; is it busy or stuck?", span(*waited)),
            RpcError::Timeout { waited, started: true } => write!(f, "Mindora stopped answering for {}; is it busy or stuck?", span(*waited)),
            RpcError::TooLong => write!(f, "Mindora's reply is over {}, too big to read.", size(MAX_LINE)),
            RpcError::Io(error) => write!(f, "{error}"),
            RpcError::Remote { message, .. } => write!(f, "{message}"),
            RpcError::Protocol(message) => write!(f, "unexpected reply from Mindora: {message}"),
        }
    }
}

impl From<std::io::Error> for RpcError {
    fn from(error: std::io::Error) -> Self {
        RpcError::Io(error)
    }
}

/// `$MINDORA_SOCKET`, or where the app listens: `~/Library/Application Support/Mindora/run/mindora.sock`.
pub fn socket_path() -> PathBuf {
    if let Ok(path) = std::env::var("MINDORA_SOCKET") {
        return PathBuf::from(path);
    }
    let home = std::env::var("HOME").unwrap_or_default();
    PathBuf::from(home).join("Library/Application Support/Mindora/run/mindora.sock")
}

/// Connects to the socket, giving up after `timeout` with a `TimedOut` error. std has no connect
/// timeout for Unix sockets, so the attempt runs on a helper thread; one that hangs is left behind.
pub fn connect(path: &Path, timeout: Duration) -> io::Result<UnixStream> {
    let (tx, rx) = mpsc::channel();
    let target = path.to_path_buf();
    std::thread::Builder::new().name("connect".into()).spawn(move || {
        let _ = tx.send(UnixStream::connect(target));
    })?;
    match rx.recv_timeout(timeout) {
        Ok(result) => result,
        Err(RecvTimeoutError::Timeout) => {
            Err(io::Error::new(ErrorKind::TimedOut, format!("Mindora didn't answer in {}; is it busy or stuck?", span(timeout))))
        }
        Err(RecvTimeoutError::Disconnected) => Err(io::Error::other("the connection attempt failed")),
    }
}

/// A line read by `read_line`.
#[derive(Debug, PartialEq)]
pub enum Line {
    Text(String),
    /// Longer than the limit: its first `limit + 1` bytes. The rest is still unread; `skip_line` drops it.
    TooLong(Vec<u8>),
}

/// Reads one line, without its line ending, holding at most `limit + 1` bytes of it: a longer line
/// comes back as `TooLong`. `None` at the end of the stream.
pub fn read_line(reader: &mut impl BufRead, limit: usize) -> io::Result<Option<Line>> {
    let mut bytes = Vec::new();
    let read = reader.by_ref().take(limit as u64 + 1).read_until(b'\n', &mut bytes)?;
    if read == 0 {
        return Ok(None);
    }
    if bytes.last() == Some(&b'\n') {
        bytes.pop();
        if bytes.last() == Some(&b'\r') {
            bytes.pop();
        }
    } else if bytes.len() > limit {
        return Ok(Some(Line::TooLong(bytes)));
    }
    String::from_utf8(bytes)
        .map(|text| Some(Line::Text(text)))
        .map_err(|_| io::Error::new(ErrorKind::InvalidData, "stream did not contain valid UTF-8"))
}

/// Reads and drops the rest of a line that was too long, up to and including its newline,
/// showing `see` each piece of it (without the newline) on the way.
pub fn skip_line(reader: &mut impl BufRead, mut see: impl FnMut(&[u8])) -> io::Result<()> {
    loop {
        let buffer = match reader.fill_buf() {
            Ok(buffer) => buffer,
            Err(error) if error.kind() == ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        };
        if buffer.is_empty() {
            return Ok(());
        }
        match buffer.iter().position(|&byte| byte == b'\n') {
            Some(end) => {
                see(&buffer[..end]);
                reader.consume(end + 1);
                return Ok(());
            }
            None => {
                see(buffer);
                let length = buffer.len();
                reader.consume(length);
            }
        }
    }
}

/// Lets another thread stop a request in flight, such as a reply you don't want to wait for.
#[derive(Clone, Default)]
pub struct Cancel(Arc<Mutex<(bool, Option<UnixStream>)>>);

impl Cancel {
    /// Stops the request; asked before it has connected, it stops as soon as it does.
    pub fn cancel(&self) {
        let mut state = self.0.lock().unwrap();
        state.0 = true;
        if let Some(stream) = state.1.take() {
            let _ = stream.shutdown(Shutdown::Both);
        }
    }

    fn attach(&self, stream: &UnixStream) -> std::io::Result<()> {
        let mut state = self.0.lock().unwrap();
        if state.0 {
            let _ = stream.shutdown(Shutdown::Both);
            return Err(std::io::Error::new(ErrorKind::Interrupted, "stopped"));
        }
        state.1 = Some(stream.try_clone()?);
        Ok(())
    }
}

/// Model text without control characters (other than newline and tab), so a reply can't
/// send escape sequences to your terminal.
pub fn sanitize(text: &str) -> String {
    text.chars().filter(|&c| c == '\n' || c == '\t' || !(c.is_control())).collect()
}

#[derive(Clone)]
pub struct Client {
    pub path: PathBuf,
}

impl Client {
    pub fn new() -> Self {
        Client { path: socket_path() }
    }

    pub fn call(&self, method: &str, params: Value) -> Result<Value, RpcError> {
        self.call_streaming(method, params, None, |_, _| {})
    }

    /// Sends one request and returns its result, passing notifications to `on_note` as they arrive.
    /// Gives up when the app sends nothing for as long as `reply_timeout(method)` allows.
    pub fn call_streaming(
        &self,
        method: &str,
        params: Value,
        cancel: Option<&Cancel>,
        on_note: impl FnMut(&str, &Value),
    ) -> Result<Value, RpcError> {
        let wait = reply_timeout(method, &params);
        self.request(method, params, cancel, wait, on_note)
    }

    fn request(
        &self,
        method: &str,
        params: Value,
        cancel: Option<&Cancel>,
        wait: Wait,
        mut on_note: impl FnMut(&str, &Value),
    ) -> Result<Value, RpcError> {
        let mut stream = connect(&self.path, wait::CONNECT).map_err(|error| match error.kind() {
            ErrorKind::NotFound | ErrorKind::ConnectionRefused => RpcError::NotRunning(self.path.clone()),
            ErrorKind::TimedOut => RpcError::Timeout { waited: wait::CONNECT, started: false },
            _ => RpcError::Io(error),
        })?;
        if let Some(cancel) = cancel {
            cancel.attach(&stream)?;
        }
        // Both timeouts are per read or write: what counts is how long nothing moves. Setting one
        // fails (EINVAL on macOS) only once the app has closed the connection, and then what it
        // sent is already here to read and nothing more can come, so a failure is ignored; the
        // same goes for the half-close (ENOTCONN).
        let _ = stream.set_read_timeout(Some(wait.first));
        let _ = stream.set_write_timeout(Some(wait.between));
        let request = json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params});
        stream.write_all(format!("{request}\n").as_bytes()).map_err(|error| failed(error, wait.between, false))?;
        let _ = stream.shutdown(Shutdown::Write);
        let timeouts = stream.try_clone()?;
        let started = || {
            let _ = timeouts.set_read_timeout(Some(wait.between));
        };
        read_reply(&mut BufReader::new(stream), MAX_LINE, wait, started, &mut on_note)
    }
}

/// Reads lines until the result, passing notifications on. The socket waits `wait.first` for the
/// first line; `started` then sets it to `wait.between`. Fails on a line over `limit`, on a wait
/// that runs out, and when the stream ends first.
fn read_reply(
    reader: &mut impl BufRead,
    limit: usize,
    wait: Wait,
    mut started: impl FnMut(),
    on_note: &mut impl FnMut(&str, &Value),
) -> Result<Value, RpcError> {
    let mut replying = false;
    loop {
        match read_line(reader, limit) {
            Ok(Some(Line::Text(line))) => {
                if let Some(result) = parse_line(&line, on_note)? {
                    return Ok(result);
                }
                if !replying {
                    replying = true;
                    started();
                }
            }
            Ok(Some(Line::TooLong(_))) => return Err(RpcError::TooLong),
            Ok(None) => return Err(RpcError::Protocol("the connection closed without a reply".into())),
            Err(error) => return Err(failed(error, if replying { wait.between } else { wait.first }, replying)),
        }
    }
}

/// An I/O error, or a timeout when the socket's read or write timeout ran out.
fn failed(error: io::Error, timeout: Duration, started: bool) -> RpcError {
    match error.kind() {
        ErrorKind::WouldBlock | ErrorKind::TimedOut => RpcError::Timeout { waited: timeout, started },
        _ => RpcError::Io(error),
    }
}

/// One line from the app: a notification (passed on, `None`), the result, or an error.
pub fn parse_line(line: &str, on_note: &mut impl FnMut(&str, &Value)) -> Result<Option<Value>, RpcError> {
    if line.trim().is_empty() {
        return Ok(None);
    }
    let message: Value = serde_json::from_str(line).map_err(|error| RpcError::Protocol(error.to_string()))?;
    if message.get("id").is_none() {
        if let Some(method) = message.get("method").and_then(Value::as_str) {
            on_note(method, message.get("params").unwrap_or(&Value::Null));
        }
        return Ok(None);
    }
    if let Some(error) = message.get("error") {
        return Err(RpcError::Remote {
            code: error.get("code").and_then(Value::as_i64).unwrap_or(0),
            message: error.get("message").and_then(Value::as_str).unwrap_or("unknown error").to_string(),
        });
    }
    Ok(Some(message.get("result").cloned().unwrap_or(Value::Null)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    use std::os::unix::net::UnixListener;
    use std::time::Instant;

    /// A folder and a socket path in it, unique to one test.
    fn socket_in(name: &str) -> (PathBuf, PathBuf) {
        let folder = std::env::temp_dir().join(format!("mindora-{name}-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let path = folder.join("test.sock");
        let _ = std::fs::remove_file(&path);
        (folder, path)
    }

    /// A reader whose socket timeout has run out.
    struct Stalled;

    impl Read for Stalled {
        fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
            Err(ErrorKind::WouldBlock.into())
        }
    }

    #[test]
    fn passes_notifications_on_and_returns_the_result() {
        let mut notes = Vec::new();
        let mut on_note = |method: &str, params: &Value| notes.push(format!("{method}:{}", params["text"]));
        let note = r#"{"jsonrpc":"2.0","method":"chat.delta","params":{"requestId":1,"text":"Hel"}}"#;
        assert!(parse_line(note, &mut on_note).unwrap().is_none());
        let result = parse_line(r#"{"jsonrpc":"2.0","id":1,"result":{"text":"Hello"}}"#, &mut on_note).unwrap();
        assert_eq!(result.unwrap()["text"], "Hello");
        assert_eq!(notes, vec![r#"chat.delta:"Hel""#]);
    }

    #[test]
    fn strips_control_characters() {
        assert_eq!(sanitize("a\u{1b}]52;c;eA==\u{7}b\n\tc\u{9b}"), "a]52;c;eA==b\n\tc");
    }

    #[test]
    fn a_cancel_before_connecting_still_stops() {
        let cancel = Cancel::default();
        cancel.cancel();
        let (a, _b) = UnixStream::pair().unwrap();
        assert!(cancel.attach(&a).is_err());
    }

    #[test]
    fn turns_errors_into_remote_errors() {
        let line = r#"{"jsonrpc":"2.0","id":1,"error":{"code":-32001,"message":"Blocked: local only"}}"#;
        match parse_line(line, &mut |_, _| {}) {
            Err(RpcError::Remote { code, message }) => {
                assert_eq!(code, -32001);
                assert_eq!(message, "Blocked: local only");
            }
            other => panic!("expected a remote error, got {other:?}"),
        }
        assert!(matches!(parse_line("not json", &mut |_, _| {}), Err(RpcError::Protocol(_))));
    }

    #[test]
    fn reads_lines_up_to_the_limit_and_skips_longer_ones() {
        let mut reader = Cursor::new(b"short\r\n0123456789\nthis one is too long\nafter\nlast".to_vec());
        assert_eq!(read_line(&mut reader, 10).unwrap(), Some(Line::Text("short".into())));
        assert_eq!(read_line(&mut reader, 10).unwrap(), Some(Line::Text("0123456789".into())));
        assert_eq!(read_line(&mut reader, 10).unwrap(), Some(Line::TooLong(b"this one is".to_vec())));
        let mut rest = Vec::new();
        skip_line(&mut reader, |piece| rest.extend_from_slice(piece)).unwrap();
        assert_eq!(rest, b" too long");
        assert_eq!(read_line(&mut reader, 10).unwrap(), Some(Line::Text("after".into())));
        assert_eq!(read_line(&mut reader, 10).unwrap(), Some(Line::Text("last".into())));
        assert_eq!(read_line(&mut reader, 10).unwrap(), None);
        // Skipping at the end of the stream is fine, and bad UTF-8 is an error, as with `lines()`.
        skip_line(&mut reader, |_| {}).unwrap();
        assert_eq!(read_line(&mut Cursor::new(b"\xff\n".to_vec()), 10).unwrap_err().kind(), ErrorKind::InvalidData);
    }

    #[test]
    fn a_reply_line_over_the_limit_fails_its_request() {
        let long = format!("{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"{}\"}}\n", "x".repeat(100));
        let error = read_reply(&mut Cursor::new(long), 64, Wait::same(wait::REPLY), || {}, &mut |_, _| {}).unwrap_err();
        assert!(matches!(error, RpcError::TooLong));
        assert_eq!(error.to_string(), "Mindora's reply is over 32 MB, too big to read.");
        let closed = read_reply(&mut Cursor::new(""), 64, Wait::same(wait::REPLY), || {}, &mut |_, _| {}).unwrap_err();
        assert!(matches!(closed, RpcError::Protocol(_)));
    }

    #[test]
    fn a_stalled_reply_times_out_with_a_clear_message() {
        let silent = read_reply(&mut BufReader::new(Stalled), MAX_LINE, Wait::same(wait::REPLY), || {}, &mut |_, _| {}).unwrap_err();
        assert!(matches!(silent, RpcError::Timeout { started: false, .. }));
        assert_eq!(silent.to_string(), "Mindora didn't answer in 30 s; is it busy or stuck?");
        // A streamed chat waits as long as a whole answer for its first line, then 2 min between lines.
        let chat = reply_timeout("chat", &json!({"stream": true}));
        let not_started = read_reply(&mut BufReader::new(Stalled), MAX_LINE, chat, || {}, &mut |_, _| {}).unwrap_err();
        assert_eq!(not_started.to_string(), "Mindora didn't answer in 10 min; is it busy or stuck?");
        let delta = "{\"jsonrpc\":\"2.0\",\"method\":\"chat.delta\",\"params\":{\"text\":\"Hi\"}}\n";
        let (mut deltas, mut switched) = (String::new(), 0);
        let mut stalled = BufReader::new(Cursor::new(format!("{delta}{delta}")).chain(Stalled));
        let error = read_reply(
            &mut stalled,
            MAX_LINE,
            chat,
            || switched += 1,
            &mut |_, params| deltas += params["text"].as_str().unwrap(),
        )
        .unwrap_err();
        assert_eq!((deltas.as_str(), switched), ("HiHi", 1), "the wait changes once, at the first line");
        assert_eq!(error.to_string(), "Mindora stopped answering for 2 min; is it busy or stuck?");
    }

    #[test]
    fn waits_longer_for_slow_requests() {
        assert_eq!(reply_timeout("status", &json!({})), Wait::same(Duration::from_secs(30)));
        assert_eq!(reply_timeout("models.list", &Value::Null), Wait::same(wait::REPLY));
        assert_eq!(reply_timeout("doctor", &json!({})), Wait::same(wait::DOCTOR));
        let streamed = reply_timeout("chat", &json!({"messages": [], "stream": true}));
        assert_eq!(streamed, Wait { first: Duration::from_secs(600), between: Duration::from_secs(120) });
        assert_eq!(reply_timeout("chat", &json!({"messages": []})), Wait::same(wait::ANSWER));
        let tool = |name: &str| reply_timeout("tools/call", &json!({"name": name, "arguments": {}})).first;
        assert_eq!(tool("list_meetings"), wait::REPLY);
        assert_eq!(tool("ask"), wait::ANSWER);
        assert_eq!(tool("rewrite_summary"), wait::SUMMARY);
        assert_eq!(tool("import_from_yogurt"), wait::IMPORT);
        assert!(wait::CONNECT < wait::REPLY && wait::REPLY < wait::STREAM_IDLE && wait::STREAM_IDLE < wait::ANSWER);
        assert_eq!((span(wait::REPLY), span(wait::DOCTOR), span(wait::ANSWER)), ("30 s".into(), "60 s".into(), "10 min".into()));
    }

    #[test]
    fn gives_up_on_an_app_that_never_answers() {
        let (folder, path) = socket_in("rpc-silent");
        let listener = UnixListener::bind(&path).unwrap();
        let (hang_up, hung_up) = mpsc::channel::<()>();
        let server = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut request = String::new();
            BufReader::new(&stream).read_line(&mut request).unwrap();
            // Say nothing, but keep the connection open until the test is done.
            let _ = hung_up.recv();
            request
        });
        let client = Client { path: path.clone() };
        let started = Instant::now();
        let result = client.request("status", json!({}), None, Wait::same(Duration::from_millis(200)), |_, _| {});
        assert!(matches!(result, Err(RpcError::Timeout { started: false, .. })), "{result:?}");
        assert!(started.elapsed() < Duration::from_secs(5));
        hang_up.send(()).unwrap();
        assert!(server.join().unwrap().contains(r#""method":"status""#));
        let _ = std::fs::remove_dir_all(&folder);
    }

    #[test]
    fn waits_less_once_a_streamed_reply_has_started() {
        let (folder, path) = socket_in("rpc-stall");
        let listener = UnixListener::bind(&path).unwrap();
        let (hang_up, hung_up) = mpsc::channel::<()>();
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = String::new();
            BufReader::new(stream.try_clone().unwrap()).read_line(&mut request).unwrap();
            writeln!(stream, r#"{{"jsonrpc":"2.0","method":"chat.delta","params":{{"text":"Hi"}}}}"#).unwrap();
            let _ = hung_up.recv();
        });
        let client = Client { path: path.clone() };
        let started = Instant::now();
        // The first wait alone would last 30 s; once the delta is in, 200 ms of nothing ends it.
        let wait = Wait { first: Duration::from_secs(30), between: Duration::from_millis(200) };
        let result = client.request("chat", json!({"stream": true}), None, wait, |_, _| {});
        assert!(matches!(result, Err(RpcError::Timeout { started: true, .. })), "{result:?}");
        assert!(started.elapsed() < Duration::from_secs(5));
        hang_up.send(()).unwrap();
        server.join().unwrap();
        let _ = std::fs::remove_dir_all(&folder);
    }

    #[test]
    fn talks_to_a_socket_and_explains_a_missing_app() {
        let (folder, path) = socket_in("rpc");
        let listener = UnixListener::bind(&path).unwrap();
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = String::new();
            BufReader::new(stream.try_clone().unwrap()).read_line(&mut request).unwrap();
            assert!(request.contains(r#""method":"chat""#));
            writeln!(stream, r#"{{"jsonrpc":"2.0","method":"chat.delta","params":{{"text":"Hi"}}}}"#).unwrap();
            writeln!(stream, r#"{{"jsonrpc":"2.0","id":1,"result":{{"text":"Hi"}}}}"#).unwrap();
        });
        let client = Client { path: path.clone() };
        let mut deltas = String::new();
        let result = client
            .call_streaming("chat", json!({}), None, |_, params| deltas += params["text"].as_str().unwrap())
            .unwrap();
        server.join().unwrap();
        assert_eq!((deltas.as_str(), result["text"].as_str()), ("Hi", Some("Hi")));

        std::fs::remove_file(&path).unwrap();
        assert!(matches!(client.call("status", json!({})), Err(RpcError::NotRunning(_))));
        let _ = std::fs::remove_dir_all(&folder);
    }
}
