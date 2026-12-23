# Changelog

Every notable change to Mindora, newest first. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

Versions follow [Semantic Versioning](https://semver.org): `MAJOR.MINOR.PATCH`, with `-beta.N` and `-rc.N` while a version is tested. Betas and release candidates reach you only with Settings › General › Updates › Update channel set to Beta.

## [Unreleased]

### Added
- Autocomplete's suggestions can show in the notch or the pill, instead of floating over your apps. The pill grows around the camera for each one, with the text on the line below it. Notch › Autocomplete › Show suggestions, chosen for the notch and the pill separately: At Cursor (the default) for grey text inline, with the notch or pill where an app doesn't support inline, or Always at Notch or Pill.
- Notch › Shelf › Dragging a file out: Move (the default) or Copy. With Move, a file dropped in a Finder folder moves there and leaves the Shelf; with Copy the original never moves. Apps and browsers get a copy either way.

### Fixed
- Files on the notch's Shelf can be dragged out again, to a Finder folder, a browser or any app. The notch used to close as the pointer left it, which cancelled the drag; it now stays open until you drop.

## [1.5.0-beta.1] - 2026-12-21

**Channel:** Beta. The first public release. Everything below is new.

Mindora is a private assistant for your Mac. It takes meeting notes, types what you say, suggests the rest of your sentence, answers questions and acts for you, and lives in the notch. It runs on this Mac and uses your Obsidian notes as its memory.

### Meetings
- Detects calls in Teams, Zoom, Google Meet, Slack and other apps, and offers to record them (or records automatically, per app).
- Recording is crash-safe: audio is written as it comes in, safety copies are kept, and a recording survives a crash or quit.
- A live transcript as people speak, with speaker names that can be renamed and merged.
- Captures slides when someone shares their screen.
- A summary after each call, outcome first, from templates: decisions, action items with dates, slide sections and your own notes merged in. Ask for a rewrite in other words.
- **My notes** while recording, kept beside the transcript.
- A library with folders and day groups, search, Export, Trash, and an inspector for Transcript, Slides and Speakers (⌥⌘I).
- Import from Yogurt, Granola, Markdown or text files and subtitle files (.vtt, .srt).
- Ask questions about a meeting, with sources. AI apps can read meetings through Mindora's MCP tools.
- Notes go to your Obsidian vault without overwriting anything you wrote.
- Milestones: M1.1–M1.9.

### Dictation
- Hold or tap a key (Right ⌥ by default), speak, and Mindora types it where your cursor is.
- Cleanup and writing styles per app. Command mode changes selected text ("make this shorter").
- A dictionary that learns your words, and voice notes.
- **Mixed** is the default language: English, Hindi, Hinglish and Gujlish. Indic speech comes out in Roman letters, never Devanagari, even when the model is slow.
- Milestones: M2.1–M2.3.

### Autocomplete
- Suggests the rest of your sentence as you type, in nearly any app: grey text at the cursor, or a small pill when the cursor can't be found.
- Tab takes a word and ` takes it all. No key hints are shown, since you learn the keys quickly.
- Click the Mindora mark on the pill for **Turn off for 5 min** or **Turn off in <app>**. Turn an app back on in Context → Apps.
- Spelling fixes, with Learn Spelling.
- Select text for its synonyms (one word) or Rewrite, Casual, Formal, Shorter and Fix (more). This runs on local models, and the selection never leaves your Mac.
- Personalization learns your word choices from your own typing, encrypted on this Mac. The pane shows what it learned.
- Emoji after a colon (":fire"), a battery saver, statistics, and Labs (alternatives).
- Rules for apps and websites. Never in password managers, banking apps or private browser windows.
- Pauses while Cotypist runs, so the two never fight over Tab.
- Milestones: M3.1–M3.13, R1–R5b.

### Assistant & Agents
- **Assistant:** chat with a local agent that can use your Mac: files, apps, Reminders, Calendar, Contacts, Mail drafts, Messages, WhatsApp, Shortcuts and more.
  - Risky actions ask first, with Allow Once, For This Session, Always Allow and Deny.
  - Most actions can be undone.
  - **Chat history:** New Chat (⌘N), and a Chats list grouped by day that you can open and delete. Follow-ups remember the conversation, and its caution: an answer that read outside content still asks before risky steps.
- **Agents:** conductor, researcher, scribe, operator and meeting analyst, plus your own profiles; agents can hand work to each other.
  - **Memory:** a profile, facts and a review list for anything sensitive.
  - **Knowledge:** search over your notes, transcripts and documents, with citations.
- **Connections:** MCP servers; coding agents (Claude Code, Codex, OpenCode, Gemini, Hermes) for coding work; skills; schedules (times, after a meeting, new files); a local OpenAI-compatible gateway.
- **Voice:** ask Mindora with a key and it answers aloud in a few sentences. **"Hey Mindora"** is off by default, and hears its name more reliably in this build.
- Milestones: M4.1–M4.7, M5.1–M5.3, F1, A1, A2.

### Notch & Pill
- The notch shows what's happening: recording, dictation, captions, notices and call prompts.
- Hover for the hub: **Meeting**, **Home** and **Shelf**.
  - **Meeting:** Ask anything or take a quick note while recording.
  - **Home:** now playing from any app (16:9 artwork, seek, visualizer), today's calendar and the camera.
  - **Shelf:** files dropped on the notch, which you can ask about.
- The hub's tabs are Liquid Glass. Press and hold to lift a glass bubble and drag it between tabs.
- **Styles:** Black to glass, Black or Tinted glass.
  - **Liquid Glass:** clear glass at the rim and frosted in the middle. Set to On, Off in Low Power Mode (the default) or Off.
- On Macs without a notch, or when another notch app runs, the pill is used instead. Live Activities in the menu bar are an option.
- Optional: battery level, volume and brightness levels in place of macOS's overlay, and two-finger swipes.
- ⌃⌥M opens or closes the hub from anywhere.
- Milestones: M0.6, M1.8, N1, N2, D1–D9.

### Context & Knowledge
- One place for what Mindora may see and use. It has its own section, with the vault inside it.
- **Apps & Websites:** one table: suggestions on or off per app, always the card, remembering typing, and what happens when a call starts.
- Sources, knowledge index, memory, and your Obsidian vault settings.
- Milestones: C1, M0.4, M4.3, M4.4.

### Models
- A model for each job (summaries, chat, dictation cleanup, autocomplete, voice answers), chosen automatically or by you.
- Works with Ollama and LM Studio, and downloads speech and autocomplete models when they're needed.
- **Local only** by default. Cloud models are used only if you add a key and allow them; keys are kept in the Keychain.
- Milestones: M0.3, M1.9, Q3.

### Privacy & Power
- Everything runs on this Mac by default. Typing history and dictation history are encrypted.
- Selected text and suggestions are never logged. Mindora's overlays, notch and hub are hidden from screen sharing and recordings.
- Built to run all day:
  - near-zero idle CPU;
  - animations slow down on battery and stop in Low Power Mode;
  - Hey Mindora and autocomplete save power when it's short.
- Milestones: Q1–Q6, D5.

### App
- **Main window:** Meetings, Dictation, Autocomplete, Assistant, Context, Models, Agents, Notch and Settings (⌘1–⌘9), with Activity Monitor-style Liquid Glass tabs.
- **Settings:** one searchable Settings (⌘,), and a menu bar menu with the pause switch and waiting approvals.
- **Command line:** the `mindora` terminal app (chat, status, meetings, voice) and a local API for scripts. Control from scripts is off until you allow it.
- **First run:** a short intro, then Setup.
- Milestones: M0.5, UI1–UI7, D1–D10.

### Also new in this release

#### Home and statistics
- **Home** (⌘0) is the new front door: a card for each feature (meeting detection, dictation, autocomplete, Hey Mindora, the notch, the Assistant) with its switch, what it's doing now, and a click to its page.
- **Power** on Home: Automatic follows your Mac (Low Power Mode, battery, charge); High runs at full power whatever the Mac's power plan; Low always saves power. Heat and Reduce Motion still count.
- **Memory** on Home and in the sidebar: the models in memory with Unload, and **Auto unload**: off keeps autocomplete's and Ollama's models loaded until you unload them.
- **Statistics** replaces Today, under Context, with its views as toolbar tabs.

#### Meetings
- The list is a folder tree: folders open and close, meetings sit inside them, sorted newest first or by name (folders always by name).
- Search at the top, focused when you open Meetings; new and delete folder, sort and Trash at the bottom.
- Shift-click and ⌘-click select several meetings; drag them into a folder, out of one, or right-click to move or trash them. A click on empty space clears the selection.

#### Notch
- **Media player:** the visualizer's bars, a soft tint behind the player and the seek bar can take the album art's colours (Notch › Media player; all on).
- **The Notch section follows Notch or Pill:** the toolbar's choice shows that place's settings and the ones both share. The pill has its own style (Black to glass, Black, Tinted glass), and each page has Show Demo (the notch's right under its preview). Volume and brightness, and gestures, pause while the pill is in use.
- The Pill page has its own preview, with the pill opening as it does on screen.
- Fixed: dragging a window past the top of the screen opened the notch's Shelf. Only a real drag of files opens it now.
- A switch for the hub's camera preview button.
- The hub's Ask fields have round ends, like the Assistant's.
- **Calendar and Reminders:** choose which calendars and reminder lists the hub shows, with a checkbox each, grouped by account. The hub's day now lists all-day events such as birthdays and holidays, each event in its calendar's colour. Meetings are still noticed from every calendar.

#### Dictation and autocomplete
- Each dictation is also copied to the clipboard, in case the app you were in couldn't take it (never from password fields; Dictation → Also copy each dictation).
- The suggestion shows the whole word you're typing: what you typed in grey, the rest in full.

#### Window, notch and menu bar
- The sidebar floats as a rounded glass panel, with the models card at its foot; the ⌘ numbers show in tooltips.
- The notch and hub use a plain blur and plain buttons, the same whether or not Mindora has the keyboard.
- The menu bar menu leads with what's happening (a recording, the engine down), then what's waiting for you, the keys, and autocomplete's pause with the minutes left.
- Dialogs show the Mindora mark; error messages say what happened, what's safe and what to do.
- Welcome has Later beside each permission, and Help → Show Welcome… opens it again.
- The Notch section has its on/off switch in the toolbar; Show hub became **Show Demo** at the foot of the page.
- **Acknowledgments** in Settings › General and the About window: Mindora's licence (GPL-3.0 or later, no warranty) and every open-source part inside the app with its copyright and licence, plus the full notices.

#### Updates
- Mindora updates itself. Settings › General › Updates: check automatically, download and install automatically (installed when Mindora quits, never during a recording), and the **update channel**: Stable or Beta. **Check for Updates…** is also in the Mindora menu and the menu bar menu. Every update is signed, so only real Mindora releases install.

#### Notch
- The visualizer's bars follow the music. While the hub is open and a track plays, Mindora listens to only that app's sound and turns it into four levels, bass to treble, timed to what comes out of your speakers. It needs system audio recording, which macOS asks for the first time you record a call; until then the bars only move. macOS shows its recording indicator while the bars listen. Safari's sound can't be told apart from other apps', so in Safari the bars only move. Notch settings → Bars follow the sound turns it off.

### Known issues
- **Not notarized yet.** macOS blocks the first open: go to System Settings → Privacy & Security and click **Open Anyway**.
- **Summaries and the Assistant need a model.** Install Ollama or LM Studio, or add a cloud key in Settings → Models. Without one, transcripts, dictation and autocomplete still work.
- **Models download on first use.** The speech and autocomplete models download the first time you use those features, so the first dictation, recording or suggestion takes a while.
- **Apple Silicon and macOS 27 or later only.**

