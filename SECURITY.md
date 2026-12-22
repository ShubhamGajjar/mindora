# Security policy

Mindora records meetings, hears dictation, reads what you type for autocomplete and can act on your Mac through its agent. Security problems in it can expose private data, so please report them privately.

## Reporting a vulnerability

Please don't open a public issue, pull request or discussion for a security problem.

- **Preferred:** use GitHub's private vulnerability reporting. Open the repository's **Security** tab and choose **Report a vulnerability**.
- **Or email:** [contact email to be added by the maintainer]

Please include:

- what the problem is and what an attacker could do with it;
- the Mindora version (Settings or the About window shows it, for example `1.5.0 Beta 1 (3)`) and your macOS version;
- steps to reproduce, or a proof of concept;
- any settings it depends on (for example whether "Let AI apps make changes" or the model gateway is on).

Don't include real meeting recordings, transcripts or other personal data. Made-up data is enough.

What happens next:

- We aim to acknowledge your report within 7 days.
- We'll keep you updated, agree on a disclosure date with you, and credit you in the release notes unless you'd rather not be named.
- This is a volunteer project, so there is no bug bounty.

## Supported versions

| Version | Security fixes |
|---|---|
| The latest stable release | Yes |
| The latest beta (or release candidate) | Yes |
| Anything older | No: please update first |

## In scope

- **Local data handling.** The database, recordings, transcripts, summaries and typing and dictation history in `~/Library/Application Support/Mindora/`; the encryption of typing and dictation history; what Mindora writes to your Obsidian vault; data that ends up in logs, crash output or temporary files.
- **The local socket API** (`run/mindora.sock`, JSON-RPC): who can connect, and whether its permission gates (control from scripts, the terminal agent) can be bypassed.
- **The MCP server** (over the socket and `mindora mcp`): reading meetings, notes or memory without permission, or making changes while "Let AI apps make changes" is off.
- **The model gateway** on 127.0.0.1: access from other machines, from web pages (DNS rebinding, cross-origin requests) or without its key.
- **The agent and its tools:** prompt injection that leads to actions without the approval its risk class needs, file access outside the allowed folders, escapes from the shell sandbox, undo that doesn't undo.
- **Permissions:** misuse of the microphone, system audio, screen recording, accessibility, input monitoring, camera, contacts, calendar or reminders; reading secure text fields or private browser windows; overlays that show up in screen sharing.
- **Secrets:** cloud API keys and tokens, which belong in the Keychain only.
- **Updates:** anything that could make the updater install an unsigned or tampered build.
- **Network:** any data sent somewhere the user didn't choose, including to a cloud model while routing is Local only.

## Out of scope

- Problems that need an attacker who already runs code as your macOS user or has admin rights, unless Mindora makes it notably worse.
- Vulnerabilities in macOS, Xcode, or in third-party components with no Mindora-specific impact. Report those upstream. We'd still like to hear if Mindora uses one in an unsafe way.
- The behaviour, content or licence of AI models you download or connect, and of cloud model providers.
- Builds you signed or changed yourself.
