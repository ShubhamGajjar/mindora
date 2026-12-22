//! Markdown to styled, wrapped terminal lines (pulldown-cmark → ratatui).

use pulldown_cmark::{CodeBlockKind, Event, HeadingLevel, Options, Parser, Tag, TagEnd};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use unicode_width::UnicodeWidthStr;

/// A rendered piece: a line of text, or an image to show inline.
#[derive(Debug, Clone, PartialEq)]
pub enum Block {
    Text(Line<'static>),
    Image { path: String, alt: String },
}

/// A word, a run of spaces, or a forced line break, with its style.
#[derive(Clone)]
enum Piece {
    Word(String, Style),
    Space(Style),
    Break,
}

struct Renderer {
    width: usize,
    blocks: Vec<Block>,
    pieces: Vec<Piece>,
    styles: Vec<Style>,
    /// One entry per open list: the next number, or None for bullets.
    lists: Vec<Option<u64>>,
    /// The marker for the next item line ("• ", "2. "), consumed by its first line.
    item_marker: Option<String>,
    quote_depth: usize,
    code_block: bool,
    link: Option<String>,
    image: Option<(String, String)>,
}

pub fn render(markdown: &str, width: u16) -> Vec<Block> {
    let mut renderer = Renderer {
        width: (width as usize).max(10),
        blocks: Vec::new(),
        pieces: Vec::new(),
        styles: vec![Style::default()],
        lists: Vec::new(),
        item_marker: None,
        quote_depth: 0,
        code_block: false,
        link: None,
        image: None,
    };
    let options = Options::ENABLE_STRIKETHROUGH | Options::ENABLE_TASKLISTS | Options::ENABLE_TABLES;
    for event in Parser::new_ext(markdown, options) {
        renderer.event(event);
    }
    renderer.flush();
    while matches!(renderer.blocks.last(), Some(Block::Text(line)) if line.spans.is_empty()) {
        renderer.blocks.pop();
    }
    renderer.blocks
}

/// Plain text (your messages), wrapped but not parsed as Markdown.
pub fn plain(text: &str, width: u16, style: Style) -> Vec<Line<'static>> {
    let width = (width as usize).max(10);
    text.lines()
        .flat_map(|line| {
            let pieces = split(line, style);
            if pieces.is_empty() { vec![Line::default()] } else { wrap(&pieces, width, &[], &[]) }
        })
        .collect()
}

impl Renderer {
    fn style(&self) -> Style {
        *self.styles.last().unwrap()
    }

    fn push_style(&mut self, change: impl Fn(Style) -> Style) {
        let style = change(self.style());
        self.styles.push(style);
    }

    /// One blank line between blocks, never two, and none at the top.
    fn blank(&mut self) {
        let last_blank = matches!(self.blocks.last(), Some(Block::Text(line)) if line.spans.is_empty());
        if !last_blank && !self.blocks.is_empty() {
            self.blocks.push(Block::Text(Line::default()));
        }
    }

    fn prefixes(&mut self) -> (Vec<Span<'static>>, Vec<Span<'static>>) {
        let quote = Span::styled("│ ".repeat(self.quote_depth), Style::default().fg(Color::DarkGray));
        let indent = "  ".repeat(self.lists.len().saturating_sub(1));
        let marker = self.item_marker.take();
        let hang = " ".repeat(marker.as_ref().map_or(0, |marker| marker.width()));
        let first = vec![
            quote.clone(),
            Span::raw(indent.clone()),
            Span::styled(marker.unwrap_or_default(), Style::default().fg(Color::Cyan)),
        ];
        let rest = vec![quote, Span::raw(indent + &hang)];
        (first, rest)
    }

    /// Wraps the pending pieces into lines.
    fn flush(&mut self) {
        if self.pieces.is_empty() && self.item_marker.is_none() {
            return;
        }
        let pieces = std::mem::take(&mut self.pieces);
        let (first, rest) = self.prefixes();
        for line in wrap(&pieces, self.width, &first, &rest) {
            self.blocks.push(Block::Text(line));
        }
    }

    fn text(&mut self, text: &str) {
        if let Some((_, alt)) = &mut self.image {
            alt.push_str(text);
            return;
        }
        if self.code_block {
            let style = Style::default().fg(Color::Yellow);
            let quote = "│ ".repeat(self.quote_depth);
            let room = self.width.saturating_sub(quote.width() + 2).max(4);
            for line in text.lines() {
                // Long lines wrap with a ↪ marker, so no code is cut off.
                let mut chunks: Vec<String> = Vec::new();
                let mut current = String::new();
                for character in line.chars() {
                    if (current.clone() + &character.to_string()).width() > room {
                        chunks.push(std::mem::take(&mut current));
                    }
                    current.push(character);
                }
                chunks.push(current);
                for (index, chunk) in chunks.into_iter().enumerate() {
                    let lead = if index == 0 { "  " } else { "↪ " };
                    self.blocks.push(Block::Text(Line::from(vec![
                        Span::styled(quote.clone(), Style::default().fg(Color::DarkGray)),
                        Span::styled(lead, if index == 0 { style } else { Style::default().fg(Color::DarkGray) }),
                        Span::styled(chunk, style),
                    ])));
                }
            }
            return;
        }
        let style = self.style();
        self.pieces.extend(split(text, style));
    }

    fn event(&mut self, event: Event) {
        match event {
            Event::Start(tag) => self.start(tag),
            Event::End(tag) => self.end(tag),
            Event::Text(text) => self.text(&text),
            Event::Code(code) => {
                let style = self.style().fg(Color::Yellow);
                self.pieces.push(Piece::Word(code.to_string(), style));
            }
            Event::SoftBreak => self.pieces.push(Piece::Space(self.style())),
            Event::HardBreak => self.pieces.push(Piece::Break),
            Event::Rule => {
                self.flush();
                let rule = "─".repeat(self.width.min(40));
                self.blocks.push(Block::Text(Line::styled(rule, Style::default().fg(Color::DarkGray))));
                self.blank();
            }
            Event::TaskListMarker(done) => {
                let style = Style::default().fg(if done { Color::Green } else { Color::DarkGray });
                self.pieces.push(Piece::Word(if done { "[x]" } else { "[ ]" }.into(), style));
                self.pieces.push(Piece::Space(Style::default()));
            }
            Event::Html(html) | Event::InlineHtml(html) => self.text(&html),
            _ => {}
        }
    }

    fn start(&mut self, tag: Tag) {
        match tag {
            Tag::Heading { level, .. } => {
                self.flush();
                let color = if level == HeadingLevel::H1 { Color::Magenta } else { Color::Blue };
                self.push_style(|style| style.fg(color).add_modifier(Modifier::BOLD));
            }
            Tag::BlockQuote(_) => {
                self.flush();
                self.quote_depth += 1;
            }
            Tag::CodeBlock(kind) => {
                self.flush();
                if let CodeBlockKind::Fenced(language) = kind {
                    if !language.is_empty() {
                        self.blocks.push(Block::Text(Line::styled(format!("  {language}"), Style::default().fg(Color::DarkGray))));
                    }
                }
                self.code_block = true;
            }
            Tag::List(start) => {
                self.flush();
                self.lists.push(start);
            }
            Tag::Item => {
                self.flush();
                let marker = match self.lists.last_mut() {
                    Some(Some(number)) => {
                        let marker = format!("{number}. ");
                        *number += 1;
                        marker
                    }
                    _ => "• ".into(),
                };
                self.item_marker = Some(marker);
            }
            Tag::Emphasis => self.push_style(|style| style.add_modifier(Modifier::ITALIC)),
            Tag::Strong => self.push_style(|style| style.add_modifier(Modifier::BOLD)),
            Tag::Strikethrough => self.push_style(|style| style.add_modifier(Modifier::CROSSED_OUT)),
            Tag::Link { dest_url, .. } => {
                self.link = Some(dest_url.to_string());
                self.push_style(|style| style.fg(Color::Cyan).add_modifier(Modifier::UNDERLINED));
            }
            Tag::Image { dest_url, .. } => {
                self.flush();
                self.image = Some((dest_url.to_string(), String::new()));
            }
            Tag::TableRow | Tag::TableHead => self.flush(),
            _ => {}
        }
    }

    fn end(&mut self, tag: TagEnd) {
        match tag {
            TagEnd::Paragraph => {
                self.flush();
                if self.lists.is_empty() {
                    self.blank();
                }
            }
            TagEnd::Heading(_) => {
                self.flush();
                self.styles.pop();
                self.blank();
            }
            TagEnd::BlockQuote(_) => {
                self.flush();
                self.quote_depth = self.quote_depth.saturating_sub(1);
                self.blank();
            }
            TagEnd::CodeBlock => {
                self.code_block = false;
                self.blank();
            }
            TagEnd::List(_) => {
                self.flush();
                self.lists.pop();
                if self.lists.is_empty() {
                    self.blank();
                }
            }
            TagEnd::Item => self.flush(),
            TagEnd::Emphasis | TagEnd::Strong | TagEnd::Strikethrough => {
                self.styles.pop();
            }
            TagEnd::Link => {
                self.styles.pop();
                if let Some(url) = self.link.take() {
                    let label: String = self.pieces.iter().rev().take(1).map(|piece| match piece {
                        Piece::Word(word, _) => word.clone(),
                        _ => String::new(),
                    }).collect();
                    if label != url && !url.starts_with('#') {
                        self.pieces.push(Piece::Space(Style::default()));
                        self.pieces.push(Piece::Word(format!("({url})"), Style::default().fg(Color::DarkGray)));
                    }
                }
            }
            TagEnd::Image => {
                if let Some((path, alt)) = self.image.take() {
                    self.blocks.push(Block::Image { path, alt });
                }
            }
            TagEnd::TableCell => {
                self.pieces.push(Piece::Space(Style::default()));
                self.pieces.push(Piece::Word("│".into(), Style::default().fg(Color::DarkGray)));
                self.pieces.push(Piece::Space(Style::default()));
            }
            TagEnd::TableRow | TagEnd::TableHead => self.flush(),
            TagEnd::Table => self.blank(),
            _ => {}
        }
    }
}

fn split(text: &str, style: Style) -> Vec<Piece> {
    let mut pieces = Vec::new();
    let mut word = String::new();
    for character in text.chars() {
        if character.is_whitespace() {
            if !word.is_empty() {
                pieces.push(Piece::Word(std::mem::take(&mut word), style));
            }
            if !matches!(pieces.last(), Some(Piece::Space(_))) {
                pieces.push(Piece::Space(style));
            }
        } else {
            word.push(character);
        }
    }
    if !word.is_empty() {
        pieces.push(Piece::Word(word, style));
    }
    pieces
}

fn width_of(spans: &[Span]) -> usize {
    spans.iter().map(|span| span.content.width()).sum()
}

/// Greedy word wrap. Words longer than a line are split; spaces at line starts are dropped.
fn wrap(pieces: &[Piece], width: usize, first: &[Span<'static>], rest: &[Span<'static>]) -> Vec<Line<'static>> {
    let mut lines = Vec::new();
    let mut current: Vec<Span<'static>> = first.to_vec();
    let mut prefix_width = width_of(first);
    let mut used = prefix_width;
    let mut has_text = false;
    let mut pending_space: Option<Style> = None;
    let mut new_line = |current: &mut Vec<Span<'static>>, used: &mut usize, has_text: &mut bool, prefix_width: &mut usize| {
        lines.push(Line::from(std::mem::take(current)));
        *current = rest.to_vec();
        *prefix_width = width_of(rest);
        *used = *prefix_width;
        *has_text = false;
    };
    for piece in pieces {
        match piece {
            Piece::Break => {
                new_line(&mut current, &mut used, &mut has_text, &mut prefix_width);
                pending_space = None;
            }
            Piece::Space(style) => {
                if has_text {
                    pending_space = Some(*style);
                }
            }
            Piece::Word(word, style) => {
                let mut word = word.clone();
                loop {
                    let space = if pending_space.is_some() { 1 } else { 0 };
                    let word_width = word.width();
                    if used + space + word_width <= width {
                        if let Some(space_style) = pending_space.take() {
                            current.push(Span::styled(" ", space_style));
                            used += 1;
                        }
                        current.push(Span::styled(word.clone(), *style));
                        used += word_width;
                        has_text = true;
                        break;
                    }
                    if has_text {
                        new_line(&mut current, &mut used, &mut has_text, &mut prefix_width);
                        pending_space = None;
                        continue;
                    }
                    // Longer than a whole line: split it.
                    let room = width.saturating_sub(used).max(1);
                    let mut head = String::new();
                    for character in word.chars() {
                        if (head.clone() + &character.to_string()).width() > room {
                            break;
                        }
                        head.push(character);
                    }
                    if head.is_empty() {
                        head = word.chars().next().unwrap().to_string();
                    }
                    let tail = word[head.len()..].to_string();
                    current.push(Span::styled(head, *style));
                    has_text = true;
                    new_line(&mut current, &mut used, &mut has_text, &mut prefix_width);
                    if tail.is_empty() {
                        break;
                    }
                    word = tail;
                }
            }
        }
    }
    if has_text || lines.is_empty() || width_of(&current) > prefix_width {
        lines.push(Line::from(current));
    }
    lines
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text(blocks: &[Block]) -> Vec<String> {
        blocks
            .iter()
            .map(|block| match block {
                Block::Text(line) => line.spans.iter().map(|span| span.content.as_ref()).collect::<String>(),
                Block::Image { path, alt } => format!("[image {alt} {path}]"),
            })
            .collect()
    }

    #[test]
    fn renders_headings_lists_and_code() {
        let blocks = render("# Title\n\nSome **bold** and `code`.\n\n- one\n- two\n\n1. first\n2. second\n\n```swift\nlet x = 1\n```\n", 40);
        assert_eq!(
            text(&blocks),
            vec!["Title", "", "Some bold and code.", "", "• one", "• two", "", "1. first", "2. second", "", "  swift", "  let x = 1"]
        );
        let Block::Text(line) = &blocks[2] else { panic!() };
        let bold = line.spans.iter().find(|span| span.content == "bold").unwrap();
        assert!(bold.style.add_modifier.contains(Modifier::BOLD));
    }

    #[test]
    fn wraps_with_hanging_indents() {
        let blocks = render("- a list item that is long enough to wrap\n", 20);
        assert_eq!(text(&blocks), vec!["• a list item that", "  is long enough to", "  wrap"]);
        let quote = render("> quoted words go here and wrap", 16);
        assert_eq!(text(&quote), vec!["│ quoted words", "│ go here and", "│ wrap"]);
    }

    #[test]
    fn splits_words_longer_than_a_line() {
        let blocks = render("abcdefghijklmnopqrstuvwxyz", 10);
        assert_eq!(text(&blocks), vec!["abcdefghij", "klmnopqrst", "uvwxyz"]);
    }

    #[test]
    fn wraps_long_code_lines() {
        let blocks = render("```\nabcdefghijklmnopqrstuvwxyz\n```\n", 14);
        assert_eq!(text(&blocks), vec!["  abcdefghijkl", "↪ mnopqrstuvwx", "↪ yz"]);
    }

    #[test]
    fn shows_link_targets_and_finds_images() {
        let blocks = render("See [docs](https://example.com).\n\n![slide 3](/tmp/slide-03.png)\n", 60);
        assert_eq!(text(&blocks), vec!["See docs (https://example.com).", "", "[image slide 3 /tmp/slide-03.png]"]);
    }

    #[test]
    fn wraps_plain_text_and_keeps_blank_lines() {
        let lines = plain("first line here\n\nsecond", 10, Style::default());
        let strings: Vec<String> = lines.iter().map(|line| line.spans.iter().map(|span| span.content.as_ref()).collect()).collect();
        assert_eq!(strings, vec!["first line", "here", "", "second"]);
    }
}
