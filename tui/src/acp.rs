//! `mindora acp`: Mindora as an ACP agent (M4.6b) for Zed, JetBrains or T3 Code: add it as a
//! custom agent whose command is `mindora acp`. Like `mindora mcp`, it relays stdio to the app's
//! socket, renaming ACP's `initialize` and `authenticate` (which MCP's own would otherwise take)
//! to `acp/initialize` and `acp/authenticate`. The terminal agent must be allowed in Mindora's
//! Settings (Permissions → AI apps → Let the terminal run the agent).

use crate::mcp;
use crate::rpc;
use serde_json::Value;
use std::io::BufReader;
use std::process::ExitCode;

pub fn run() -> ExitCode {
    let stream = match mcp::connect_or_launch(&rpc::socket_path()) {
        Ok(stream) => stream,
        Err(message) => {
            eprintln!("mindora acp: {message}");
            return ExitCode::FAILURE;
        }
    };
    match mcp::relay_mapped(stream, BufReader::new(std::io::stdin()), std::io::stdout(), rename) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("mindora acp: {error}");
            ExitCode::FAILURE
        }
    }
}

/// A request named `initialize` or `authenticate` becomes `acp/…`; every other line is left as is.
pub fn rename(line: String) -> String {
    let Ok(mut message) = serde_json::from_str::<Value>(&line) else { return line };
    let Some(method) = message.get("method").and_then(Value::as_str) else { return line };
    if method != "initialize" && method != "authenticate" {
        return line;
    }
    message["method"] = Value::String(format!("acp/{method}"));
    message.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renames_only_the_two() {
        assert_eq!(rename(r#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":1}}"#.into()), r#"{"id":0,"jsonrpc":"2.0","method":"acp/initialize","params":{"protocolVersion":1}}"#);
        assert!(rename(r#"{"jsonrpc":"2.0","id":1,"method":"authenticate","params":{}}"#.into()).contains("acp/authenticate"));
        let prompt = r#"{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{}}"#.to_string();
        assert_eq!(rename(prompt.clone()), prompt);
        let reply = r#"{"jsonrpc":"2.0","id":"mindora-1","result":{"outcome":{"outcome":"cancelled"}}}"#.to_string();
        assert_eq!(rename(reply.clone()), reply);
        assert_eq!(rename("not json".into()), "not json");
    }
}
