//! `mindora meeting …`: each subcommand is one MCP `tools/call` on the app's socket (M1.7).

use crate::rpc::{self, Client, RpcError};
use serde_json::{json, Map, Value};

/// Turns `meeting` arguments (after the word `meeting`) into the tool's name and arguments.
pub fn parse(args: &[String]) -> Result<(&'static str, Value), String> {
    let (sub, rest) = args.split_first().ok_or("meeting needs a subcommand: list, show, transcript, search, ask, rewrite or import")?;
    let words = |what: &str| -> Result<String, String> {
        let text = rest.join(" ");
        if text.trim().is_empty() { Err(format!("meeting {sub} needs {what}")) } else { Ok(text.trim().to_string()) }
    };
    let id = || rest.first().cloned().ok_or(format!("meeting {sub} needs a meeting id (or `last`)"));
    Ok(match sub.as_str() {
        "list" => {
            let mut arguments = Map::new();
            let mut iter = rest.iter();
            while let Some(flag) = iter.next() {
                let value = iter.next().ok_or(format!("{flag} needs a value"))?;
                match flag.as_str() {
                    "--query" => arguments.insert("query".into(), json!(value)),
                    "--person" => arguments.insert("person".into(), json!(value)),
                    "--limit" => arguments.insert("limit".into(), json!(value.parse::<u32>().map_err(|_| "--limit needs a number")?)),
                    other => return Err(format!("unknown option {other} for meeting list")),
                };
            }
            ("list_meetings", Value::Object(arguments))
        }
        "show" => ("get_meeting", json!({"id": id()?})),
        "transcript" => ("get_transcript", json!({"id": id()?})),
        "search" => ("search", json!({"query": words("words to search for")?})),
        "ask" => ("ask", json!({"question": words("a question")?})),
        "rewrite" => {
            let mut arguments = json!({"id": id()?});
            let instruction = rest[1..].join(" ");
            if !instruction.trim().is_empty() {
                arguments["instruction"] = json!(instruction.trim());
            }
            ("rewrite_summary", arguments)
        }
        "import" => match rest.first().map(String::as_str) {
            Some("yogurt") => {
                let dry_run = rest[1..].iter().any(|arg| arg == "--dry-run");
                if let Some(other) = rest[1..].iter().find(|arg| *arg != "--dry-run") {
                    return Err(format!("unknown option {other} for meeting import yogurt"));
                }
                ("import_from_yogurt", json!({"dry_run": dry_run}))
            }
            _ => return Err("meeting import supports one source: `mindora meeting import yogurt [--dry-run]`".into()),
        },
        other => return Err(format!("unknown meeting subcommand {other}")),
    })
}

/// Runs the subcommand: the tool's text (rendered for list and search), or the raw result with `--json`.
pub fn run(client: &Client, tool: &str, arguments: Value, json_out: bool) -> Result<(String, bool), RpcError> {
    let result = client.call("tools/call", json!({"name": tool, "arguments": arguments}))?;
    let is_error = result["isError"].as_bool().unwrap_or(false);
    if json_out {
        return Ok((serde_json::to_string_pretty(&result).unwrap_or_default(), !is_error));
    }
    let text = rpc::sanitize(&tool_text(&result));
    if is_error {
        return Err(RpcError::Remote { code: 0, message: text });
    }
    Ok((render(tool, &text).unwrap_or(text), true))
}

/// The text parts of a `tools/call` result, joined.
pub fn tool_text(result: &Value) -> String {
    let parts = result["content"].as_array().map(Vec::as_slice).unwrap_or_default();
    parts.iter().filter_map(|part| part["text"].as_str()).collect::<Vec<_>>().join("\n")
}

/// A short human view of `list_meetings` and `search` replies; `None` keeps the text as it is.
pub fn render(tool: &str, text: &str) -> Option<String> {
    if tool != "list_meetings" && tool != "search" {
        return None;
    }
    let value: Value = serde_json::from_str(text).ok()?;
    let items = match &value {
        Value::Array(items) => items,
        Value::Object(object) => object.values().find_map(Value::as_array)?,
        _ => return None,
    };
    if items.is_empty() {
        return Some(if tool == "search" { "No matches.".into() } else { "No meetings.".into() });
    }
    let date = |item: &Value| item["start"].as_str().unwrap_or("").chars().take(16).collect::<String>().replace('T', " ");
    let lines: Vec<String> = items
        .iter()
        .map(|item| {
            let title = item["title"].as_str().unwrap_or("(untitled)");
            if tool == "search" {
                let snippet = item["snippet"].as_str().unwrap_or("").split_whitespace().collect::<Vec<_>>().join(" ");
                format!("{title}  ({})\n  {snippet}", date(item))
            } else {
                format!("{}  {title}  {}", date(item), item["id"].as_str().map(str::to_string).unwrap_or_else(|| item["id"].to_string()))
            }
        })
        .collect();
    Some(lines.join("\n"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(line: &str) -> Vec<String> {
        line.split_whitespace().map(String::from).collect()
    }

    #[test]
    fn parses_each_subcommand() {
        assert_eq!(parse(&args("list")).unwrap(), ("list_meetings", json!({})));
        assert_eq!(
            parse(&args("list --query budget --person Asha --limit 5")).unwrap(),
            ("list_meetings", json!({"query": "budget", "person": "Asha", "limit": 5}))
        );
        assert_eq!(parse(&args("show last")).unwrap(), ("get_meeting", json!({"id": "last"})));
        assert_eq!(parse(&args("transcript abc")).unwrap(), ("get_transcript", json!({"id": "abc"})));
        assert_eq!(parse(&args("search q3 budget")).unwrap(), ("search", json!({"query": "q3 budget"})));
        assert_eq!(parse(&args("ask what did we decide?")).unwrap(), ("ask", json!({"question": "what did we decide?"})));
        assert_eq!(parse(&args("rewrite last")).unwrap(), ("rewrite_summary", json!({"id": "last"})));
        assert_eq!(
            parse(&args("rewrite x make it shorter")).unwrap(),
            ("rewrite_summary", json!({"id": "x", "instruction": "make it shorter"}))
        );
        assert_eq!(parse(&args("import yogurt")).unwrap(), ("import_from_yogurt", json!({"dry_run": false})));
        assert_eq!(parse(&args("import yogurt --dry-run")).unwrap(), ("import_from_yogurt", json!({"dry_run": true})));
    }

    #[test]
    fn refuses_bad_arguments() {
        for line in ["", "show", "search", "ask", "list --limit many", "list --query", "list --folder x", "import granola", "import yogurt --now", "nope"] {
            assert!(parse(&args(line)).is_err(), "{line:?} should be refused");
        }
    }

    #[test]
    fn renders_lists_and_falls_back() {
        let list = r#"[{"id":"m1","title":"Platform sync","start":"2026-12-15T12:04:00Z"}]"#;
        assert_eq!(render("list_meetings", list).unwrap(), "2026-12-15 12:04  Platform sync  m1");
        let hits = r#"{"results":[{"title":"Budget","start":"2026-12-01T09:00:00Z","snippet":"the **budget**\nis"}]}"#;
        assert_eq!(render("search", hits).unwrap(), "Budget  (2026-12-01 09:00)\n  the **budget** is");
        assert_eq!(render("list_meetings", "not json"), None);
        assert_eq!(render("get_meeting", list), None);
        let result = json!({"content": [{"type": "text", "text": "a"}, {"type": "text", "text": "b"}], "isError": false});
        assert_eq!(tool_text(&result), "a\nb");
    }
}
