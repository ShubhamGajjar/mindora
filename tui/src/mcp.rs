//! `mindora mcp`: a stdio MCP server for Claude Code and other clients. It relays each line
//! from stdin to the app's socket (which answers MCP methods) and each reply line to stdout.
//! stdout is the MCP channel, so everything else goes to stderr.

use crate::rpc::{self, Line};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, ErrorKind, Write};
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::{Command, ExitCode, Stdio};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

const BUNDLE_ID: &str = "dev.shubhamgajjar.Mindora";
const LAUNCH_WAIT: Duration = Duration::from_secs(15);

pub fn run() -> ExitCode {
    let path = rpc::socket_path();
    let stream = match connect_or_launch(&path) {
        Ok(stream) => stream,
        Err(message) => {
            eprintln!("mindora mcp: {message}");
            return ExitCode::FAILURE;
        }
    };
    match relay(stream, BufReader::new(std::io::stdin()), std::io::stdout()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("mindora mcp: {error}");
            ExitCode::FAILURE
        }
    }
}

/// Connects; when nothing is listening, opens the app and keeps trying for up to 15 s. Only
/// connecting has a timeout: once connected, the relay waits for its client as long as it takes.
pub fn connect_or_launch(path: &Path) -> Result<UnixStream, String> {
    let not_running = |error: &std::io::Error| matches!(error.kind(), ErrorKind::NotFound | ErrorKind::ConnectionRefused);
    match rpc::connect(path, rpc::wait::CONNECT) {
        Ok(stream) => return Ok(stream),
        Err(error) if !not_running(&error) => return Err(format!("can't connect to {}: {error}", path.display())),
        Err(_) => {}
    }
    eprintln!("mindora mcp: Mindora isn't running; opening it…");
    let opened = Command::new("open")
        .args(["-b", BUNDLE_ID])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .status();
    if !matches!(opened, Ok(status) if status.success()) {
        return Err(format!("Mindora isn't running and `open -b {BUNDLE_ID}` failed. Is the app installed?"));
    }
    let started = Instant::now();
    while started.elapsed() < LAUNCH_WAIT {
        std::thread::sleep(Duration::from_millis(250));
        match rpc::connect(path, rpc::wait::CONNECT) {
            Ok(stream) => return Ok(stream),
            Err(error) if !not_running(&error) => return Err(format!("can't connect to {}: {error}", path.display())),
            Err(_) => {}
        }
    }
    Err(format!("opened Mindora but nothing answered at {} within 15 s.", path.display()))
}

/// Copies `input` lines to the socket (on its own thread) and socket lines to `output`,
/// flushing each. When `input` ends the write half closes and the remaining replies drain;
/// returns when the socket closes. Nothing here times out: an idle client is normal.
pub fn relay(stream: UnixStream, input: impl BufRead + Send + 'static, output: impl Write + Send + 'static) -> std::io::Result<()> {
    relay_lines(stream, input, output, rpc::MAX_LINE, |line| line)
}

/// `relay`, with each line from `input` passed through `map` first (`mindora acp` renames two methods).
pub fn relay_mapped(
    stream: UnixStream, input: impl BufRead + Send + 'static, output: impl Write + Send + 'static, map: fn(String) -> String,
) -> std::io::Result<()> {
    relay_lines(stream, input, output, rpc::MAX_LINE, map)
}

/// `relay`, with lines of at most `limit` bytes either way. A longer line is dropped; if it's a
/// request (or the reply to one), the client gets a JSON-RPC error with its id instead, so it isn't
/// left waiting, and a notification gets nothing. Other requests carry on.
fn relay_lines(
    stream: UnixStream, mut input: impl BufRead + Send + 'static, output: impl Write + Send + 'static, limit: usize, map: fn(String) -> String,
) -> std::io::Result<()> {
    let output = Arc::new(Mutex::new(output));
    let mut writer = WriteHalf(stream.try_clone()?);
    let answers = Arc::clone(&output);
    std::thread::spawn(move || {
        loop {
            match rpc::read_line(&mut input, limit) {
                Ok(Some(Line::Text(line))) => {
                    if line.trim().is_empty() {
                        continue;
                    }
                    if writer.0.write_all(format!("{}\n", map(line)).as_bytes()).is_err() {
                        break;
                    }
                }
                Ok(Some(Line::TooLong(start))) => {
                    let mut finder = IdFinder::default();
                    finder.feed(&start);
                    if rpc::skip_line(&mut input, |piece| finder.feed(piece)).is_err() {
                        break;
                    }
                    eprintln!("mindora mcp: dropped a request over {}", rpc::size(limit));
                    // A request gets an error with its id, so the client can match it; a
                    // notification gets nothing, as JSON-RPC asks.
                    if let Some(id) = finder.id() {
                        let message = format!("Request too large: mindora mcp relays lines of up to {}.", rpc::size(limit));
                        if write_line(&answers, &error_reply(id, -32600, &message)).is_err() {
                            break;
                        }
                    }
                }
                Ok(None) | Err(_) => break,
            }
        }
    });
    let mut reader = BufReader::new(stream);
    while let Some(line) = rpc::read_line(&mut reader, limit)? {
        match line {
            Line::Text(line) if line.trim().is_empty() => {}
            Line::Text(line) => write_line(&output, &line)?,
            Line::TooLong(start) => {
                let mut finder = IdFinder::default();
                finder.feed(&start);
                rpc::skip_line(&mut reader, |piece| finder.feed(piece))?;
                eprintln!("mindora mcp: dropped a reply over {} from Mindora", rpc::size(limit));
                if let Some(id) = finder.id() {
                    let message = format!("Mindora's reply is over {}, more than mindora mcp relays.", rpc::size(limit));
                    write_line(&output, &error_reply(id, -32603, &message))?;
                }
            }
        }
    }
    Ok(())
}

/// The socket's write half, closed however the copying thread ends (input done, a failed write,
/// even a panic), so the app sees the end of the requests and the replies can drain.
struct WriteHalf(UnixStream);

impl Drop for WriteHalf {
    fn drop(&mut self) {
        let _ = self.0.shutdown(Shutdown::Write);
    }
}

/// Writes one line and flushes, holding the lock so lines from the two threads never mix.
fn write_line(output: &Mutex<impl Write>, line: &str) -> std::io::Result<()> {
    let mut output = output.lock().unwrap_or_else(PoisonError::into_inner);
    writeln!(output, "{line}")?;
    output.flush()
}

fn error_reply(id: Value, code: i64, message: &str) -> String {
    json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}}).to_string()
}

/// Finds the top-level `"id"` of a JSON-RPC message fed to it in pieces, wherever it is in the
/// line: TypeScript's MCP SDK writes it after `params`. It keeps only a key being read and the id
/// itself, since the line can be far too long to hold, and skips nested values without searching them.
#[derive(Default)]
struct IdFinder {
    /// Open objects and arrays; the message object itself is depth 1.
    depth: usize,
    in_string: bool,
    escaped: bool,
    /// At depth 1, whether the next string is a key.
    key_next: bool,
    reading_key: bool,
    /// The last key at depth 1, as written (its first bytes only).
    key: Vec<u8>,
    /// The id's text while its value goes by.
    id: Option<Vec<u8>>,
    /// Once settled: the id, or None for a message without one (a notification).
    found: Option<Option<Value>>,
}

impl IdFinder {
    /// Enough of a key to tell "id", even written as `id`.
    const KEY_BYTES: usize = 12;
    /// An id longer than this is given up on.
    const ID_BYTES: usize = 1024;

    fn feed(&mut self, bytes: &[u8]) {
        for &byte in bytes {
            if self.found.is_some() {
                return;
            }
            self.step(byte);
        }
    }

    /// The message's id, when it has one at its top level.
    fn id(self) -> Option<Value> {
        self.found.flatten()
    }

    fn step(&mut self, byte: u8) {
        if self.in_string {
            if self.escaped {
                self.escaped = false;
            } else if byte == b'\\' {
                self.escaped = true;
            } else if byte == b'"' {
                self.in_string = false;
            }
            if self.reading_key {
                if !self.in_string {
                    self.reading_key = false;
                } else if self.key.len() <= Self::KEY_BYTES {
                    self.key.push(byte);
                }
            } else {
                self.keep(byte);
            }
            return;
        }
        match byte {
            b' ' | b'\t' | b'\n' | b'\r' => self.keep(byte),
            b'{' if self.depth == 0 => {
                self.depth = 1;
                self.key_next = true;
            }
            // Not an object, so not a message with an id.
            _ if self.depth == 0 => self.found = Some(None),
            b'"' => {
                self.in_string = true;
                if self.depth == 1 && self.key_next {
                    self.reading_key = true;
                    self.key.clear();
                } else {
                    self.keep(byte);
                }
            }
            b':' if self.depth == 1 => {
                self.key_next = false;
                if Self::is_id(&self.key) {
                    self.id = Some(Vec::new());
                }
            }
            b',' if self.depth == 1 => {
                self.key_next = true;
                self.settle();
            }
            b'}' if self.depth == 1 => {
                self.settle();
                self.found.get_or_insert(None);
            }
            b'{' | b'[' => {
                self.depth += 1;
                self.keep(byte);
            }
            b'}' | b']' => {
                self.depth -= 1;
                self.keep(byte);
            }
            _ => self.keep(byte),
        }
    }

    /// Keeps a byte of the id's value, while one is going by.
    fn keep(&mut self, byte: u8) {
        if let Some(id) = &mut self.id {
            if id.len() < Self::ID_BYTES {
                id.push(byte);
            } else {
                self.id = None;
                self.found = Some(None);
            }
        }
    }

    /// The id's value has ended (at a `,` or the message's `}`).
    fn settle(&mut self) {
        if let Some(text) = self.id.take() {
            self.found = Some(serde_json::from_slice(text.trim_ascii()).ok());
        }
    }

    fn is_id(key: &[u8]) -> bool {
        key == b"id"
            || (key.len() <= Self::KEY_BYTES
                && key.contains(&b'\\')
                && serde_json::from_slice::<String>(&[b"\"", key, b"\""].concat()).is_ok_and(|key| key == "id"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    use std::os::unix::net::UnixListener;

    /// An output both relay threads can write to, read back once the relay is done.
    #[derive(Clone, Default)]
    struct Shared(Arc<Mutex<Vec<u8>>>);

    impl Write for Shared {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().write(bytes)
        }

        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    impl Shared {
        fn text(&self) -> String {
            String::from_utf8(self.0.lock().unwrap().clone()).unwrap()
        }
    }

    fn socket_in(name: &str) -> (std::path::PathBuf, std::path::PathBuf) {
        let folder = std::env::temp_dir().join(format!("mindora-{name}-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let path = folder.join("test.sock");
        let _ = std::fs::remove_file(&path);
        (folder, path)
    }

    /// The test server's side: every line until the relay closes its write half. macOS sometimes
    /// doesn't wake a read that's already waiting on a new Unix-socket connection when the other end
    /// shuts its write half (the EOF is there and the next read returns it), so each read gives up
    /// after 50 ms and looks again. A relay that never closes its write half fails the test.
    fn lines_until_eof(stream: &UnixStream) -> Vec<String> {
        stream.set_read_timeout(Some(Duration::from_millis(50))).unwrap();
        let deadline = Instant::now() + Duration::from_secs(10);
        let mut reader = BufReader::new(stream);
        let (mut lines, mut line) = (Vec::new(), String::new());
        loop {
            match reader.read_line(&mut line) {
                Ok(0) => return lines,
                // A read cut off by the timeout keeps what it had, so `line` carries on from there.
                Ok(_) => lines.push(std::mem::take(&mut line).trim_end_matches('\n').to_string()),
                Err(error) if matches!(error.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {
                    assert!(Instant::now() < deadline, "the relay never closed its write half");
                }
                Err(error) => panic!("{error}"),
            }
        }
    }

    #[test]
    fn relays_requests_and_drains_replies_after_stdin_closes() {
        let (folder, path) = socket_in("mcp");
        let listener = UnixListener::bind(&path).unwrap();
        // An echo-ish server: answers each request with its id, only after stdin has closed,
        // so the relay must keep reading after shutting the write half.
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let requests = lines_until_eof(&stream);
            for request in &requests {
                let value: serde_json::Value = serde_json::from_str(request).unwrap();
                if let Some(id) = value.get("id") {
                    writeln!(stream, r#"{{"jsonrpc":"2.0","id":{id},"result":{{"method":{}}}}}"#, value["method"]).unwrap();
                }
            }
            requests.len()
        });
        let input = concat!(
            r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#, "\n",
            r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, "\n\n",
            r#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#, "\n",
        );
        let output = Shared::default();
        relay(UnixStream::connect(&path).unwrap(), Cursor::new(input), output.clone()).unwrap();
        assert_eq!(server.join().unwrap(), 3);
        assert_eq!(
            output.text(),
            concat!(
                r#"{"jsonrpc":"2.0","id":1,"result":{"method":"initialize"}}"#, "\n",
                r#"{"jsonrpc":"2.0","id":2,"result":{"method":"tools/list"}}"#, "\n",
            )
        );
        let _ = std::fs::remove_dir_all(&folder);
    }

    #[test]
    fn fails_only_the_request_whose_line_is_too_long() {
        let (folder, path) = socket_in("mcp-long");
        let listener = UnixListener::bind(&path).unwrap();
        // Replies after stdin closes; `huge` gets a result longer than the limit, with its id
        // first, as the app's sorted keys put it.
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let requests: Vec<Value> = lines_until_eof(&stream).iter().map(|line| serde_json::from_str(line).unwrap()).collect();
            for request in &requests {
                let result = if request["method"] == "huge" { json!("x".repeat(500)) } else { json!({"method": request["method"]}) };
                writeln!(stream, "{}", json!({"id": request["id"], "jsonrpc": "2.0", "result": result})).unwrap();
            }
            requests.iter().map(|request| request["method"].as_str().unwrap().to_string()).collect::<Vec<_>>()
        });
        // As TypeScript's MCP SDK writes them, `{...request, jsonrpc, id}`: the id after the long params.
        let params = json!({"name": "ask", "arguments": {"id": 99, "text": "y".repeat(500)}});
        let too_long = format!(r#"{{"method":"tools/call","params":{params},"jsonrpc":"2.0","id":2}}"#);
        let too_long_notification = format!(r#"{{"method":"notifications/message","params":{params},"jsonrpc":"2.0"}}"#);
        let input = format!(
            "{}\n{too_long}\n{too_long_notification}\n{}\n",
            json!({"jsonrpc": "2.0", "id": 1, "method": "huge"}),
            json!({"jsonrpc": "2.0", "id": 3, "method": "ping"})
        );
        let output = Shared::default();
        relay_lines(UnixStream::connect(&path).unwrap(), Cursor::new(input), output.clone(), 200, |line| line).unwrap();
        // Neither long line reached the app. The long reply and the long request were answered
        // with errors carrying their ids; the long notification got no answer.
        assert_eq!(server.join().unwrap(), vec!["huge", "ping"]);
        let mut replies: Vec<Value> = output.text().lines().map(|line| serde_json::from_str(line).unwrap()).collect();
        replies.sort_by_key(|reply| reply["id"].as_i64());
        assert_eq!(replies.len(), 3, "{replies:?}");
        assert_eq!((&replies[0]["id"], &replies[0]["error"]["code"]), (&json!(1), &json!(-32603)));
        assert_eq!((&replies[1]["id"], &replies[1]["error"]["code"]), (&json!(2), &json!(-32600)));
        assert_eq!(replies[2], json!({"id": 3, "jsonrpc": "2.0", "result": {"method": "ping"}}));
        let _ = std::fs::remove_dir_all(&folder);
    }

    #[test]
    fn finds_the_top_level_id_wherever_it_is() {
        // Fed whole, a byte at a time and in threes: pieces can split anything.
        let id = |text: &str| {
            let found: Vec<Option<Value>> = [text.len().max(1), 1, 3]
                .iter()
                .map(|&size| {
                    let mut finder = IdFinder::default();
                    text.as_bytes().chunks(size).for_each(|piece| finder.feed(piece));
                    finder.id()
                })
                .collect();
            assert!(found.windows(2).all(|pair| pair[0] == pair[1]), "{text}: {found:?}");
            found[0].clone()
        };
        let long = "z".repeat(5_000);
        assert_eq!(id(&format!(r#"{{"method":"tools/call","params":{{"arguments":{{"id":99,"text":"{long}"}}}},"jsonrpc":"2.0","id":7}}"#)), Some(json!(7)));
        assert_eq!(id(r#"{"id":5,"jsonrpc":"2.0","result":{"text":"abc"}}"#), Some(json!(5)));
        assert_eq!(id(r#" { "jsonrpc" : "2.0", "id" : "a\"b}", "method":"tools/call"}"#), Some(json!("a\"b}")));
        assert_eq!(id(r#"{"error":{"code":-1,"message":"x, \"y\" [z]"},"id":7,"jsonrpc":"2.0"}"#), Some(json!(7)));
        assert_eq!(id(r#"{"id":8,"method":"x"}"#), Some(json!(8)));
        assert_eq!(id(r#"{"id":null,"jsonrpc":"2.0"}"#), Some(Value::Null));
        // A notification, nested ids, a line cut short and things that aren't messages have none.
        assert_eq!(id(r#"{"jsonrpc":"2.0","method":"notifications/progress","params":{"id":3,"list":[{"id":4}]}}"#), None);
        assert_eq!(id(r#"{"method":"x","params":{"text":"cut off"#), None);
        assert_eq!(id(r#"{"id":12"#), None);
        assert_eq!(id(r#"[{"id":1}]"#), None);
        assert_eq!(id("not json"), None);
    }
}
