# Mindora

A private, local-first assistant for the Mac: meeting notes, dictation, autocomplete and a voice and chat assistant whose memory is your Obsidian vault.

https://github.com/user-attachments/assets/163951d4-250b-4c8c-8318-22200d9057e2



**Invisible on your screen shares.** The notch and its hub, the pill, dictation's overlay, autocomplete's suggestions and selection toolbar, and the intro are left out of screen captures: screenshots, screen recordings and screen sharing don't show them. On a call, people see what you share, never Mindora; a screenshot of your screen doesn't catch it either. (macOS's `NSWindow.sharingType = .none`, set on every Mindora overlay.)

Mindora is in beta. Versions follow `MAJOR.MINOR.PATCH`, with `-beta.N` and `-rc.N` while testing; changes are in [CHANGELOG.md](CHANGELOG.md).

## Install

Mindora needs a Mac with Apple Silicon and macOS 27 or later. Three ways, all free:

**One line in Terminal** (no approval step):

```sh
curl -fsSL https://raw.githubusercontent.com/ShubhamGajjar/mindora/main/scripts/install.sh | sh
```

Add `-s -- --beta` after `sh` for betas. [The script](scripts/install.sh) is short: it downloads the release, checks its checksum and that it's signed by Mindora's own certificate, and puts it in Applications.

**Homebrew:**

```sh
brew install --cask shubhamgajjar/mindora/mindora        # stable
brew install --cask shubhamgajjar/mindora/mindora@beta   # betas
```

**Download:** the DMG from [Releases](https://github.com/ShubhamGajjar/mindora/releases); drag Mindora to Applications.

**The first time you open it** (Homebrew and the download): Mindora is signed with its own certificate rather than one from Apple, so macOS blocks it once. Open **System Settings › Privacy & Security** and click **Open Anyway**. Or run `xattr -dr com.apple.quarantine /Applications/Mindora.app`.

After that, Mindora updates itself (Settings › General › Updates, where you choose Stable or Beta), and your permissions stay granted across updates.

## Build and run

You need:

- a Mac with Apple Silicon, on macOS 27 or later;
- Xcode 27 or later, in `/Applications`;
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`;
- Rust, for the `mindora` terminal UI and its tests: from [rustup.rs](https://rustup.rs), or `brew install rustup` (make finds Homebrew's copy even when it isn't on your `PATH`).

Then, from the repository folder:

```sh
make bootstrap   # check the toolchain and say what's missing
make test        # import lint, package tests, terminal UI tests, app self-test
make run         # build Release, install in ~/Applications, launch the menu-bar app
```

`make` alone lists every task. `make test-core` runs only the package tests and is the fastest check. `make install-tui` installs the `mindora` terminal UI in `~/.local/bin`.

You don't need an Apple developer account. Without one, builds are signed ad hoc. That works, but macOS treats each rebuild as a new app, so it asks for the microphone, accessibility and other permissions again after every rebuild. To keep them, sign with your own Apple Development certificate: create `Apps/macOS/Config/Local.xcconfig` (it is git-ignored) with `MINDORA_CODE_SIGN_IDENTITY = Apple Development` and `MINDORA_DEVELOPMENT_TEAM = <your team ID>`. See [CONTRIBUTING.md](CONTRIBUTING.md) for details.

Run Mindora from `~/Applications` (`make run` puts it there). Started from a terminal, macOS gives the permissions to the terminal app instead.

## Main window

Mindora is a menu-bar app (`LSUIElement`). The main window is a SwiftUI `Window` scene (`MainWindowView.windowID`) that opens at launch and from **Open Mindora** in the menu-bar window. While it's open Mindora becomes a regular app (Dock icon and menus, so ⌘1–⌘9, ⌘F and ⌘R work) and goes back to menu-bar only when it closes.

Meetings, Vault, Notch, Models, Agents and Settings are built; Dictation, Autocomplete and Assistant show what's coming. Meetings shows your real meetings.

### Where things live

| Path | What |
|---|---|
| `Sources/MindoraCore/MeetingLibrary/` | The storage-free model the screens show: `MeetingOverview`, `MeetingDetail`, `TranscriptLine`, `CapturedSlide`, `MeetingActionItem`, `LiveMeeting`; `MeetingQuery` (search, app filter, sort); `TranscriptTimeline` (slides inline in the transcript, slide-to-line lookup); `MeetingStore`, the protocol the window reads through; `StoredMeetingLibrary` and `MeetingLibraryMapping` (the real library over `Store`, the notes and `MeetingAsk`); `SampleMeetingStore` and `SampleMeetings` (previews and tests); Markdown export |
| `Sources/MindoraUI/MainWindow/` | `MainWindowView` (`NavigationSplitView`: sidebar, status card, placeholders; a transparent title bar, as each screen draws its own header), `MainWindowModel` (sections, `AssistantStatus`), `MainWindowCommands` (menus and shortcuts), `WindowChrome` (the type scale, the screen header with its capsule buttons, chips and cards), `SidebarIcons`, `AboutView` with the wordmark |
| `Sources/MindoraUI/MainWindow/Sections/` | `MainWindowServices` (what the sections read and change) and the Models, Vault, Notch, Agents and Settings sections |
| `Sources/MindoraUI/Meetings/` | `LiveMeetingStore` (the app's `MeetingStore`), `MeetingLibraryModel` and `MeetingDetailModel` (`@Observable`, talk only to a `MeetingStore`), the library, the meeting detail, the live recording view, the glass Ask composer and its answer card |
| `Sources/MindoraUI/Brand/` | Brand colours (`Resources/Brand.xcassets`), the main window's `Palette` (surface, text, cards, speakers; light, dark and Increase Contrast), `MindoraMark` (the icon's SVG layers as `Shape`s, with its states) and the small SVG path parser it uses |
| `Apps/macOS/App/Assets.xcassets` | The app's AccentColor (brand blue) |

The app makes one `MainWindowModel(store: LiveMeetingStore(library: StoredMeetingLibrary(service:router:), recorder: meetings))` in `Apps/macOS/App/MindoraApp.swift`. Previews and UI tests use `SampleMeetingStore`.

### How Meetings reads the real pipeline

The views and their models never see storage, only `MeetingStore`. `LiveMeetingStore` (MindoraUI) implements it:

- **Library and detail** come from `StoredMeetingLibrary` (MindoraCore), which reads `Store` through `MeetingService`. `MeetingLibraryMapping` turns rows into screen values: the title (yours or the calendar's, then the summary's, then "Teams call"); the app (a browser call counts as Meet, anything else is `.other` with its own name); participants from the calendar attendees and the named people who spoke, then You; `Me` lines as You; slides as first shown, with the vault's `Meetings/_assets/<id>/` copy as the image when it's there, else the file in the meeting's folder; the summary, template sections, decisions, action items (owner, due) and your notes; another app's summary (or a reply that ignored the format) as Markdown; and the note itself, for Open in Obsidian (`obsidian://open?path=…`), Share and Export. The Trash and the recording in progress are left out. Search matches titles, apps and people, plus transcripts through the FTS5 index.
- **Action items**: the tick is `ActionItem.done` in the stored summary; `MeetingService.setActionItem(_:done:of:)` saves it and re-renders the note, so its line reads `- [x]`. A summary you edited in the note keeps your text, as every re-render does.
- **Recording**: Record, Pause and Stop call the menu's `MeetingModel`, the same controller the menu, the notch and the MCP tools use, so they always agree. `LiveMeetingStore` follows it with `Observations` and sends `.live` with the live transcript (the line still being spoken as a caption), the paused state and the slides captured so far.
- **Changes**: `.libraryChanged` fires on every committed change to the `meeting` and `slide` tables (a GRDB `DatabaseRegionObservation`): saved, summarized, renamed, trashed, restored, imported, a slide captured. An open meeting reloads too.
- **Ask about this meeting**: `MeetingAsk.answer` scoped to that meeting, through the app's `ModelRouter` (Local-only routing applies; the meeting goes to a cloud model only when `meetings.allowCloud` is on). The answer card shows the cited sources; clicking one jumps to that moment.

### The other sections

They run on the app's real services, passed as `MainWindowServices` (built by `AppServices.windowServices()` in `Apps/macOS/App/AppServices+MainWindow.swift`): the same `ConfigStore`, `ModelRouter`, `Store`, `ShellModel` and `NotchController` as the menu and the Settings window, so a change in either shows in both. Meetings never sees them.

- **Status card**: the routing mode as the router enforces it (Local only, Auto, or Manual with a pinned model; there's no "ask first" mode), the model chats go to, and the memory Ollama (`/api/ps`) and LM Studio (`/api/v1/models`) say their loaded models take, against the Mac's memory. Local servers are checked every 15 seconds; the cloud only when model settings change. Click it for Models.
- **Models**: what's in use now, which model does which job, then Settings → Models (routing, local servers, cloud keys, models on this Mac, usage).
- **Vault**: Settings → Vault, plus counts of meeting notes, people, templates, chats, Inbox files and slides and recordings, from file names only (`VaultInventory`).
- **Notch**: placement and why, whether Boring Notch is running, Preview the Hub, now playing, upcoming events, the shelf and a camera mirror test.
- **Agents**: Mindora's MCP server (the `claude mcp add` line, its tools, "Let AI apps make changes"), the Yogurt import (check, then queue), and ACP agents, coming.
- **Settings**: the Settings window's panes in the window.

## Contributing

Contributions are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) first: it covers the build, the coding rules, privacy expectations and the sign-off every commit needs. Please follow the [Code of Conduct](CODE_OF_CONDUCT.md). To report a security problem, see [SECURITY.md](SECURITY.md); please don't open a public issue for it.

## Licence

Mindora is free software, licensed under the GNU General Public License, version 3 or (at your option) any later version (GPL-3.0-or-later). See [LICENSE](LICENSE).

You may use, study, change and share it. If you distribute Mindora or a changed version, you must do so under the same licence and make the source available.

Mindora includes third-party components under their own licences, all compatible with the GPL. They are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). AI models are not part of Mindora: it downloads them when a feature needs them, and each comes with its own licence and terms.

Mindora is an independent project. It is not affiliated with or endorsed by Microsoft, Zoom, Google, Slack, Obsidian, Ollama, LM Studio, Granola, Yogurt, Cotypist, FluidVoice or Boring Notch. Their names appear only to say what Mindora works with, imports from or steps aside for.
