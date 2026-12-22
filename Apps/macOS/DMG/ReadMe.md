# Read Me First

**Mindora 1.5.0 Beta 1**

Mindora is a private assistant that lives in your Mac's notch. It writes up your meetings, types what you say, finishes your sentences, and answers questions. It runs on your Mac.

## You'll need
- A Mac with Apple Silicon (M1 or later)
- macOS 27 or later

## Install
Drag **Mindora** onto the **Applications** folder in this window.

## Open it the first time
Mindora isn't notarized by Apple yet, so macOS blocks it the first time you open it. That's expected, and you only do this once:

1. Open **Mindora** from Applications. macOS says it can't verify the app: click **Done**.
2. Open **System Settings → Privacy & Security**.
3. Scroll down to the message about Mindora and click **Open Anyway**.
4. Confirm with **Open Anyway** again (and your password if asked).

If that doesn't work, run this in Terminal, then open Mindora again:

```
xattr -dr com.apple.quarantine /Applications/Mindora.app
```

## What happens next
A short intro plays. Press **Esc** to skip it. Then **Setup** walks you through picking features and allowing what they need. You can skip any step and change everything later.

## What it asks for, and why
- **Microphone:** meetings and dictation hear you.
- **Accessibility:** dictation types into your apps, autocomplete reads the field you're typing in, and meetings read speaker names.
- **Input Monitoring:** autocomplete's Tab and ` keys, if Accessibility alone isn't enough.
- **Screen and system audio recording:** asked only the first time you record a call, to hear the other people and capture shared slides.

## What downloads, and when
Nothing until a feature needs it, then once, in the background:
- **Speech models,** for meetings and dictation: about 1.4 GB, the first time you record or dictate.
- **The autocomplete model,** picked for your Mac: about 3.4 GB on most Macs with 12 GB of memory or more, 4.6 GB on a Pro or Max chip with 24 GB or more, and 1.3–2 GB on smaller Macs.

The first recording, dictation or suggestion waits for its download, so give it a minute.

## Summaries and the Assistant
These need a language model. Either:
- install **Ollama** (free, ollama.com), and Mindora recommends a model in **Settings → Models**; or
- add a cloud key in **Settings → Models**.

**Local only** is the default, so nothing goes to the cloud unless you choose to. Without either, transcripts, dictation and autocomplete still work.

## Privacy
Everything stays on your Mac: recordings, transcripts, what you type and what you say. Mindora's notch and overlays are hidden from screen sharing and recordings.

## Try these
- **Right ⌥:** hold it and speak to dictate (change it in Dictation)
- **Tab:** take the next word of a suggestion; **`** takes it all
- **⌘R:** record a meeting
- **⌃⌥M:** open or close the notch hub, or just hover over the notch

## Updates
Mindora updates itself. **Settings → General → Updates** lets you choose **Stable** or **Beta**, and check now.

## Feedback
Found a bug, or love something? Open an issue at **github.com/ShubhamGajjar/mindora/issues**.

Thanks for trying Mindora.
