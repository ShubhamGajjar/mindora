//! The app's reports as plain text, for `mindora status` and friends and for the chat.

use serde_json::Value;

fn text<'a>(value: &'a Value, key: &str) -> &'a str {
    value.get(key).and_then(Value::as_str).unwrap_or("")
}

pub fn status(status: &Value) -> String {
    let recording = status.get("recording").and_then(Value::as_str).map_or("no".to_string(), |id| format!("yes ({id})"));
    [
        format!("Mindora {}", text(status, "version")),
        format!("engine     {}", text(status, "engine")),
        format!("speech     {}", text(status, "speech")),
        format!("recording  {recording}"),
        format!("vault      {}", status.get("vault").and_then(Value::as_str).unwrap_or("none chosen")),
        format!("models     {}", text(status, "modelServer")),
        format!(
            "jobs       {} queued, {} failed",
            status["queuedJobs"].as_i64().unwrap_or(0),
            status["failedJobs"].as_i64().unwrap_or(0)
        ),
    ]
    .join("\n")
}

/// The checks, and whether they all passed.
pub fn doctor(report: &Value) -> (String, bool) {
    let mut lines: Vec<String> = report["checks"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|check| {
            let mark = if check["ok"].as_bool() == Some(true) { "✓" } else { "✗" };
            format!("{mark} {:<15} {}", text(check, "name"), text(check, "detail"))
        })
        .collect();
    let ok = report["ok"].as_bool().unwrap_or(false);
    lines.push(if ok { "All good." } else { "Something needs attention." }.into());
    (lines.join("\n"), ok)
}

/// Every model the mode allows from a reachable backend, as "provider/model".
pub fn model_choices(list: &Value) -> Vec<String> {
    list["providers"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|provider| provider["allowed"].as_bool() == Some(true) && provider["reachable"].as_bool() == Some(true))
        .flat_map(|provider| {
            let id = text(provider, "id").to_string();
            provider["models"].as_array().into_iter().flatten().filter_map(Value::as_str).map(move |model| format!("{id}/{model}")).collect::<Vec<_>>()
        })
        .collect()
}

pub fn models(list: &Value, pinned: Option<&str>) -> String {
    let mut lines = vec![format!("Routing mode: {}", mode_name(text(list, "mode")))];
    for provider in list["providers"].as_array().into_iter().flatten() {
        let state = if provider["allowed"].as_bool() != Some(true) {
            "blocked by the routing mode".to_string()
        } else if provider["reachable"].as_bool() == Some(true) {
            format!("{} models", provider["models"].as_array().map_or(0, Vec::len))
        } else {
            "not running".to_string()
        };
        lines.push(format!("{} ({}): {state}", text(provider, "name"), text(provider, "kind")));
        if provider["reachable"].as_bool() == Some(true) {
            for model in provider["models"].as_array().into_iter().flatten().filter_map(Value::as_str) {
                let choice = format!("{}/{model}", text(provider, "id"));
                let mark = if pinned == Some(choice.as_str()) { "●" } else { " " };
                lines.push(format!("  {mark} {choice}"));
            }
        }
    }
    lines.join("\n")
}

pub fn usage(totals: &Value) -> String {
    let rows = totals.as_array().cloned().unwrap_or_default();
    if rows.is_empty() {
        return "No model calls in this period.".into();
    }
    rows.iter()
        .map(|row| {
            let failed = row["failures"].as_i64().unwrap_or(0);
            format!(
                "{}/{}: {} calls{}, {} in / {} out tokens",
                text(row, "provider"),
                text(row, "model"),
                row["calls"].as_i64().unwrap_or(0),
                if failed > 0 { format!(" ({failed} failed)") } else { String::new() },
                row["inputTokens"].as_i64().unwrap_or(0),
                row["outputTokens"].as_i64().unwrap_or(0)
            )
        })
        .collect::<Vec<_>>()
        .join("\n")
}

pub fn mode_name(mode: &str) -> &str {
    match mode {
        "localOnly" => "Local only",
        "auto" => "Auto",
        "manual" => "Manual",
        other => other,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn lists_only_models_the_mode_allows() {
        let list = json!({"mode": "localOnly", "providers": [
            {"id": "ollama", "name": "Ollama", "kind": "local", "allowed": true, "reachable": true, "models": ["gemma4:26b"]},
            {"id": "lmStudio", "name": "LM Studio", "kind": "local", "allowed": true, "reachable": false, "models": []},
            {"id": "anthropic", "name": "Anthropic", "kind": "cloud", "allowed": false, "reachable": false, "models": []}
        ]});
        assert_eq!(model_choices(&list), vec!["ollama/gemma4:26b"]);
        let shown = models(&list, Some("ollama/gemma4:26b"));
        assert!(shown.contains("Routing mode: Local only"));
        assert!(shown.contains("● ollama/gemma4:26b"));
        assert!(shown.contains("Anthropic (cloud): blocked by the routing mode"));
    }

    #[test]
    fn formats_doctor_and_usage() {
        let (text, ok) = doctor(&json!({"ok": false, "checks": [{"name": "vault", "ok": false, "detail": "missing"}]}));
        assert!(!ok && text.starts_with("✗ vault") && text.ends_with("Something needs attention."));
        assert_eq!(usage(&json!([])), "No model calls in this period.");
        let row = json!([{"provider": "ollama", "model": "m", "calls": 2, "failures": 1, "inputTokens": 5, "outputTokens": 3}]);
        assert_eq!(usage(&row), "ollama/m: 2 calls (1 failed), 5 in / 3 out tokens");
    }
}
