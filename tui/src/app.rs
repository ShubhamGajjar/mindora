//! The chat: a scrollable conversation, an input line and a status bar. Replies stream in
//! from the app; requests run on worker threads, and terminal input and image decoding on
//! threads of their own, all reporting back through one channel. The loop sleeps on that
//! channel and draws only when something changed.

use crate::commands::{self, Command};
use crate::markdown::{self, Block};
use crate::report;
use crate::rpc::{Cancel, Client};
use ratatui::backend::CrosstermBackend;
use ratatui::crossterm::cursor::Show;
use ratatui::crossterm::event::{
    self, DisableBracketedPaste, EnableBracketedPaste, Event, KeyCode, KeyEvent, KeyEventKind, KeyModifiers, MouseEventKind,
};
use ratatui::crossterm::execute;
use ratatui::crossterm::terminal::{disable_raw_mode, enable_raw_mode, EnterAlternateScreen, LeaveAlternateScreen};
use ratatui::layout::{Constraint, Layout, Position, Rect, Size};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::Paragraph;
use ratatui::{DefaultTerminal, Frame, Terminal};
use ratatui_image::picker::Picker;
use ratatui_image::protocol::Protocol;
use ratatui_image::{Image, Resize};
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::io::{self, Read};
use std::panic::AssertUnwindSafe;
use std::path::Path;
use std::process::ExitCode;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::time::{Duration, Instant};
use unicode_width::UnicodeWidthChar;

#[derive(Clone, Copy, PartialEq)]
enum Role {
    You,
    Mindora,
    /// Command output and messages from the chat itself.
    Note,
}

struct Entry {
    /// Unique for the run, so a decoded image finds its entry even after others were removed.
    id: u64,
    role: Role,
    content: String,
    /// "provider/model", for Mindora's replies.
    model: Option<String>,
    markdown: bool,
    stopped: bool,
    /// Images by path, each decoded once, on the image thread.
    images: HashMap<String, Picture>,
    /// The rows last laid out, kept until something they show changes.
    cache: Option<Rendered>,
}

impl Entry {
    fn new(role: Role, content: impl Into<String>) -> Self {
        static NEXT_ID: AtomicU64 = AtomicU64::new(0);
        Entry {
            id: NEXT_ID.fetch_add(1, Ordering::Relaxed),
            role,
            content: content.into(),
            model: None,
            markdown: role == Role::Mindora,
            stopped: false,
            images: HashMap::new(),
            cache: None,
        }
    }

    /// The rows from the last layout.
    fn rows(&self) -> &[Row] {
        match &self.cache {
            Some(rendered) => &rendered.rows,
            None => &[],
        }
    }
}

/// An image in an entry.
enum Picture {
    /// On the image thread, asked for at this width; a placeholder row stands in for it.
    Loading(u16),
    Ready(Protocol),
    /// Remote, missing, not a regular file, over 20 MB, or not an image.
    Failed,
}

/// An entry's rows for one width, and what they were made from.
struct Rendered {
    width: u16,
    length: usize,
    /// Whether the rows show "…" for a reply that hasn't started.
    placeholder: bool,
    rows: Vec<Row>,
}

enum Row {
    Text(Line<'static>),
    /// One row of an image that's `height` rows tall, from its entry's `images`.
    Image { path: String, row: u16, height: u16 },
}

/// An image for the image thread: the entry it's in, its path, and the width to fit.
struct Decode {
    entry: u64,
    path: String,
    width: u16,
}

/// What the loop waits for. `Delta`, `Reply` and `Saved` carry the chat generation they belong
/// to; `/new` starts a new one, so a late result for the old chat is ignored.
enum Message {
    /// A key, paste, mouse event or resize, from the input thread.
    Input(Event),
    /// Reading the terminal failed: the chat ends with this error.
    InputFailed(io::Error),
    Delta(u64, String),
    Reply(u64, Result<Value, String>),
    Saved(u64, Result<(String, String), String>),
    /// An image back from the image thread: the entry's id, the path, the width it was asked for,
    /// and the image (None when it can't be shown).
    Image(u64, String, u16, Option<Protocol>),
    Note(String),
    Mode(String),
    Pinned(String),
}

/// What a message means for the screen.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Redraw {
    /// Nothing on screen changed.
    No,
    /// Something arrived (a delta, a reply, an image): draw within a frame.
    Soon,
    /// You did something (a key, a paste, the wheel, a resize): draw now.
    Now,
}

/// When to draw: never while nothing changes (an idle chat doesn't wake up at all), at once for
/// what you do, and at most once a frame for what arrives, so a fast stream of deltas costs about
/// 30 frames a second rather than one per delta.
struct Frames {
    pending: Redraw,
    last: Option<Instant>,
}

impl Frames {
    const FRAME: Duration = Duration::from_millis(33);

    fn new() -> Self {
        Frames { pending: Redraw::Now, last: None }
    }

    fn mark(&mut self, redraw: Redraw) {
        self.pending = self.pending.max(redraw);
    }

    /// How long to wait for messages before drawing: None for as long as it takes (there's
    /// nothing to draw), zero to draw now.
    fn wait(&self, now: Instant) -> Option<Duration> {
        match self.pending {
            Redraw::No => None,
            Redraw::Now => Some(Duration::ZERO),
            Redraw::Soon => Some(self.last.map_or(Duration::ZERO, |last| (last + Self::FRAME).saturating_duration_since(now))),
        }
    }

    fn drawn(&mut self, now: Instant) {
        self.pending = Redraw::No;
        self.last = Some(now);
    }
}

/// What a terminal event means for the screen: keys, pastes, the wheel and resizes change it;
/// key releases, clicks and focus changes don't.
fn redraw_for(event: &Event) -> Redraw {
    match event {
        Event::Key(key) if key.kind != KeyEventKind::Release => Redraw::Now,
        Event::Paste(_) | Event::Resize(..) => Redraw::Now,
        Event::Mouse(mouse) if matches!(mouse.kind, MouseEventKind::ScrollUp | MouseEventKind::ScrollDown) => Redraw::Now,
        _ => Redraw::No,
    }
}

struct App {
    client: Client,
    entries: Vec<Entry>,
    input: Vec<char>,
    cursor: usize,
    history: Vec<String>,
    history_index: Option<usize>,
    /// Rows scrolled up from the bottom; 0 follows new text.
    scroll: usize,
    /// The row at the top of a scrolled-up view (its entry's id and the row within that entry),
    /// and the scroll it was taken at: the view stays on that row while rows come and go around it.
    anchor: Option<(u64, usize)>,
    anchor_scroll: usize,
    view_height: usize,
    streaming: Option<Cancel>,
    stopping: bool,
    /// Messages sent while a reply was still being written, oldest first. Each goes when the
    /// reply before it ends well; a stop or a failure puts them back in the input instead.
    queued: VecDeque<String>,
    mode: String,
    pinned: Option<String>,
    chat_id: Option<String>,
    chat_path: Option<String>,
    generation: u64,
    saving: bool,
    save_again: bool,
    status_note: String,
    /// Where images go to be decoded.
    decoder: Sender<Decode>,
    tx: Sender<Message>,
    rx: Receiver<Message>,
    quit: bool,
}

pub fn run(client: Client) -> ExitCode {
    // Check the app is there before taking over the terminal; `status` is quick.
    let mode = match client.call("status", json!({})) {
        Ok(status) => status["routing"].as_str().unwrap_or("localOnly").to_string(),
        Err(error) => {
            eprintln!("{error}");
            return ExitCode::FAILURE;
        }
    };
    let (tx, rx) = channel();
    let mut terminal = match take_terminal(tx.clone()) {
        Ok(terminal) => terminal,
        Err(error) => {
            restore_terminal();
            eprintln!("Can't open the chat in this terminal: {error}");
            return ExitCode::FAILURE;
        }
    };
    // Ghostty speaks the kitty graphics protocol; elsewhere images fall back to half-blocks.
    // The query reads stdin itself, so it comes before the input thread starts reading.
    let picker = Picker::from_query_stdio().unwrap_or_else(|_| Picker::halfblocks());
    let decoder = spawn_decoder(picker, tx.clone());
    spawn_input(tx.clone());
    let mut app = App::new(client, mode, decoder, tx, rx);
    let result = app.event_loop(&mut terminal);
    app.finish_saving();
    restore_terminal();
    if let Some(path) = &app.chat_path {
        println!("Chat saved to {path}");
    }
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}

/// Whether the chat holds the terminal: raw mode, the alternate screen, paste and wheel reporting.
static TERMINAL_TAKEN: AtomicBool = AtomicBool::new(false);

/// Takes the terminal over. A panic on this thread gives it back first, mouse and paste reporting
/// included (ratatui's own hook leaves those on, so the shell prints garbage on the next scroll or
/// paste). A panic on another thread leaves the chat running and is reported in it as a note.
fn take_terminal(notes: Sender<Message>) -> io::Result<DefaultTerminal> {
    install_panic_hook(notes);
    TERMINAL_TAKEN.store(true, Ordering::SeqCst);
    enable_raw_mode()?;
    execute!(io::stdout(), EnterAlternateScreen, EnableBracketedPaste)?;
    mouse_wheel(true);
    Terminal::new(CrosstermBackend::new(io::stdout()))
}

/// Gives the terminal back: mouse and paste reporting off, the alternate screen left, raw mode
/// off and the cursor shown. Every step is tried even when one fails; a second call does nothing.
/// Quitting, an error and a panic all come through here.
fn restore_terminal() {
    if !TERMINAL_TAKEN.swap(false, Ordering::SeqCst) {
        return;
    }
    let mut out = io::stdout();
    mouse_wheel(false);
    let _ = execute!(out, DisableBracketedPaste);
    let _ = execute!(out, LeaveAlternateScreen);
    let _ = disable_raw_mode();
    let _ = execute!(out, Show);
}

/// Restores the terminal before the previous hook prints the panic. Panics on other threads
/// (a request, the image thread) don't end the chat, so they're shown in it instead of being
/// printed over the screen.
fn install_panic_hook(notes: Sender<Message>) {
    let chat = std::thread::current().id();
    let previous = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        if std::thread::current().id() != chat && TERMINAL_TAKEN.load(Ordering::SeqCst) {
            let _ = notes.send(Message::Note(format!("Something went wrong: {info}")));
            return;
        }
        restore_terminal();
        previous(info);
    }));
}

/// Turns mouse reporting on or off: clicks and the wheel only (modes 1000 and 1006), not motion.
/// Without it, terminals in the alternate screen turn the wheel into ↑/↓, which step through your
/// earlier messages instead of scrolling the chat. Shift-drag still selects text.
fn mouse_wheel(on: bool) {
    use std::io::Write;
    let flag = if on { 'h' } else { 'l' };
    let mut out = std::io::stdout();
    let _ = write!(out, "\x1b[?1000{flag}\x1b[?1006{flag}");
    let _ = out.flush();
}

/// Reads the terminal on its own thread, so the loop can sleep until a key or a reply comes.
fn spawn_input(tx: Sender<Message>) {
    std::thread::spawn(move || {
        loop {
            let message = match std::panic::catch_unwind(event::read) {
                Ok(Ok(event)) => Message::Input(event),
                Ok(Err(error)) => Message::InputFailed(error),
                Err(_) => Message::InputFailed(io::Error::other("reading the terminal failed")),
            };
            let failed = matches!(message, Message::InputFailed(_));
            if tx.send(message).is_err() || failed {
                return;
            }
        }
    });
}

/// Starts the image thread. Images are read and decoded there, one at a time, so a huge image or a
/// slow disk never holds up the chat (or Ctrl-C), and only one decode is in memory at once.
fn spawn_decoder(picker: Picker, tx: Sender<Message>) -> Sender<Decode> {
    let (jobs, queue) = channel::<Decode>();
    std::thread::spawn(move || {
        while let Ok(job) = queue.recv() {
            // Asks that piled up meanwhile (a resize asks again): only the newest for each image.
            for job in newest(std::iter::once(job).chain(queue.try_iter()).collect()) {
                let picture = std::panic::catch_unwind(AssertUnwindSafe(|| load_image(&picker, &job.path, job.width))).unwrap_or(None);
                if tx.send(Message::Image(job.entry, job.path, job.width, picture)).is_err() {
                    return;
                }
            }
        }
    });
    jobs
}

/// The newest ask for each image, in the order they came.
fn newest(jobs: Vec<Decode>) -> Vec<Decode> {
    let mut seen = std::collections::HashSet::new();
    let mut kept: Vec<Decode> = jobs.into_iter().rev().filter(|job| seen.insert((job.entry, job.path.clone()))).collect();
    kept.reverse();
    kept
}

/// The most of an image file the chat reads; a larger one isn't shown.
const MAX_IMAGE_BYTES: u64 = 20 * 1024 * 1024;

/// A local image, scaled to fit the width and at most 20 rows. None for remote or unreadable
/// images. Runs on the image thread.
fn load_image(picker: &Picker, path: &str, width: u16) -> Option<Protocol> {
    let bytes = read_image_file(Path::new(path)).ok()?;
    let mut reader = image::ImageReader::new(io::Cursor::new(bytes));
    if let Ok(format) = image::ImageFormat::from_path(path) {
        reader.set_format(format);
    }
    let image = reader.with_guessed_format().ok()?.decode().ok()?;
    picker.new_protocol(image, Size::new(width, 20), Resize::Fit(None)).ok()
}

/// An image file's bytes. Only a regular file at an absolute path, of at most 20 MB: a FIFO or a
/// device could block a read forever.
fn read_image_file(path: &Path) -> io::Result<Vec<u8>> {
    if !path.is_absolute() {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "not a local file"));
    }
    let check = |metadata: std::fs::Metadata| {
        if !metadata.is_file() {
            Err(io::Error::other("not a regular file"))
        } else if metadata.len() > MAX_IMAGE_BYTES {
            Err(io::Error::other("over 20 MB"))
        } else {
            Ok(())
        }
    };
    check(std::fs::metadata(path)?)?;
    let file = std::fs::File::open(path)?;
    // What was opened, in case the path changed in between.
    check(file.metadata()?)?;
    let mut bytes = Vec::new();
    file.take(MAX_IMAGE_BYTES + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > MAX_IMAGE_BYTES {
        return Err(io::Error::other("over 20 MB"));
    }
    Ok(bytes)
}

impl App {
    /// Rows one wheel notch scrolls.
    const WHEEL_ROWS: usize = 3;

    fn new(client: Client, mode: String, decoder: Sender<Decode>, tx: Sender<Message>, rx: Receiver<Message>) -> Self {
        App {
            client,
            entries: Vec::new(),
            input: Vec::new(),
            cursor: 0,
            history: Vec::new(),
            history_index: None,
            scroll: 0,
            anchor: None,
            anchor_scroll: 0,
            view_height: 0,
            streaming: None,
            stopping: false,
            queued: VecDeque::new(),
            mode,
            pinned: None,
            chat_id: None,
            chat_path: None,
            generation: 0,
            saving: false,
            save_again: false,
            status_note: String::new(),
            decoder,
            tx,
            rx,
            quit: false,
        }
    }

    fn event_loop(&mut self, terminal: &mut DefaultTerminal) -> io::Result<()> {
        let mut frames = Frames::new();
        while !self.quit {
            let wait = frames.wait(Instant::now());
            if wait == Some(Duration::ZERO) {
                terminal.draw(|frame| self.draw(frame))?;
                frames.drawn(Instant::now());
                continue;
            }
            // Sleep until a message comes, or until a frame that's waiting is due.
            let message = match wait {
                None => self.rx.recv().ok(),
                Some(wait) => match self.rx.recv_timeout(wait) {
                    Ok(message) => Some(message),
                    Err(RecvTimeoutError::Timeout) => continue,
                    Err(RecvTimeoutError::Disconnected) => None,
                },
            };
            let Some(message) = message else { break };
            frames.mark(self.receive(message)?);
            // Whatever else has arrived goes into the same frame.
            while let Ok(message) = self.rx.try_recv() {
                frames.mark(self.receive(message)?);
            }
        }
        Ok(())
    }

    // MARK: - Input

    fn input_event(&mut self, event: Event) {
        match event {
            Event::Key(key) if key.kind != KeyEventKind::Release => self.key(key),
            Event::Paste(text) => self.insert(&text),
            Event::Mouse(mouse) => match mouse.kind {
                MouseEventKind::ScrollUp => self.scroll += Self::WHEEL_ROWS,
                MouseEventKind::ScrollDown => self.scroll = self.scroll.saturating_sub(Self::WHEEL_ROWS),
                _ => {}
            },
            _ => {}
        }
    }

    fn key(&mut self, key: KeyEvent) {
        let control = key.modifiers.contains(KeyModifiers::CONTROL);
        match key.code {
            KeyCode::Char('c') if control => {
                if self.streaming.is_some() { self.stop() } else { self.quit = true }
            }
            KeyCode::Char('d') if control && self.input.is_empty() => self.quit = true,
            KeyCode::Esc => self.stop(),
            KeyCode::Enter if key.modifiers.intersects(KeyModifiers::ALT | KeyModifiers::SHIFT) => self.insert("\n"),
            KeyCode::Enter => self.submit(),
            KeyCode::Backspace if self.cursor > 0 => {
                self.cursor -= 1;
                self.input.remove(self.cursor);
            }
            KeyCode::Delete if self.cursor < self.input.len() => {
                self.input.remove(self.cursor);
            }
            KeyCode::Left => self.cursor = self.cursor.saturating_sub(1),
            KeyCode::Right => self.cursor = (self.cursor + 1).min(self.input.len()),
            KeyCode::Home => self.cursor = 0,
            KeyCode::End => self.cursor = self.input.len(),
            KeyCode::Char('a') if control => self.cursor = 0,
            KeyCode::Char('e') if control => self.cursor = self.input.len(),
            KeyCode::Char('u') if control => {
                self.input.drain(..self.cursor);
                self.cursor = 0;
            }
            KeyCode::Char('w') if control => {
                let mut start = self.cursor;
                while start > 0 && self.input[start - 1].is_whitespace() { start -= 1 }
                while start > 0 && !self.input[start - 1].is_whitespace() { start -= 1 }
                self.input.drain(start..self.cursor);
                self.cursor = start;
            }
            KeyCode::Up if key.modifiers.contains(KeyModifiers::SHIFT) => self.scroll += 1,
            KeyCode::Down if key.modifiers.contains(KeyModifiers::SHIFT) => self.scroll = self.scroll.saturating_sub(1),
            KeyCode::PageUp => self.scroll += self.view_height.saturating_sub(2).max(1),
            KeyCode::PageDown => self.scroll = self.scroll.saturating_sub(self.view_height.saturating_sub(2).max(1)),
            KeyCode::Up => self.recall(-1),
            KeyCode::Down => self.recall(1),
            KeyCode::Char(character) if !control => self.insert(&character.to_string()),
            _ => {}
        }
    }

    fn insert(&mut self, text: &str) {
        for character in text.replace("\r\n", "\n").chars() {
            self.input.insert(self.cursor, character);
            self.cursor += 1;
        }
    }

    /// Steps through what you've sent before.
    fn recall(&mut self, step: isize) {
        if self.history.is_empty() {
            return;
        }
        let next = match self.history_index {
            None if step < 0 => Some(self.history.len() - 1),
            None => return,
            Some(index) => {
                let moved = index as isize + step;
                if moved < 0 { Some(0) } else if moved as usize >= self.history.len() { None } else { Some(moved as usize) }
            }
        };
        self.history_index = next;
        self.input = next.map(|index| self.history[index].chars().collect()).unwrap_or_default();
        self.cursor = self.input.len();
    }

    fn submit(&mut self) {
        let text: String = self.input.iter().collect::<String>().trim().to_string();
        if text.is_empty() {
            return;
        }
        if let Some(command) = commands::parse(&text) {
            self.clear_input(&text);
            self.command(command);
            return;
        }
        self.clear_input(&text);
        if self.streaming.is_some() {
            self.queued.push_back(text);
            self.scroll = 0;
            return;
        }
        self.send(text);
    }

    /// Sends the oldest queued message, if there is one and nothing is being written.
    fn send_queued(&mut self) {
        if self.streaming.is_none()
            && let Some(text) = self.queued.pop_front()
        {
            self.send(text);
        }
    }

    /// Puts every queued message back in the input, oldest first and before whatever is typed
    /// there, one per line, so nothing goes that you didn't see go.
    fn unqueue(&mut self) {
        if self.queued.is_empty() {
            return;
        }
        let mut parts: Vec<String> = self.queued.drain(..).collect();
        let typed: String = self.input.iter().collect();
        if !typed.trim().is_empty() {
            parts.push(typed);
        }
        self.input = parts.join("\n").chars().collect();
        self.cursor = self.input.len();
        self.history_index = None;
        self.status_note = "Your queued message is back in the box; Enter sends it.".into();
    }

    fn clear_input(&mut self, sent: &str) {
        if self.history.last().map(String::as_str) != Some(sent) {
            self.history.push(sent.to_string());
        }
        self.history_index = None;
        self.input.clear();
        self.cursor = 0;
    }

    fn note(&mut self, text: impl Into<String>) {
        self.entries.push(Entry::new(Role::Note, text));
        self.scroll = 0;
    }

    /// Runs `work` on a thread; its message comes back through the channel.
    fn spawn(&self, work: impl FnOnce(Client) -> Message + Send + 'static) {
        let (client, tx) = (self.client.clone(), self.tx.clone());
        std::thread::spawn(move || {
            let _ = tx.send(work(client));
        });
    }

    // MARK: - Chatting

    fn send(&mut self, text: String) {
        self.entries.push(Entry::new(Role::You, text));
        let messages: Vec<Value> = self.conversation();
        self.entries.push(Entry::new(Role::Mindora, ""));
        self.scroll = 0;
        self.status_note.clear();
        let mut params = json!({"messages": messages, "stream": true});
        if let Some(model) = &self.pinned {
            params["model"] = json!(model);
        }
        let cancel = Cancel::default();
        self.streaming = Some(cancel.clone());
        self.stopping = false;
        let (client, tx, generation) = (self.client.clone(), self.tx.clone(), self.generation);
        std::thread::spawn(move || {
            let deltas = tx.clone();
            let result = client.call_streaming("chat", params, Some(&cancel), |method, params| {
                if method == "chat.delta" {
                    let _ = deltas.send(Message::Delta(generation, crate::rpc::sanitize(params["text"].as_str().unwrap_or(""))));
                }
            });
            let _ = tx.send(Message::Reply(generation, result.map_err(|error| error.to_string())));
        });
    }

    /// Your messages and Mindora's replies so far, as the API wants them.
    fn conversation(&self) -> Vec<Value> {
        self.entries
            .iter()
            .filter(|entry| entry.role != Role::Note && !entry.content.trim().is_empty())
            .map(|entry| {
                let mut message = json!({"role": if entry.role == Role::You { "user" } else { "assistant" }, "content": entry.content});
                if let Some(model) = &entry.model {
                    message["model"] = json!(model);
                }
                message
            })
            .collect()
    }

    fn stop(&mut self) {
        if let Some(cancel) = &self.streaming {
            self.stopping = true;
            cancel.cancel();
        }
        self.unqueue();
    }

    fn reply_entry(&mut self) -> Option<&mut Entry> {
        self.entries.iter_mut().rev().find(|entry| entry.role == Role::Mindora)
    }

    /// The index of the reply being written, while one is.
    fn streaming_entry(&self) -> Option<usize> {
        self.streaming.as_ref()?;
        self.entries.iter().rposition(|entry| entry.role == Role::Mindora)
    }

    /// Applies a message, and says what it means for the screen.
    fn receive(&mut self, message: Message) -> io::Result<Redraw> {
        match message {
            Message::Input(event) => {
                let redraw = redraw_for(&event);
                self.input_event(event);
                return Ok(redraw);
            }
            Message::InputFailed(error) => return Err(error),
            Message::Delta(generation, _) | Message::Reply(generation, _) | Message::Saved(generation, _) if generation != self.generation => {
                // Late news from a chat `/new` replaced. It changes nothing here, not even `saving`:
                // that may be the new chat's own save in flight, and clearing it would let a second start.
                return Ok(Redraw::No);
            }
            Message::Image(id, path, width, picture) => {
                let Some(entry) = self.entries.iter_mut().rev().find(|entry| entry.id == id) else { return Ok(Redraw::No) };
                // Only the answer to the latest ask counts: a narrower window may have asked again since.
                if !matches!(entry.images.get(&path), Some(Picture::Loading(asked)) if *asked == width) {
                    return Ok(Redraw::No);
                }
                entry.images.insert(path, picture.map_or(Picture::Failed, Picture::Ready));
                entry.cache = None;
            }
            Message::Delta(_, text) => {
                if let Some(entry) = self.reply_entry() {
                    entry.content.push_str(&text);
                }
            }
            Message::Reply(_, Ok(reply)) => {
                self.streaming = None;
                let model = format!("{}/{}", reply["provider"].as_str().unwrap_or(""), reply["model"].as_str().unwrap_or(""));
                if let Some(entry) = self.reply_entry() {
                    entry.content = crate::rpc::sanitize(reply["text"].as_str().unwrap_or(&entry.content));
                    entry.model = Some(model);
                    entry.cache = None;
                    self.save();
                }
                self.send_queued();
            }
            Message::Reply(_, Err(error)) => {
                self.streaming = None;
                let stopped = std::mem::take(&mut self.stopping);
                let keep = self.reply_entry().is_some_and(|entry| !entry.content.trim().is_empty());
                if keep {
                    if let Some(entry) = self.reply_entry() {
                        entry.stopped = true;
                        entry.cache = None;
                    }
                    self.save();
                } else if let Some(index) = self.entries.iter().rposition(|entry| entry.role == Role::Mindora) {
                    self.entries.remove(index);
                }
                if stopped {
                    // Esc already put the earlier queue back in the input; anything queued since
                    // was sent after the stop, so it goes now.
                    self.send_queued();
                } else {
                    self.note(format!("The reply failed: {error}"));
                    self.unqueue();
                }
            }
            Message::Saved(_, result) => {
                self.saving = false;
                match result {
                    Ok((id, path)) => {
                        self.status_note = format!("Saved to {}", path.split("/Mindora/").last().unwrap_or(&path));
                        self.chat_id = Some(id);
                        self.chat_path = Some(path);
                    }
                    Err(error) => self.status_note = format!("Not saved: {error}"),
                }
                if std::mem::take(&mut self.save_again) {
                    self.save();
                }
            }
            Message::Note(text) => self.note(text),
            Message::Pinned(model) => {
                self.note(format!("Model for this chat: {model}. /model auto unpins it."));
                self.pinned = Some(model);
            }
            Message::Mode(mode) => {
                self.note(format!("Routing mode is now {}.", report::mode_name(&mode)));
                self.mode = mode;
            }
        }
        Ok(Redraw::Soon)
    }

    /// Saves the conversation to the vault, in place after the first time. One save at a
    /// time, so a new chat can't get two notes; a save asked for meanwhile runs after it.
    fn save(&mut self) {
        if self.saving {
            self.save_again = true;
            return;
        }
        self.saving = true;
        let generation = self.generation;
        let mut params = json!({"messages": self.conversation()});
        if let Some(id) = &self.chat_id {
            params["id"] = json!(id);
        }
        if let Some(path) = &self.chat_path {
            params["path"] = json!(path);
        }
        self.spawn(move |client| {
            Message::Saved(generation, client.call("chats.save", params).map_err(|error| error.to_string()).map(|saved| {
                (saved["id"].as_str().unwrap_or("").to_string(), saved["path"].as_str().unwrap_or("").to_string())
            }))
        });
    }

    fn command(&mut self, command: Command) {
        match command {
            Command::Model(None) => {
                let pinned = self.pinned.clone();
                self.spawn(move |client| match client.call("models.list", json!({})) {
                    Ok(list) => Message::Note(report::models(&list, pinned.as_deref()) + "\n/model provider/model pins one for this chat."),
                    Err(error) => Message::Note(error.to_string()),
                });
            }
            Command::Model(Some(model)) if model == "auto" => {
                self.pinned = None;
                self.note("Model: automatic, as the routing mode decides.");
            }
            Command::Model(Some(model)) if model.contains('/') => {
                self.spawn(move |client| match client.call("models.list", json!({})) {
                    Ok(list) if report::model_choices(&list).contains(&model) => Message::Pinned(model),
                    Ok(_) => Message::Note(format!("{model} isn't available now (or the routing mode blocks it). /model lists what is.")),
                    Err(error) => Message::Note(error.to_string()),
                });
            }
            Command::Model(Some(model)) => self.note(format!("Use provider/model, such as ollama/{model}; /model lists them.")),
            Command::Mode(None) => {
                self.note(format!("Routing mode: {}. /mode local, /mode auto or /mode manual changes it.", report::mode_name(&self.mode)))
            }
            Command::Mode(Some(mode)) if ["localOnly", "auto", "manual"].contains(&mode.as_str()) => {
                self.spawn(move |client| match client.call("models.setMode", json!({"mode": mode})) {
                    Ok(result) => Message::Mode(result["mode"].as_str().unwrap_or(&mode).to_string()),
                    Err(error) => Message::Note(format!("The mode didn't change: {error}")),
                });
            }
            Command::Mode(Some(mode)) => self.note(format!("There's no {mode} mode: use local, auto or manual.")),
            Command::Image(path) => {
                let path = image_path(&path);
                if std::path::Path::new(&path).exists() {
                    let name = std::path::Path::new(&path).file_name().map(|name| name.to_string_lossy().to_string()).unwrap_or_default();
                    let mut entry = Entry::new(Role::Note, format!("![{name}]({})", path.replace(' ', "%20")));
                    entry.markdown = true;
                    self.entries.push(entry);
                    self.scroll = 0;
                } else {
                    self.note(format!("There's no file at {path}."));
                }
            }
            Command::New => {
                self.stop();
                self.streaming = None;
                self.stopping = false;
                self.generation += 1;
                self.saving = false;
                self.save_again = false;
                self.entries.clear();
                self.chat_id = None;
                self.chat_path = None;
                self.status_note = "New chat.".into();
            }
            Command::Save => match &self.chat_path {
                Some(path) => self.note(format!("This chat is saved at {path}; it's updated after every reply.")),
                None => self.note("Not saved yet: chats are saved to the vault after the first reply."),
            },
            Command::Status => self.spawn(|client| {
                Message::Note(client.call("status", json!({})).map(|status| report::status(&status)).unwrap_or_else(|error| error.to_string()))
            }),
            Command::Doctor => self.spawn(|client| {
                Message::Note(client.call("doctor", json!({})).map(|report| report::doctor(&report).0).unwrap_or_else(|error| error.to_string()))
            }),
            Command::Help => self.note(commands::HELP),
            Command::Quit => self.quit = true,
            Command::Unknown(message) => self.note(message),
        }
    }

    /// Waits briefly for a save in flight, so quitting right after a reply still saves it.
    fn finish_saving(&mut self) {
        let deadline = Instant::now() + Duration::from_secs(3);
        while (self.saving || self.save_again) && Instant::now() < deadline {
            if let Ok(message) = self.rx.recv_timeout(Duration::from_millis(100)) {
                if matches!(message, Message::Saved(..)) {
                    let _ = self.receive(message);
                }
            }
        }
    }

    // MARK: - Drawing

    /// Lays out an entry for `width`, keeping its rows unless something they show changed. An image
    /// seen for the first time goes to the image thread, with a placeholder row until it's back.
    fn layout(&mut self, index: usize, width: u16, streaming: Option<usize>) {
        let decoder = &self.decoder;
        let entry = &mut self.entries[index];
        let placeholder = streaming == Some(index) && entry.content.is_empty();
        let length = entry.content.len();
        let current = |rendered: &Rendered| rendered.width == width && rendered.length == length && rendered.placeholder == placeholder;
        if entry.cache.as_ref().is_some_and(current) {
            return;
        }
        let dim = Style::default().fg(Color::DarkGray);
        let mut rows = Vec::new();
        match entry.role {
            Role::You => rows.push(Row::Text(Line::styled("You", Style::default().fg(Color::Blue).add_modifier(Modifier::BOLD)))),
            Role::Mindora => {
                let mut header = vec![Span::styled("Mindora", Style::default().fg(Color::Green).add_modifier(Modifier::BOLD))];
                if let Some(model) = &entry.model {
                    header.push(Span::styled(format!(" · {model}"), dim));
                }
                if entry.stopped {
                    header.push(Span::styled(" · stopped", Style::default().fg(Color::Yellow)));
                }
                rows.push(Row::Text(Line::from(header)));
            }
            Role::Note => {}
        }
        if entry.markdown {
            let id = entry.id;
            let content = if placeholder { "…" } else { entry.content.as_str() };
            for block in markdown::render(content, width) {
                match block {
                    Block::Text(line) => rows.push(Row::Text(line)),
                    Block::Image { path, alt } => {
                        let path = expand(&path.replace("%20", " "));
                        // Asked for the first time, and again when it's wider than the window now:
                        // ratatui-image draws nothing into an area narrower than the image.
                        let ask = match entry.images.get(&path) {
                            None => true,
                            Some(Picture::Loading(asked)) => *asked > width,
                            Some(Picture::Ready(protocol)) => protocol.size().width > width,
                            Some(Picture::Failed) => false,
                        };
                        if ask {
                            let local = Path::new(&path).is_absolute();
                            let picture = if local && decoder.send(Decode { entry: id, path: path.clone(), width }).is_ok() {
                                Picture::Loading(width)
                            } else {
                                Picture::Failed
                            };
                            entry.images.insert(path.clone(), picture);
                        }
                        match &entry.images[&path] {
                            Picture::Ready(protocol) => {
                                let height = protocol.size().height;
                                rows.extend((0..height).map(|row| Row::Image { path: path.clone(), row, height }));
                            }
                            Picture::Loading(_) => rows.push(Row::Text(Line::styled(format!("🖼 {alt} ({path}): loading…"), dim))),
                            Picture::Failed => rows.push(Row::Text(Line::styled(format!("🖼 {alt} ({path}): couldn't be shown"), dim))),
                        }
                    }
                }
            }
        } else {
            let style = if entry.role == Role::Note { dim } else { Style::default() };
            rows.extend(markdown::plain(&entry.content, width, style).into_iter().map(Row::Text));
        }
        rows.push(Row::Text(Line::default()));
        entry.cache = Some(Rendered { width, length: entry.content.len(), placeholder, rows });
    }

    fn draw(&mut self, frame: &mut Frame) {
        let queue_rows = self.queue_lines(frame.area().width).len() as u16;
        let [body, queue, divider, input, status] = Layout::vertical([
            Constraint::Min(1),
            Constraint::Length(queue_rows),
            Constraint::Length(1),
            Constraint::Length(1),
            Constraint::Length(1),
        ])
        .areas(frame.area());
        let width = body.width.saturating_sub(2).max(10);
        self.view_height = body.height as usize;
        let dim = Style::default().fg(Color::DarkGray);

        if self.entries.is_empty() {
            let welcome = vec![
                Line::styled("Mindora", Style::default().fg(Color::Green).add_modifier(Modifier::BOLD)),
                Line::styled(format!("{} · ask anything · /help for commands", report::mode_name(&self.mode)), dim),
            ];
            let top = body.y + body.height.saturating_sub(2) / 2;
            frame.render_widget(Paragraph::new(welcome).centered(), Rect { y: top, height: 2.min(body.height), ..body });
        }

        // Only entries whose text, width or images changed are laid out again.
        let streaming = self.streaming_entry();
        for index in 0..self.entries.len() {
            self.layout(index, width, streaming);
        }
        let total: usize = self.entries.iter().map(|entry| entry.rows().len()).sum();
        let height = body.height as usize;
        // A view scrolled up stays on the row at its top wherever rows come or go: a reply streaming
        // in below, an image decoded above, a new width. Scrolling yourself sets a new top.
        if self.scroll > 0
            && self.scroll == self.anchor_scroll
            && let Some(top) = self.anchor.and_then(|(id, row)| row_index(&self.entries, id, row))
        {
            self.scroll = total.saturating_sub(height).saturating_sub(top);
        }
        self.scroll = self.scroll.min(total.saturating_sub(height));
        let start = total.saturating_sub(height + self.scroll);
        self.anchor = if self.scroll > 0 { row_at(&self.entries, start) } else { None };
        self.anchor_scroll = self.scroll;
        let visible = visible_rows(&self.entries, start, height);
        for (offset, &(entry, row)) in visible.iter().enumerate() {
            let area = Rect { x: body.x + 1, y: body.y + offset as u16, width, height: 1 };
            match row {
                Row::Text(line) => frame.render_widget(Paragraph::new(line.clone()), area),
                Row::Image { path, row, height } => {
                    // An image is drawn only when all of it is on screen.
                    let fits = *row == 0 && offset + *height as usize <= visible.len();
                    if fits {
                        if let Some(Picture::Ready(protocol)) = entry.images.get(path) {
                            let size = protocol.size();
                            frame.render_widget(Image::new(protocol), Rect { width: size.width.min(width), height: size.height, ..area });
                        }
                    } else if *row == 0 || offset == 0 {
                        frame.render_widget(Paragraph::new(Line::styled("▒ image: scroll to see it", dim)), area);
                    }
                }
            }
        }

        let rule = "─".repeat(divider.width as usize);
        frame.render_widget(Paragraph::new(Line::styled(rule, dim)), divider);
        frame.render_widget(Paragraph::new(self.queue_lines(queue.width)), queue);
        self.draw_input(frame, input);
        self.draw_status(frame, status);
    }

    /// The queued messages above the input, one line each (their first line, cut to fit), at
    /// most three and then how many more.
    fn queue_lines(&self, width: u16) -> Vec<Line<'static>> {
        const SHOWN: usize = 3;
        let dim = Style::default().fg(Color::DarkGray);
        let room = (width as usize).saturating_sub(12).max(8);
        let mut lines: Vec<Line<'static>> = self
            .queued
            .iter()
            .take(SHOWN)
            .map(|text| {
                let first = text.lines().next().unwrap_or("");
                let mut shown = String::new();
                let mut used = 0;
                for character in first.chars() {
                    let wide = character.width().unwrap_or(1);
                    if used + wide > room {
                        shown.push('…');
                        break;
                    }
                    used += wide;
                    shown.push(character);
                }
                if shown.len() == first.len() && text.lines().nth(1).is_some() {
                    shown.push_str(" …");
                }
                Line::from(vec![Span::styled(" queued › ", dim), Span::styled(shown, dim)])
            })
            .collect();
        if self.queued.len() > SHOWN {
            lines.push(Line::styled(format!(" and {} more", self.queued.len() - SHOWN), dim));
        }
        lines
    }

    fn draw_input(&self, frame: &mut Frame, area: Rect) {
        let shown: Vec<char> = self.input.iter().map(|&character| if character == '\n' { '⏎' } else { character }).collect();
        let room = area.width.saturating_sub(3) as usize;
        let width_of = |character: char| character.width().unwrap_or(1);
        // Scroll the line so the cursor stays visible: start as far left as still fits, found
        // from the cursor back, so a long input costs one pass rather than one per character.
        let mut start = self.cursor;
        let mut column = 0;
        while start > 0 && column + width_of(shown[start - 1]) <= room {
            start -= 1;
            column += width_of(shown[start]);
        }
        let mut end = start;
        let mut used = 0;
        while end < shown.len() && used + width_of(shown[end]) <= room {
            used += width_of(shown[end]);
            end += 1;
        }
        let text: String = shown[start..end].iter().collect();
        let prompt = Span::styled("› ", Style::default().fg(Color::Green).add_modifier(Modifier::BOLD));
        frame.render_widget(Paragraph::new(Line::from(vec![prompt, Span::raw(text)])), area);
        frame.set_cursor_position(Position { x: area.x + 2 + column as u16, y: area.y });
    }

    fn draw_status(&self, frame: &mut Frame, area: Rect) {
        let color = match self.mode.as_str() {
            "localOnly" => Color::Green,
            "auto" => Color::Yellow,
            _ => Color::Cyan,
        };
        let dim = Style::default().fg(Color::DarkGray);
        let model = self.pinned.clone().unwrap_or_else(|| "automatic".into());
        let mut spans = vec![
            Span::styled(format!(" {} ", report::mode_name(&self.mode)), Style::default().fg(Color::Black).bg(color)),
            Span::styled(format!("  model {model}"), dim),
        ];
        let right = if self.streaming.is_some() {
            if self.stopping {
                "stopping…".to_string()
            } else if self.queued.is_empty() {
                "writing… Enter queues · Esc stops".to_string()
            } else {
                format!("writing… {} queued · Esc stops and returns it", self.queued.len())
            }
        } else if self.scroll > 0 {
            format!("↑ {} rows up · PgDn returns", self.scroll)
        } else {
            self.status_note.clone()
        };
        spans.push(Span::styled(format!("   {right}"), dim));
        frame.render_widget(Paragraph::new(Line::from(spans)), area);
    }
}

/// The rows from `start` (counting every entry's rows from the top), at most `height` of them,
/// each with its entry. Drawing touches only these, however long the chat is.
fn visible_rows(entries: &[Entry], start: usize, height: usize) -> Vec<(&Entry, &Row)> {
    let mut visible = Vec::with_capacity(height);
    let mut skip = start;
    for entry in entries {
        let rows = entry.rows();
        if skip >= rows.len() {
            skip -= rows.len();
            continue;
        }
        for row in &rows[skip..] {
            if visible.len() == height {
                return visible;
            }
            visible.push((entry, row));
        }
        skip = 0;
    }
    visible
}

/// Where row `row` of the entry with this id is, counting every entry's rows from the top (its last
/// row, when it has fewer now).
fn row_index(entries: &[Entry], id: u64, row: usize) -> Option<usize> {
    let mut start = 0;
    for entry in entries {
        let count = entry.rows().len();
        if entry.id == id {
            return Some(start + row.min(count.saturating_sub(1)));
        }
        start += count;
    }
    None
}

/// The entry (by id) and the row within it at `index`, counting every entry's rows from the top.
fn row_at(entries: &[Entry], index: usize) -> Option<(u64, usize)> {
    let mut start = 0;
    for entry in entries {
        let count = entry.rows().len();
        if index < start + count {
            return Some((entry.id, index - start));
        }
        start += count;
    }
    None
}

fn expand(path: &str) -> String {
    match path.strip_prefix("~/") {
        Some(rest) => format!("{}/{rest}", std::env::var("HOME").unwrap_or_default()),
        None => path.to_string(),
    }
}

/// The file `/image` names: `~/` expanded, and a relative path made absolute against the folder
/// mindora runs in, since only images at absolute paths are shown.
fn image_path(text: &str) -> String {
    let path = expand(text);
    std::path::absolute(&path).map(|path| path.to_string_lossy().into_owned()).unwrap_or(path)
}

#[cfg(test)]
mod tests {
    use super::*;
    use ratatui::backend::TestBackend;
    use ratatui::crossterm::event::{MouseButton, MouseEvent};
    use std::path::PathBuf;

    fn test_app() -> (App, Receiver<Decode>) {
        let (decoder, jobs) = channel();
        let (tx, rx) = channel();
        let client = Client { path: std::env::temp_dir().join("mindora-test-no-app.sock") };
        (App::new(client, "localOnly".into(), decoder, tx, rx), jobs)
    }

    /// The screen after a draw, a string per row, without trailing spaces.
    fn draw(app: &mut App, width: u16, height: u16) -> Vec<String> {
        let mut terminal = Terminal::new(TestBackend::new(width, height)).unwrap();
        terminal.draw(|frame| app.draw(frame)).unwrap();
        let buffer = terminal.backend().buffer();
        (0..height).map(|y| (0..width).map(|x| buffer[(x, y)].symbol()).collect::<String>().trim_end().to_string()).collect()
    }

    fn folder(name: &str) -> PathBuf {
        let folder = std::env::temp_dir().join(format!("mindora-{name}-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        folder
    }

    #[test]
    fn redraws_only_for_events_that_change_the_screen() {
        let key = |kind| Event::Key(KeyEvent::new_with_kind(KeyCode::Char('a'), KeyModifiers::NONE, kind));
        let mouse = |kind| Event::Mouse(MouseEvent { kind, column: 0, row: 0, modifiers: KeyModifiers::NONE });
        assert_eq!(redraw_for(&key(KeyEventKind::Press)), Redraw::Now);
        assert_eq!(redraw_for(&key(KeyEventKind::Repeat)), Redraw::Now);
        assert_eq!(redraw_for(&key(KeyEventKind::Release)), Redraw::No);
        assert_eq!(redraw_for(&Event::Paste("x".into())), Redraw::Now);
        assert_eq!(redraw_for(&Event::Resize(80, 24)), Redraw::Now);
        assert_eq!(redraw_for(&mouse(MouseEventKind::ScrollUp)), Redraw::Now);
        assert_eq!(redraw_for(&mouse(MouseEventKind::ScrollDown)), Redraw::Now);
        assert_eq!(redraw_for(&mouse(MouseEventKind::Down(MouseButton::Left))), Redraw::No);
        assert_eq!(redraw_for(&mouse(MouseEventKind::Moved)), Redraw::No);
        assert_eq!(redraw_for(&Event::FocusGained), Redraw::No);
    }

    #[test]
    fn sleeps_while_idle_and_draws_streams_at_most_once_a_frame() {
        let start = Instant::now();
        let mut frames = Frames::new();
        assert_eq!(frames.wait(start), Some(Duration::ZERO), "the first frame");
        frames.drawn(start);
        assert_eq!(frames.wait(start), None, "idle: no timer at all");
        frames.mark(Redraw::No);
        assert_eq!(frames.wait(start + Duration::from_secs(60)), None);
        frames.mark(Redraw::Soon);
        let soon = start + Duration::from_millis(10);
        assert_eq!(frames.wait(soon), Some(Frames::FRAME - Duration::from_millis(10)));
        assert_eq!(frames.wait(start + Frames::FRAME * 2), Some(Duration::ZERO));
        frames.mark(Redraw::Now);
        assert_eq!(frames.wait(soon), Some(Duration::ZERO), "a key draws at once");
        frames.mark(Redraw::Soon);
        assert_eq!(frames.pending, Redraw::Now, "a delta doesn't delay a key");
        frames.drawn(soon);
        assert_eq!(frames.wait(soon), None);
    }

    #[test]
    fn draws_the_newest_rows_and_keeps_a_scrolled_view_still() {
        let (mut app, _jobs) = test_app();
        for number in 0..30 {
            app.note(format!("note {number}"));
        }
        // Each note is a line and a blank; the conversation gets 7 of the 10 rows.
        assert_eq!(&draw(&mut app, 40, 10)[..7], ["", " note 27", "", " note 28", "", " note 29", ""]);
        assert_eq!(app.anchor, None, "following new text, nothing to hold on to");
        app.scroll = 4;
        assert_eq!(&draw(&mut app, 40, 10)[..7], ["", " note 25", "", " note 26", "", " note 27", ""]);
        // A new entry while scrolled up grows the offset, so the view stays put.
        app.entries.push(Entry::new(Role::Note, "note 30"));
        assert_eq!(&draw(&mut app, 40, 10)[..7], ["", " note 25", "", " note 26", "", " note 27", ""]);
        assert_eq!(app.scroll, 6);
        assert!(visible_rows(&app.entries, 1_000, 7).is_empty());
    }

    fn type_and_enter(app: &mut App, text: &str) {
        app.insert(text);
        app.key(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE));
    }

    #[test]
    fn queues_messages_while_a_reply_is_written_and_sends_them_in_turn() {
        let (mut app, _jobs) = test_app();
        app.entries.push(Entry::new(Role::You, "first"));
        app.entries.push(Entry::new(Role::Mindora, "a reply"));
        app.streaming = Some(Cancel::default());
        type_and_enter(&mut app, "second");
        type_and_enter(&mut app, "third");
        assert_eq!(app.queued, ["second", "third"]);
        assert!(app.input.is_empty(), "the box is free for the next message");
        assert_eq!(app.entries.len(), 2, "nothing is sent while the reply is written");
        let screen = draw(&mut app, 60, 12);
        assert!(screen.iter().any(|row| row == " queued › second"), "{screen:?}");
        assert!(screen.last().unwrap().contains("2 queued"), "{screen:?}");
        // Slash commands still run at once.
        type_and_enter(&mut app, "/help");
        assert_eq!(app.queued.len(), 2);

        app.receive(Message::Reply(0, Ok(json!({"text": "a reply", "provider": "ollama", "model": "m"})))).unwrap();
        assert!(app.streaming.is_some(), "the next one went");
        assert_eq!(app.queued, ["third"]);
        let sent: Vec<&str> = app.entries.iter().filter(|entry| entry.role == Role::You).map(|entry| entry.content.as_str()).collect();
        assert_eq!(sent, ["first", "second"]);
        assert!(app.entries.last().unwrap().role == Role::Mindora);
    }

    #[test]
    fn a_stop_or_a_failure_puts_queued_messages_back_in_the_input() {
        let (mut app, _jobs) = test_app();
        app.streaming = Some(Cancel::default());
        type_and_enter(&mut app, "one");
        type_and_enter(&mut app, "two");
        app.insert("half typed");
        app.key(KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE));
        assert!(app.queued.is_empty());
        assert_eq!(app.input.iter().collect::<String>(), "one\ntwo\nhalf typed");
        assert_eq!(app.cursor, app.input.len());

        let (mut app, _jobs) = test_app();
        app.entries.push(Entry::new(Role::You, "q"));
        app.entries.push(Entry::new(Role::Mindora, ""));
        app.streaming = Some(Cancel::default());
        type_and_enter(&mut app, "next");
        app.receive(Message::Reply(0, Err("the model went away".into()))).unwrap();
        assert!(app.streaming.is_none(), "a failure sends nothing on its own");
        assert!(app.queued.is_empty());
        assert_eq!(app.input.iter().collect::<String>(), "next");
    }

    #[test]
    fn a_message_sent_while_a_reply_is_stopping_goes_once_it_has_stopped() {
        let (mut app, _jobs) = test_app();
        app.entries.push(Entry::new(Role::You, "q"));
        app.entries.push(Entry::new(Role::Mindora, "partial"));
        app.streaming = Some(Cancel::default());
        app.key(KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE));
        assert!(app.stopping);
        type_and_enter(&mut app, "next");
        assert_eq!(app.queued, ["next"]);
        app.receive(Message::Reply(0, Err("cancelled".into()))).unwrap();
        assert!(app.queued.is_empty());
        assert!(app.streaming.is_some(), "sent once the stop landed");
        let sent: Vec<&str> = app.entries.iter().filter(|entry| entry.role == Role::You).map(|entry| entry.content.as_str()).collect();
        assert_eq!(sent, ["q", "next"]);
        assert!(!app.entries.iter().any(|entry| entry.role == Role::Note), "a stop is not a failure");
    }

    #[test]
    fn shows_at_most_three_queued_lines_cut_to_fit() {
        let (mut app, _jobs) = test_app();
        app.queued = ["a long first message that will not fit".to_string(), "two\nlines".into(), "c".into(), "d".into(), "e".into()].into();
        let lines: Vec<String> = app.queue_lines(30).iter().map(|line| line.to_string()).collect();
        assert_eq!(lines, [" queued › a long first messa…", " queued › two …", " queued › c", " and 2 more"]);
    }

    #[test]
    fn lays_out_again_only_the_entry_that_changed() {
        let (mut app, _jobs) = test_app();
        app.note("an earlier note");
        app.entries.push(Entry::new(Role::You, "hello"));
        app.entries.push(Entry::new(Role::Mindora, ""));
        app.streaming = Some(Cancel::default());
        let screen = draw(&mut app, 40, 12);
        assert!(screen.iter().any(|row| row.trim() == "…"), "{screen:?}");
        // Mark the note's rows: a fresh layout would drop the mark.
        app.entries[0].cache.as_mut().unwrap().rows.push(Row::Text(Line::raw("kept")));
        assert_eq!(app.receive(Message::Delta(0, "Hi **there**".into())).unwrap(), Redraw::Soon);
        assert_eq!(app.receive(Message::Delta(7, "from an old chat".into())).unwrap(), Redraw::No);
        let screen = draw(&mut app, 40, 12);
        assert!(screen.iter().any(|row| row.trim() == "Hi there"), "{screen:?}");
        assert!(matches!(app.entries[0].rows().last(), Some(Row::Text(line)) if line.to_string() == "kept"));
        // A new width lays everything out again.
        draw(&mut app, 50, 12);
        assert_eq!(app.entries[0].rows().len(), 2);
    }

    #[test]
    fn decodes_images_off_the_loop_and_shows_them_when_ready() {
        let folder = folder("app-image");
        let path = folder.join("dot.png");
        image::RgbaImage::from_pixel(8, 8, image::Rgba([255, 0, 0, 255])).save(&path).unwrap();
        let (mut app, jobs) = test_app();
        let mut entry = Entry::new(Role::Note, format!("![dot]({})\n\n![remote](https://example.com/a.png)", path.display()));
        entry.markdown = true;
        let id = entry.id;
        app.entries.push(entry);
        let screen = draw(&mut app, 200, 12).join("\n");
        assert!(screen.contains("loading…"), "{screen}");
        assert!(screen.contains("couldn't be shown"), "a remote image isn't fetched: {screen}");
        let job = jobs.try_recv().unwrap();
        assert_eq!((job.entry, job.path.as_str(), job.width), (id, path.to_str().unwrap(), 198));
        draw(&mut app, 200, 12);
        assert!(jobs.try_recv().is_err(), "each image is asked for once");
        let picture = load_image(&Picker::halfblocks(), &job.path, job.width);
        assert!(picture.is_some());
        assert_eq!(app.receive(Message::Image(job.entry, job.path.clone(), job.width, picture)).unwrap(), Redraw::Soon);
        let screen = draw(&mut app, 200, 12).join("\n");
        assert!(!screen.contains("loading…"), "{screen}");
        assert!(app.entries[0].rows().iter().any(|row| matches!(row, Row::Image { .. })));
        assert_eq!(app.receive(Message::Image(id + 1_000, job.path, job.width, None)).unwrap(), Redraw::No, "its entry is gone");
        let _ = std::fs::remove_dir_all(&folder);
    }

    /// A note showing the image at `path`, as `/image` makes one.
    fn image_note(path: &Path) -> Entry {
        let mut entry = Entry::new(Role::Note, format!("![image]({})", path.display()));
        entry.markdown = true;
        entry
    }

    fn png(folder: &Path, name: &str, width: u32, height: u32) -> PathBuf {
        let path = folder.join(name);
        image::RgbaImage::from_pixel(width, height, image::Rgba([0, 120, 255, 255])).save(&path).unwrap();
        path
    }

    #[test]
    fn decodes_an_image_again_when_the_window_gets_too_narrow_for_it() {
        let folder = folder("app-image-narrow");
        let (mut app, jobs) = test_app();
        app.entries.push(image_note(&png(&folder, "wide.png", 600, 20)));
        draw(&mut app, 200, 12);
        let first = jobs.try_recv().unwrap();
        let wide = load_image(&Picker::halfblocks(), &first.path, first.width).unwrap();
        assert_eq!(wide.size().width, 60, "600 px of 10 px cells");
        app.receive(Message::Image(first.entry, first.path.clone(), first.width, Some(wide))).unwrap();
        draw(&mut app, 200, 12);
        assert!(app.entries[0].rows().iter().any(|row| matches!(row, Row::Image { .. })));
        // 38 columns can't hold 60: it's asked for again at the new width, with a placeholder meanwhile.
        draw(&mut app, 40, 12);
        let again = jobs.try_recv().unwrap();
        assert_eq!((again.path.as_str(), again.width), (first.path.as_str(), 38));
        assert!(app.entries[0].rows().iter().any(|row| matches!(row, Row::Text(line) if line.to_string().contains("loading…"))));
        // A late answer to the old ask is ignored; the new one fits and is shown.
        assert_eq!(app.receive(Message::Image(first.entry, first.path.clone(), first.width, None)).unwrap(), Redraw::No);
        let narrow = load_image(&Picker::halfblocks(), &again.path, again.width).unwrap();
        assert!(narrow.size().width <= 38);
        assert_eq!(app.receive(Message::Image(again.entry, again.path.clone(), again.width, Some(narrow))).unwrap(), Redraw::Soon);
        draw(&mut app, 40, 12);
        assert!(app.entries[0].rows().iter().any(|row| matches!(row, Row::Image { .. })));
        // Wider again, it still fits: no new ask.
        draw(&mut app, 120, 12);
        assert!(jobs.try_recv().is_err());
        let _ = std::fs::remove_dir_all(&folder);
    }

    #[test]
    fn the_image_thread_decodes_only_the_newest_ask_for_each_image() {
        let ask = |entry, path: &str, width| Decode { entry, path: path.into(), width };
        let kept = newest(vec![ask(1, "/a.png", 100), ask(1, "/b.png", 100), ask(2, "/a.png", 100), ask(1, "/a.png", 60)]);
        let kept: Vec<_> = kept.iter().map(|job| (job.entry, job.path.as_str(), job.width)).collect();
        assert_eq!(kept, [(1, "/b.png", 100), (2, "/a.png", 100), (1, "/a.png", 60)]);
    }

    #[test]
    fn keeps_a_scrolled_view_on_its_row_when_rows_change_around_it() {
        let folder = folder("app-anchor");
        let (mut app, jobs) = test_app();
        app.entries.push(image_note(&png(&folder, "tall.png", 40, 100)));
        for number in 0..30 {
            app.entries.push(Entry::new(Role::Note, format!("note {number}")));
        }
        app.entries.push(Entry::new(Role::Note, "a note at the end long enough to wrap onto more rows in a narrow window than a wide one"));
        draw(&mut app, 40, 10);
        app.scroll = 30;
        let before = draw(&mut app, 40, 10)[..7].to_vec();
        assert!(before.iter().any(|row| row.trim().starts_with("note ")), "{before:?}");
        // The image above the view arrives (5 rows where its placeholder was 1) as a note arrives
        // below it: the view holds still. Adding all the growth to `scroll` would move it up 4
        // rows; adding none would move it down 2.
        let job = jobs.try_recv().unwrap();
        let picture = load_image(&Picker::halfblocks(), &job.path, job.width).unwrap();
        assert_eq!(picture.size().height, 5);
        app.receive(Message::Image(job.entry, job.path, job.width, Some(picture))).unwrap();
        app.entries.push(Entry::new(Role::Note, "a new note below"));
        assert_eq!(draw(&mut app, 40, 10)[..7], before[..]);
        // A wider window wraps the long note below the view into fewer rows: the same notes stay.
        assert_eq!(draw(&mut app, 80, 10)[..7], before[..]);
        // Scrolling yourself still moves it.
        app.scroll += 2;
        assert_ne!(draw(&mut app, 80, 10)[..7], before[..]);
        let _ = std::fs::remove_dir_all(&folder);
    }

    #[test]
    fn a_save_from_a_replaced_chat_leaves_the_new_chats_save_alone() {
        let (mut app, _jobs) = test_app();
        // `/new` started generation 1, and its first save is in flight.
        app.generation = 1;
        app.saving = true;
        assert_eq!(app.receive(Message::Saved(0, Ok(("old".into(), "/vault/Mindora/Chats/old.md".into())))).unwrap(), Redraw::No);
        assert!(app.saving && app.chat_id.is_none(), "still waiting for the new chat's save");
        app.save();
        assert!(app.save_again, "a save asked for meanwhile waits rather than starting a second note");
        app.save_again = false;
        assert_eq!(app.receive(Message::Saved(1, Ok(("new".into(), "/vault/Mindora/Chats/new.md".into())))).unwrap(), Redraw::Soon);
        assert!(!app.saving);
        assert_eq!(app.chat_id.as_deref(), Some("new"));
    }

    #[test]
    fn shows_an_image_given_by_a_relative_path() {
        let here = std::env::current_dir().unwrap();
        assert_eq!(image_path("Cargo.toml"), here.join("Cargo.toml").to_string_lossy());
        assert_eq!(image_path("/tmp/a b.png"), "/tmp/a b.png");
        assert_eq!(image_path("~/a.png"), format!("{}/a.png", std::env::var("HOME").unwrap()));
        // Tests run in the crate's folder, where Cargo.toml is: it goes to the image thread by its
        // absolute path (and then can't be shown, not being an image).
        let (mut app, jobs) = test_app();
        app.command(Command::Image("Cargo.toml".into()));
        draw(&mut app, 200, 12);
        let job = jobs.try_recv().expect("asked for, not refused as remote");
        assert_eq!(job.path, here.join("Cargo.toml").to_string_lossy());
    }

    #[test]
    fn reads_only_regular_image_files_up_to_20_mb() {
        let folder = folder("app-image-files");
        assert!(read_image_file(Path::new("images/dot.png")).is_err());
        assert!(read_image_file(&folder).is_err(), "a folder");
        assert!(read_image_file(Path::new("/dev/null")).is_err(), "a device");
        assert!(read_image_file(&folder.join("missing.png")).is_err());
        let small = folder.join("small.png");
        std::fs::write(&small, b"not really a png").unwrap();
        assert_eq!(read_image_file(&small).unwrap(), b"not really a png");
        assert!(load_image(&Picker::halfblocks(), small.to_str().unwrap(), 40).is_none());
        let big = folder.join("big.png");
        std::fs::File::create(&big).unwrap().set_len(MAX_IMAGE_BYTES + 1).unwrap();
        assert!(read_image_file(&big).is_err());
        // Reading a FIFO would wait for a writer forever; it's refused without being opened.
        let fifo = folder.join("pipe.png");
        if std::process::Command::new("mkfifo").arg(&fifo).status().is_ok_and(|status| status.success()) {
            let started = Instant::now();
            assert!(read_image_file(&fifo).is_err());
            assert!(started.elapsed() < Duration::from_secs(1));
        }
        let _ = std::fs::remove_dir_all(&folder);
    }
}
