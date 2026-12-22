//! Slash commands typed in the chat.

#[derive(Debug, PartialEq)]
pub enum Command {
    /// `/model` lists; `/model auto` unpins; `/model provider/model` pins.
    Model(Option<String>),
    /// `/mode` shows; `/mode local|auto|manual` sets the app's routing mode.
    Mode(Option<String>),
    Image(String),
    New,
    Save,
    Status,
    Doctor,
    Help,
    Quit,
    Unknown(String),
}

/// The command in `input`, or None when it's a message (it doesn't start with `/`).
pub fn parse(input: &str) -> Option<Command> {
    let input = input.trim();
    let rest = input.strip_prefix('/')?;
    let (name, argument) = match rest.split_once(char::is_whitespace) {
        Some((name, argument)) => (name, Some(argument.trim().to_string()).filter(|argument| !argument.is_empty())),
        None => (rest, None),
    };
    Some(match name.to_lowercase().as_str() {
        "model" | "m" => Command::Model(argument),
        "mode" => Command::Mode(argument.map(|mode| routing_mode(&mode).unwrap_or(mode))),
        "image" | "img" => match argument {
            Some(path) => Command::Image(path),
            None => Command::Unknown("/image needs a file: /image ~/Desktop/screenshot.png".into()),
        },
        "new" | "clear" => Command::New,
        "save" => Command::Save,
        "status" => Command::Status,
        "doctor" => Command::Doctor,
        "help" | "?" => Command::Help,
        "quit" | "exit" | "q" => Command::Quit,
        _ => Command::Unknown(format!("Unknown command /{name}. Type /help for the list.")),
    })
}

/// The app's name for a routing mode, from what you'd type.
pub fn routing_mode(text: &str) -> Option<String> {
    match text.to_lowercase().replace(['-', '_', ' '], "").as_str() {
        "local" | "localonly" => Some("localOnly".into()),
        "auto" | "automatic" => Some("auto".into()),
        "manual" => Some("manual".into()),
        _ => None,
    }
}

pub const HELP: &str = "\
/model                 list models; /model provider/model pins one for this chat; /model auto unpins
/mode [local|auto|manual]  show or set the routing mode (the same switch as Settings)
/image <path>          show an image
/new                   start a new chat
/save                  where this chat is saved
/status  /doctor       the app's reports
/quit                  quit (also Ctrl-C, or Ctrl-D on an empty line)
Keys: Enter sends (queued while a reply is written) · Alt-Enter new line · Esc stops a reply and returns queued messages · PgUp/PgDn or the wheel scroll (Shift-drag selects text) · ↑/↓ earlier messages";

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_commands_and_leaves_messages_alone() {
        assert_eq!(parse("hello"), None);
        assert_eq!(parse("/model"), Some(Command::Model(None)));
        assert_eq!(parse("/model  ollama/gemma4:26b "), Some(Command::Model(Some("ollama/gemma4:26b".into()))));
        assert_eq!(parse("/mode local"), Some(Command::Mode(Some("localOnly".into()))));
        assert_eq!(parse("/mode Local-Only"), Some(Command::Mode(Some("localOnly".into()))));
        assert_eq!(parse("/mode"), Some(Command::Mode(None)));
        assert_eq!(parse("/image ~/a b.png"), Some(Command::Image("~/a b.png".into())));
        assert!(matches!(parse("/image"), Some(Command::Unknown(_))));
        assert_eq!(parse("/Q"), Some(Command::Quit));
        assert!(matches!(parse("/frobnicate"), Some(Command::Unknown(message)) if message.contains("/frobnicate")));
    }
}
