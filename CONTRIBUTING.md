# Contributing to Mindora

Thanks for helping. This file covers how to build Mindora, the rules the code follows, what we expect around privacy and licences, and how to send a change.

For anything bigger than a small fix, open an issue first and describe what you want to do. That saves you from building something that won't fit.

## Build

### Requirements

- A Mac with Apple Silicon, on macOS 27 or later.
- Xcode 27 or later, in `/Applications`. You don't need to point `xcode-select` at it: `make` finds Xcode itself.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`.
- Rust, for the `mindora` terminal UI in `tui/` and its tests: from [rustup.rs](https://rustup.rs) or `brew install rustup`.

### Commands

Run these from the repository folder. `make` alone lists every task.

| Command | What it does |
|---|---|
| `make bootstrap` | Checks Xcode, Swift, XcodeGen and signing, and says how to fix what's missing. |
| `make test` | Everything: the import lint, `swift test`, `cargo test` for the terminal UI, and the app's self-test (a real round trip to its engine helper). |
| `make test-core` | `swift test` only. Fast, no app bundle. |
| `make build` | Generates the Xcode project from `Apps/macOS/project.yml` and builds Debug. |
| `make run` | Builds Release, installs it in `~/Applications` and launches it. |
| `make install-tui` | Builds the terminal UI and installs `mindora` in `~/.local/bin`. |
| `make lint` | Checks that MindoraCore imports only the allowed modules. |

Never edit `Apps/macOS/Mindora.xcodeproj` or the generated `Info.plist` files: they are rebuilt from `Apps/macOS/project.yml` and `Apps/macOS/Config/Mindora.xcconfig`. Change those, then run `make gen` (or any `make build`).

### Signing

You don't need an Apple developer account or the maintainer's signing setup.

- By default, builds are signed ad hoc (`MINDORA_CODE_SIGN_IDENTITY = -` in `Apps/macOS/Config/Mindora.xcconfig`). The app runs normally.
- The catch: macOS ties permissions to the signature, and an ad hoc signature changes with every build. So after each rebuild macOS asks again for the microphone, accessibility, input monitoring and screen recording.
- To avoid that, sign with your own Apple Development certificate. Create `Apps/macOS/Config/Local.xcconfig`. It is personal and git-ignored, so it never gets committed:

  ```
  MINDORA_CODE_SIGN_IDENTITY = Apple Development
  MINDORA_DEVELOPMENT_TEAM = <your 10-character team ID>
  ```

- Never commit `Local.xcconfig`, certificates, provisioning profiles or team IDs.

Run Mindora from `~/Applications` (`make run` puts it there), not from a terminal. Started from a terminal, macOS gives the permission prompts and grants to the terminal app instead.

## How the code is organised

| Path | What |
|---|---|
| `Sources/MindoraCore` | The core logic. Platform-neutral: no AppKit, SwiftUI or other Apple-only frameworks. OS features sit behind protocols in `Platform/`. |
| `Sources/MindoraPlatform` | The macOS implementations of those protocols (audio, accessibility, ScreenCaptureKit, XPC client and so on). |
| `Sources/MindoraEngine` | Code that runs inside the XPC engine helper, such as the llama.cpp autocomplete engine. |
| `Sources/MindoraUI` | SwiftUI and AppKit views. Main actor by default. |
| `Apps/macOS` | The thin app, engine helper and widget targets. `project.yml` is the source of truth. |
| `tui/` | The `mindora` terminal UI and CLI, in Rust. Rust lives only here. |
| `Tests/` | Swift Testing suites, one target per library. |
| `Vendor/` | Third-party code kept as is, with its licence and a `VENDORED.md`. |

## Coding rules

- **Swift 6, strict concurrency.** The package uses the Swift 6 language mode plus the upcoming features listed in `Package.swift` (ExistentialAny, MemberImportVisibility, NonisolatedNonsendingByDefault, InferIsolatedConformances). Import every module a file uses.
- **MindoraCore stays portable.** It may import only the modules in `scripts/check-core-imports.sh`: Foundation, FoundationNetworking, Dispatch, Synchronization, Observation, GRDB and Logging. `make lint` checks this. Add a module only if it also builds on Linux.
- **OS APIs go behind protocols** in `MindoraCore/Platform` and are implemented in MindoraPlatform.
- **Nothing blocks the main actor.** Services are actors. Real-time audio callbacks never await.
- **Local models run in the engine helper**, never in the app process.
- **Durable background work goes through `JobQueue`**, not a bare `Task`.
- **Engine messages** are the Codable types in `EngineProtocol.swift`. Bump `EngineProtocol.version` for any change an older app or helper couldn't decode.
- **Every agent tool declares a risk class.**
- **The user's notes are theirs.** Every change to a vault note goes through `VaultWriter`. Generated text stays inside Mindora's marked regions, and a region the user edited is not rewritten.
- **Tests use Swift Testing** (`import Testing`, `@Test`, `#expect`). Vault tests use fixture vaults in temporary folders, never a real vault. Test data is made up: no real names, meetings, messages or contacts.
- **Rust:** keep `cargo test` passing and run `cargo fmt` on what you change.
- Comments and UI text are plain English, in short sentences.

## Privacy expectations

Mindora records meetings and reads what people type. Contributors must keep it trustworthy.

- **No telemetry.** No analytics, crash reporters or usage pings. The app talks to the network only when the user asks for it: model downloads, update checks, and cloud models the user set up.
- **Local first.** Data stays on the Mac unless the user turns on a cloud model for that job. Local-only routing is the default and must stay the default.
- **Never log user content.** No transcripts, typed or selected text, dictation, suggestions, notes, chat messages, file contents or contact details in logs, traces or error messages. Log lengths, counts, timings and identifiers instead. Where code uses `os.Logger` directly, mark anything that could identify a person `privacy: .private`.
- **Local APIs stay local.** The Unix socket lives in a folder only the user can open. The model gateway listens on 127.0.0.1 only. Changes that widen access, or let other apps make changes, must stay off by default and behind a setting.
- **Secrets go in the Keychain**, never in `config.json`, logs or the repository.
- Mindora's overlays stay hidden from screen sharing and recordings.

## Licences and other people's code

Mindora is GPL-3.0-or-later. By contributing, you agree your contribution is licensed the same way.

- **Never copy or adapt code without checking its licence first.** This includes code from other apps, blog posts, Stack Overflow answers and AI tools.
- MIT, BSD, Apache-2.0, Zlib and similar permissive code may be used. Keep its copyright notice, add it to `THIRD_PARTY_NOTICES.md`, and say in the pull request where it came from.
- GPL-3.0 code (for example FluidVoice, Boring Notch and VoiceInk) may be adapted only with attribution, keeping its licence notices, and only under the GPL-3.0. Ask in the issue before you do it.
- **AGPL code must not be copied or adapted.** That includes Cotabby.
- Code under a non-free, unknown or "reference only" licence must not be copied. If a project has no licence, treat it as all rights reserved.
- New dependencies need a reason in the pull request and a GPL-compatible licence. Add them to `THIRD_PARTY_NOTICES.md`.
- Never add AI models to the repository. Mindora downloads models at runtime.

## Sending a change

1. Fork the repository and create a branch.
2. Make the change, with tests.
3. Run `make test`. It must pass.
4. Commit with a sign-off (see below).
5. Open a pull request. Say what changed and why, how you tested it, and which permissions or data it touches.

Keep pull requests small and focused. Update `README.md` or `CHANGELOG.md` if users will notice the change.

## Sign your commits (DCO)

Mindora uses the [Developer Certificate of Origin](https://developercertificate.org) (DCO) instead of a contributor licence agreement. You keep the copyright to your work. The sign-off says you have the right to submit it under the project's licence.

Add a sign-off to every commit with `git commit -s`. It adds a line like this, with your real name and email:

```
Signed-off-by: Your Name <you@example.com>
```

To sign off commits you already made on your branch: `git rebase --signoff main`, then push again.

The full text of the DCO:

```
Developer Certificate of Origin
Version 1.1

Copyright (C) 2004, 2006 The Linux Foundation and its contributors.

Everyone is permitted to copy and distribute verbatim copies of this
license document, but changing it is not allowed.


Developer's Certificate of Origin 1.1

By making a contribution to this project, I certify that:

(a) The contribution was created in whole or in part by me and I
    have the right to submit it under the open source license
    indicated in the file; or

(b) The contribution is based upon previous work that, to the best
    of my knowledge, is covered under an appropriate open source
    license and I have the right under that license to submit that
    work with modifications, whether created in whole or in part
    by me, under the same open source license (unless I am
    permitted to submit under a different license), as indicated
    in the file; or

(c) The contribution was provided directly to me by some other
    person who certified (a), (b) or (c) and I have not modified
    it.

(d) I understand and agree that this project and the contribution
    are public and that a record of the contribution (including all
    personal information I submit with it, including my sign-off) is
    maintained indefinitely and may be redistributed consistent with
    this project or the open source license(s) involved.
```

## Conduct and security

Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md). Report security problems privately, as described in [SECURITY.md](SECURITY.md), not in a public issue.
