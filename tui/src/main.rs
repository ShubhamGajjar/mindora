//! `mindora`: the terminal face of the Mindora app (PLAN.md §3, M0.5). With no arguments
//! it opens a chat; with a subcommand it does one thing and exits.

mod acp;
mod agent;
mod app;
mod commands;
mod markdown;
mod mcp;
mod meeting;
mod report;
mod rpc;

use rpc::{Client, RpcError};
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::process::ExitCode;

const USAGE: &str = "\
mindora                      chat with Mindora (streaming, Markdown, slash commands)
mindora chat <prompt|->      ask once; the reply streams to stdout (`-` reads stdin)
                             --model provider/model
mindora status               what the app is doing
mindora doctor               check everything; exits 1 when something needs attention
mindora models               backends and models, and the routing mode
mindora usage [days]         model calls and tokens (30 days by default)
mindora agent <task|->        run a task with Mindora's agent; asks here before changes
                             --model provider/model, --as <agent> (or start with @agent)
mindora agents               the agents (yours in Mindora/Agents, and the built-in ones)
mindora undo                 undo the last agent run's changes
mindora search <words>       your notes, meetings and documents, with citations
mindora skills [link]        your skills, or share them as ~/.agents/skills
mindora gateway              the model gateway's base URL and api key, for other agents
mindora schedules [run <name>]   your schedules and when they run, or run one now
mindora voice <question>     ask the voice assistant; it answers aloud (--quiet: text only)
mindora index [scan]         what the knowledge index holds, or scan now
mindora meeting list [--query Q] [--person P] [--limit N]
mindora meeting show <id>    a meeting's details and summary (`last` for the newest)
mindora meeting transcript <id>
mindora meeting search <words>
mindora meeting ask <question>   an answer from your meetings, with sources
mindora meeting rewrite <id> [instruction]
mindora meeting import yogurt [--dry-run]
mindora acp                  Mindora as an ACP agent over stdio, for Zed, JetBrains or T3 Code
mindora mcp                  MCP server over stdio, for Claude Code:
                             claude mcp add --transport stdio mindora -- ~/.local/bin/mindora mcp
Add --json to status, doctor, models, usage or meeting for the raw result.
The app must be running (`mcp` opens it); set MINDORA_SOCKET to use another socket.";

fn main() -> ExitCode {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let json = take_flag(&mut args, "--json");
    let model = take_option(&mut args, "--model");
    let agent_name = take_option(&mut args, "--as");
    let client = Client::new();
    let result = match args.first().map(String::as_str) {
        None => return app::run(client),
        Some("--help" | "-h" | "help") => {
            println!("{USAGE}");
            return ExitCode::SUCCESS;
        }
        Some("--version" | "-V") => {
            println!("mindora {}", env!("CARGO_PKG_VERSION"));
            return ExitCode::SUCCESS;
        }
        Some("mcp") => return mcp::run(),
        Some("acp") => return acp::run(),
        Some("meeting") => match meeting::parse(&args[1..]) {
            Ok((tool, arguments)) => meeting::run(&client, tool, arguments, json),
            Err(message) => {
                eprintln!("{message}.\n\n{USAGE}");
                return ExitCode::from(2);
            }
        },
        Some("chat") => chat(&client, &args[1..], model),
        Some("agent") => match prompt(&args[1..]) {
            Ok(task) => agent::run(&client, &task, model, agent_name),
            Err(error) => Err(error),
        },
        Some("undo") => agent::undo(&client),
        Some("agents") => agent::agents(&client),
        Some("skills") => agent::skills(&client, args.get(1).map(String::as_str) == Some("link")),
        Some("gateway") => agent::gateway(&client),
        Some("voice") => {
            let quiet = args.iter().any(|arg| arg == "--quiet");
            let question = args[1..].iter().filter(|arg| *arg != "--quiet").cloned().collect::<Vec<_>>().join(" ");
            if question.trim().is_empty() {
                eprintln!("voice needs a question.\n\n{USAGE}");
                return ExitCode::from(2);
            }
            agent::voice(&client, question.trim(), quiet)
        }
        Some("schedules") => match (args.get(1).map(String::as_str), args.get(2..)) {
            (Some("run"), Some(rest)) if !rest.is_empty() => agent::schedules(&client, Some(rest.join(" "))),
            _ => agent::schedules(&client, None),
        },
        Some("search") => {
            let query = args[1..].join(" ");
            if query.trim().is_empty() {
                eprintln!("search needs words.\n\n{USAGE}");
                return ExitCode::from(2);
            }
            agent::search(&client, query.trim())
        }
        Some("index") => agent::index(&client, args.get(1).map(String::as_str) == Some("scan")),
        Some("status") => client.call("status", json!({})).map(|value| (output(&value, json, report::status(&value)), true)),
        Some("doctor") => client.call("doctor", json!({})).map(|value| {
            let (text, ok) = report::doctor(&value);
            (output(&value, json, text), ok)
        }),
        Some("models") => client.call("models.list", json!({})).map(|value| (output(&value, json, report::models(&value, None)), true)),
        Some("usage") => {
            let days = args.get(1).and_then(|days| days.parse::<i64>().ok()).unwrap_or(30);
            client.call("usage", json!({"days": days})).map(|value| (output(&value, json, report::usage(&value)), true))
        }
        Some(other) => {
            eprintln!("Unknown command {other}.\n\n{USAGE}");
            return ExitCode::from(2);
        }
    };
    match result {
        Ok((text, ok)) => {
            if !text.is_empty() {
                println!("{text}");
            }
            if ok { ExitCode::SUCCESS } else { ExitCode::FAILURE }
        }
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}

fn output(value: &Value, json: bool, text: String) -> String {
    if json { serde_json::to_string_pretty(value).unwrap_or_default() } else { text }
}

/// The words given, or stdin with `-` (or none).
fn prompt(words: &[String]) -> Result<String, RpcError> {
    let mut prompt = words.join(" ");
    if prompt.trim() == "-" || prompt.trim().is_empty() {
        prompt.clear();
        std::io::stdin().read_to_string(&mut prompt)?;
    }
    if prompt.trim().is_empty() {
        return Err(RpcError::Protocol("nothing to ask: give a prompt, or pipe one in with `-`".into()));
    }
    Ok(prompt.trim().to_string())
}

/// One question; the reply streams to stdout as it's written.
fn chat(client: &Client, words: &[String], model: Option<String>) -> Result<(String, bool), RpcError> {
    let prompt = prompt(words)?;
    let mut params = json!({"messages": [{"role": "user", "content": prompt}], "stream": true});
    if let Some(model) = model {
        params["model"] = json!(model);
    }
    let mut stdout = std::io::stdout();
    let mut wrote = false;
    let result = client.call_streaming("chat", params, None, |method, params| {
        if method == "chat.delta" {
            let _ = write!(stdout, "{}", rpc::sanitize(params["text"].as_str().unwrap_or("")));
            let _ = stdout.flush();
            wrote = true;
        }
    });
    // End the reply's line even when it broke off (a timeout, say), so the error gets its own.
    if result.is_ok() || wrote {
        println!();
    }
    result?;
    Ok((String::new(), true))
}

fn take_flag(args: &mut Vec<String>, flag: &str) -> bool {
    let before = args.len();
    args.retain(|arg| arg != flag);
    args.len() != before
}

fn take_option(args: &mut Vec<String>, name: &str) -> Option<String> {
    let index = args.iter().position(|arg| arg == name)?;
    args.remove(index);
    (index < args.len()).then(|| args.remove(index))
}
