//! `mindora agent "…"` and `mindora undo` (M4.1): runs a task with the app's agent, showing each
//! tool call as it happens and asking for approvals here; `undo` reverses the last run's changes.

use crate::rpc::{self, Client, RpcError};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};

/// Runs `task` (with `agent`, or the conductor); the agent's answer is returned for printing, and
/// true when it finished.
pub fn run(client: &Client, task: &str, model: Option<String>, agent: Option<String>) -> Result<(String, bool), RpcError> {
    let mut params = json!({"task": task});
    if let Some(model) = model {
        params["model"] = json!(model);
    }
    if let Some(agent) = agent {
        params["agent"] = json!(agent);
    }
    let answerer = client.clone();
    let result = client.call_streaming("agent.run", params, None, |method, event| {
        if method != "agent.event" {
            return;
        }
        if let Some(line) = describe(event) {
            eprintln!("{line}");
        }
        if event["kind"].as_str() == Some("approval") {
            let id = event["id"].as_str().unwrap_or_default();
            let answer = if event["type"].as_str() == Some("question") {
                ask("Your answer: ").map(|text| json!({"id": id, "text": text}))
            } else {
                ask("Allow? [y] once, [s] for this session, [n] no: ").map(|text| json!({"id": id, "answer": answer_for(&text)}))
            };
            // No terminal to ask on: deny, rather than wait out the app's time limit.
            let answer = answer.unwrap_or_else(|| json!({"id": id, "answer": "deny"}));
            if let Err(error) = answerer.call("agent.approve", answer) {
                eprintln!("The answer couldn't be sent: {error}");
            }
        }
    })?;
    let ok = result["ok"].as_bool().unwrap_or(false);
    Ok((rpc::sanitize(result["text"].as_str().unwrap_or_default()), ok))
}

/// Reverses the last run's changes.
pub fn undo(client: &Client) -> Result<(String, bool), RpcError> {
    let result = client.call("agent.undo", json!({}))?;
    let undone: Vec<String> = result["undone"].as_array().map(|items| items.iter().filter_map(|item| item.as_str()).map(rpc::sanitize).collect()).unwrap_or_default();
    if undone.is_empty() {
        return Ok(("Nothing to undo.".into(), true));
    }
    let failed = undone.iter().any(|line| line.starts_with("couldn't"));
    Ok((undone.iter().map(|line| format!("Undid: {line}")).collect::<Vec<_>>().join("\n"), !failed))
}

/// One line for an event, or None for those shown otherwise (the final answer).
pub fn describe(event: &Value) -> Option<String> {
    let text = |key: &str| rpc::sanitize(event[key].as_str().unwrap_or_default());
    match event["kind"].as_str()? {
        "text" => Some(text("text")),
        "toolCall" => Some(format!("→ {} {} ({})", text("tool"), shorten(&text("arguments"), 200), text("risk"))),
        "approval" if event["type"].as_str() == Some("question") => Some(format!("? {}", text("question"))),
        "approval" => Some(format!("! {} ({}) needs your OK: {}\n  {}", text("tool"), text("risk"), text("reason"), text("arguments"))),
        "toolResult" => {
            let mark = match event["outcome"].as_str() {
                Some("ran") => "✓",
                Some("denied") => "⊘",
                _ => "✗",
            };
            Some(format!("  {mark} {}: {}", text("tool"), shorten(&text("preview").replace('\n', " "), 160)))
        }
        "failed" => Some(text("message")),
        _ => None,
    }
}

/// The approval for what you typed: y (or yes) once, s for the session, anything else no. "Always"
/// is only a click in the app: a script can't make a permanent grant.
pub fn answer_for(input: &str) -> &'static str {
    match input.trim().to_lowercase().as_str() {
        "y" | "yes" | "once" => "once",
        "s" | "session" => "session",
        _ => "deny",
    }
}

fn shorten(text: &str, limit: usize) -> String {
    if text.chars().count() <= limit { text.to_string() } else { format!("{}…", text.chars().take(limit).collect::<String>()) }
}

/// Asks on the terminal itself (stdin may be the task), or None when there's none.
fn ask(prompt: &str) -> Option<String> {
    let tty = std::fs::OpenOptions::new().read(true).write(true).open("/dev/tty").ok()?;
    let mut out = tty.try_clone().ok()?;
    let _ = write!(out, "{prompt}");
    let _ = out.flush();
    let mut line = String::new();
    BufReader::new(tty).read_line(&mut line).ok()?;
    Some(line.trim_end_matches(['\n', '\r']).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn answers() {
        assert_eq!(answer_for("y"), "once");
        assert_eq!(answer_for(" YES\n"), "once");
        assert_eq!(answer_for("s"), "session");
        assert_eq!(answer_for("a"), "deny", "always isn't the terminal's to give");
        assert_eq!(answer_for(""), "deny");
        assert_eq!(answer_for("nope"), "deny");
    }

    #[test]
    fn events() {
        let call = json!({"kind": "toolCall", "tool": "vault_search", "arguments": "{\"query\":\"budget\"}", "risk": "read"});
        assert_eq!(describe(&call).unwrap(), "→ vault_search {\"query\":\"budget\"} (read)");
        let result = json!({"kind": "toolResult", "tool": "daily_note_append", "outcome": "denied", "preview": "you said no"});
        assert_eq!(describe(&result).unwrap(), "  ⊘ daily_note_append: you said no");
        let approval = json!({"kind": "approval", "type": "toolCall", "tool": "daily_note_append", "risk": "write", "reason": "the first time", "arguments": "{\"text\":\"x\"}"});
        assert_eq!(describe(&approval).unwrap(), "! daily_note_append (write) needs your OK: the first time\n  {\"text\":\"x\"}");
        let question = json!({"kind": "approval", "type": "question", "question": "Which project?"});
        assert_eq!(describe(&question).unwrap(), "? Which project?");
        assert!(describe(&json!({"kind": "done", "text": "Done."})).is_none());
    }

    #[test]
    fn escapes_are_removed() {
        let call = json!({"kind": "text", "text": "hi\u{1b}[2J there"});
        assert_eq!(describe(&call).unwrap(), "hi[2J there");
    }
}

/// `mindora agents`: the agents there are (M4.5).
pub fn agents(client: &Client) -> Result<(String, bool), RpcError> {
    let list = client.call("agent.list", json!({}))?;
    let mut text = format_agents(&list);
    // The MCP servers whose tools the agent may use (M4.6a), when any are set up.
    if let Ok(servers) = client.call("agent.servers", json!({})) {
        if let Some(map) = servers.as_object().filter(|map| !map.is_empty()) {
            let mut names: Vec<_> = map.keys().cloned().collect();
            names.sort();
            text.push_str("\n\nMCP servers:");
            for name in names {
                text.push_str(&format!("\n{:<16} {}", rpc::sanitize(&name), rpc::sanitize(map[&name].as_str().unwrap_or_default())));
            }
        }
    }
    Ok((text, true))
}

pub fn format_agents(list: &Value) -> String {
    list.as_array()
        .cloned()
        .unwrap_or_default()
        .iter()
        .map(|agent| {
            let tools = agent["tools"].as_i64().map(|n| format!("{n} tools")).unwrap_or_else(|| "all tools".into());
            let local = if agent["localOnly"].as_bool() == Some(true) { ", local only" } else { "" };
            format!("{:<16} {} ({tools}{local})", rpc::sanitize(agent["name"].as_str().unwrap_or_default()), rpc::sanitize(agent["description"].as_str().unwrap_or_default()))
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// `mindora skills [link]`: the skills (M4.6c), or share them as `~/.agents/skills`.
pub fn skills(client: &Client, link: bool) -> Result<(String, bool), RpcError> {
    if link {
        let result = client.call("skills.link", json!({}))?;
        let path = rpc::sanitize(result["path"].as_str().unwrap_or("~/.agents/skills"));
        let text = match result["result"].as_str() {
            Some("linked") => format!("Shared: {path} now points at your vault's Mindora/Skills."),
            Some("already linked") => "Already shared as ~/.agents/skills.".into(),
            _ => format!("{path} is already there and isn't Mindora's: left as it is."),
        };
        return Ok((text, true));
    }
    let list = client.call("skills.list", json!({}))?;
    let skills = list.as_array().cloned().unwrap_or_default();
    if skills.is_empty() {
        return Ok(("No skills yet: add a folder with a SKILL.md to your vault's Mindora/Skills.".into(), true));
    }
    Ok((skills.iter().map(|skill| format!("{:<20} {}", rpc::sanitize(skill["name"].as_str().unwrap_or_default()), rpc::sanitize(skill["description"].as_str().unwrap_or_default()))).collect::<Vec<_>>().join("\n"), true))
}

/// `mindora voice <question>`: the voice assistant's answer (M5.1), spoken by the app unless
/// quiet, with how long it took (M5.3).
pub fn voice(client: &Client, question: &str, quiet: bool) -> Result<(String, bool), RpcError> {
    let result = client.call("assistant.ask", json!({"text": question, "speak": !quiet}))?;
    Ok((format_voice(&result), result["ok"].as_bool() == Some(true)))
}

pub fn format_voice(result: &Value) -> String {
    let answer = rpc::sanitize(result["answer"].as_str().unwrap_or("(no answer)"));
    let timing = &result["timing"];
    let Some(answer_ms) = timing["answerMs"].as_i64() else { return answer };
    let path = if timing["fastPath"].as_bool() == Some(true) { "fast path" } else { "agent" };
    let audio = timing["firstAudioMs"].as_i64().map(|ms| format!(", first audio {ms} ms")).unwrap_or_default();
    format!("{answer}\n({path}: answer {answer_ms} ms{audio})")
}

/// `mindora gateway`: the model gateway's address and token (M4.6c).
pub fn gateway(client: &Client) -> Result<(String, bool), RpcError> {
    let status = client.call("gateway.status", json!({}))?;
    if status["enabled"].as_bool() != Some(true) {
        return Ok(("The model gateway is off: turn it on in Mindora's Settings (Permissions → AI apps → Model gateway for other agents).".into(), true));
    }
    let url = rpc::sanitize(status["url"].as_str().unwrap_or_default());
    if let Some(problem) = status["problem"].as_str() {
        return Ok((format!("The model gateway is on but not listening: {}", rpc::sanitize(problem)), false));
    }
    Ok((match status["token"].as_str() {
        Some(token) => format!("base URL: {url}\napi key:  {}\nOpenAI-compatible: give these to Hermes, OpenCode or T3 Code.", rpc::sanitize(token)),
        None => format!("base URL: {url}\n(the api key shows here while the terminal agent is allowed)"),
    }, true))
}

/// `mindora schedules [run <name>]`: the schedules and when they run (M4.7), or run one now.
pub fn schedules(client: &Client, run: Option<String>) -> Result<(String, bool), RpcError> {
    if let Some(name) = run {
        let result = client.call("schedules.run", json!({"name": name}))?;
        return Ok((rpc::sanitize(result["answer"].as_str().unwrap_or("(no answer)")), true));
    }
    let list = client.call("schedules.list", json!({}))?;
    Ok((format_schedules(&list), true))
}

pub fn format_schedules(list: &Value) -> String {
    let items = list.as_array().cloned().unwrap_or_default();
    if items.is_empty() {
        return "No schedules yet: add a note with `type: schedule` to your vault's Mindora/Schedules.".into();
    }
    items
        .iter()
        .map(|item| {
            let off = if item["enabled"].as_bool() == Some(false) { " (off)" } else { "" };
            let last = item["outcome"].as_str().map(|outcome| format!("; last: {}", rpc::sanitize(outcome))).unwrap_or_default();
            format!("{:<24} {}{off}{last}", rpc::sanitize(item["name"].as_str().unwrap_or_default()), rpc::sanitize(item["when"].as_str().unwrap_or_default()))
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// `mindora search <query>`: the knowledge index's best matches, with citations (M4.3).
pub fn search(client: &Client, query: &str) -> Result<(String, bool), RpcError> {
    let result = client.call("knowledge.search", json!({"query": query, "limit": 8}))?;
    Ok((format_hits(&result), true))
}

pub fn format_hits(result: &Value) -> String {
    let hits = result.as_array().cloned().unwrap_or_default();
    if hits.is_empty() {
        return "Nothing matches.".into();
    }
    hits.iter()
        .enumerate()
        .map(|(index, hit)| {
            let text = rpc::sanitize(hit["text"].as_str().unwrap_or_default()).replace('\n', " ");
            format!("[{}] {}\n    {}", index + 1, rpc::sanitize(hit["citation"].as_str().unwrap_or_default()), shorten(&text, 300))
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// `mindora index [scan]`: what the index holds, or start a scan.
pub fn index(client: &Client, scan: bool) -> Result<(String, bool), RpcError> {
    if scan {
        client.call("knowledge.reindex", json!({}))?;
        return Ok(("Scanning: new and changed notes, meetings and documents are being indexed.".into(), true));
    }
    let status = client.call("knowledge.status", json!({}))?;
    Ok((format_status(&status), status["problem"].is_null()))
}

pub fn format_status(status: &Value) -> String {
    let counts = &status["counts"];
    let number = |key: &str| counts[key].as_i64().unwrap_or(0);
    let mut lines = vec![
        format!("{} notes, {} meetings, {} documents: {} chunks", number("notes"), number("meetings"), number("documents"), number("chunks")),
        match status["model"].as_str() {
            Some(model) => format!("meaning search: {} ({} of {} chunks embedded)", rpc::sanitize(model), number("embedded"), number("chunks")),
            None => "meaning search: off (no local embedding model; words only)".into(),
        },
    ];
    if status["enabled"].as_bool() == Some(false) {
        lines.insert(0, "The index is turned off.".into());
    }
    if status["scanning"].as_bool() == Some(true) {
        lines.push("scanning now".into());
    }
    if let Some(problem) = status["problem"].as_str() {
        lines.push(format!("problem: {}", rpc::sanitize(problem)));
    }
    lines.join("\n")
}

#[cfg(test)]
mod knowledge_tests {
    use super::*;

    #[test]
    fn schedules_list() {
        let list = json!([{"name": "Daily brief", "when": "weekdays at 08:30", "enabled": true, "outcome": "done"}, {"name": "Digest", "when": "every friday at 16:00", "enabled": false}]);
        assert_eq!(format_schedules(&list), "Daily brief              weekdays at 08:30; last: done\nDigest                   every friday at 16:00 (off)");
        assert!(format_schedules(&json!([])).starts_with("No schedules yet"));
    }

    #[test]
    fn agents_list() {
        let list = json!([{"name": "conductor", "description": "The main agent.", "tools": null, "localOnly": false}, {"name": "researcher", "description": "Finds things.", "tools": 10, "localOnly": true}]);
        assert_eq!(format_agents(&list), "conductor        The main agent. (all tools)\nresearcher       Finds things. (10 tools, local only)");
    }

    #[test]
    fn hits_and_status() {
        let hits = json!([{"citation": "Budget review, 2026-12-15 at 12:03", "kind": "meeting", "text": "[12:03] Priya: The budget\nis approved."}]);
        assert_eq!(format_hits(&hits), "[1] Budget review, 2026-12-15 at 12:03\n    [12:03] Priya: The budget is approved.");
        assert_eq!(format_hits(&json!([])), "Nothing matches.");
        let status = json!({"enabled": true, "counts": {"notes": 3, "meetings": 2, "documents": 1, "chunks": 40, "embedded": 40}, "model": "ollama/nomic-embed-text:latest", "scanning": false, "problem": null});
        assert_eq!(format_status(&status), "3 notes, 2 meetings, 1 documents: 40 chunks\nmeaning search: ollama/nomic-embed-text:latest (40 of 40 chunks embedded)");
    }

    #[test]
    fn voice_answers_show_their_timing() {
        let spoken = json!({"ok": true, "answer": "It's noon.", "timing": {"answerMs": 12, "firstAudioMs": 15, "fastPath": true}});
        assert_eq!(format_voice(&spoken), "It's noon.\n(fast path: answer 12 ms, first audio 15 ms)");
        let quiet = json!({"ok": true, "answer": "Three meetings.", "timing": {"answerMs": 2400, "fastPath": false}});
        assert_eq!(format_voice(&quiet), "Three meetings.\n(agent: answer 2400 ms)");
        assert_eq!(format_voice(&json!({"ok": false, "answer": "It was stopped."})), "It was stopped.");
    }
}
