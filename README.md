# Callgrep

**Like `grep`, for your calls. Turn client calls into work in your codebase.**

Callgrep is a macOS menu bar app that records your calls, transcribes them with
speaker labels, and lets coding tools such as Claude Code, Cursor and Antigravity
read and search them through MCP.

![Recording a call with Callgrep, tagging the client and opening the transcript](docs/demo.gif)

Decisions and bug reports often come up on a call and never reach the code. With
Callgrep you can ask your coding tool, "Read the bookmarks from my latest
Acme call and turn the bugs into tasks."

It works with Google Meet and Teams in a browser, the Teams and Zoom desktop
apps, or anything else that plays audio on your Mac.

> **Status: early (v0.2).** Recording, transcription, the search index and
> opening a call in Claude Code have worked on short test calls on one Mac. Long
> calls, the call prompt, auto-stop and bookmarks have had little or no real use.
> Try it on a test call before you rely on it.

> **Get consent before you record.** Recording laws vary by place, and some
> require everyone on the call to agree. The app doesn't tell other people that
> they are being recorded. Getting any consent you need is up to you.

## Features

- **Built-in MCP server:** every AI tool you connect, such as Claude Code, Cursor or Antigravity, can read and search the same calls, transcripts and bookmarks. They can ask to delete a call, but only you can confirm it.
- **Continue in Claude Code:** when a transcript is ready, a card lets you start a new Claude Code session with the call, or add it to an existing one. Each client can have its own project folder.
- **Automatic search index:** each new transcript is embedded and indexed when transcription finishes, with nothing to run by hand. With the free local model, search works by meaning and the embedding is done on your Mac. The model starts only when it's needed, then shuts down.
- **Separate tracks:** records the screen, call audio and your mic.
- **Call prompt:** asks "Record this call?" when a call app or browser starts using the mic, and can stop when the call ends.
- **Transcripts:** labels your mic with your name and the call audio as the other side. Some engines can also tell several remote speakers apart.
- **Bookmarks:** marks a moment during a call, with an optional label (Bug, Feature, Decision, To-do, Question) or note.
- **Client tags:** guessed from the meeting window or calendar title. If nothing matches, the app asks when the call ends. The **Clients** menu lists each client's calls and project folder.
- **Clear feedback:** shows when recording starts or can't start, warns you if the mic or call audio is silent, and notifies you when a recording is saved.
- **Crash protection:** saves the video in pieces every 10 seconds, and finishes the recording before the app quits or the Mac shuts down.
- **Open at login:** optional, so it can notice calls after a restart.
- **Retention:** can move old recordings to the Trash. Off by default.

| Default shortcut | Action |
|---|---|
| **⌃⌥⌘R** | Start or stop recording |
| **⌃⌥⌘B** | Bookmark this moment while recording |

Change both in **Settings > Shortcuts & Calls**.

## Requirements

- macOS 15 (Sequoia) or later
- Xcode 16 or later
- `/usr/bin/python3`, version 3.9 or later, which comes with Xcode. The helpers use only the standard library.
- One of the [transcription engines](#transcription) below, if you want transcripts

## Build and install

```bash
git clone https://github.com/DilshadZm/callgrep.git
cd callgrep
./build.sh --install
```

This builds the app, puts it in `/Applications` and opens it. Without `--install`
it only builds `build/Callgrep.app`.

Run the **.app**, not `swift run`. Otherwise macOS gives the permissions to
Terminal.

To install a newer build, quit the app and run the same command again. It
replaces the old copy.

To work in Xcode instead:

```bash
brew install xcodegen
xcodegen generate
open Callgrep.xcodeproj
```

### First launch

A short setup window explains what the app does, asks for permissions, installs whatever transcription and
search still need, connects your AI tool, and shows how to record your first call. To open it again, choose **Set Up
Callgrep** in the menu. The sections below cover the same steps by hand.

### Permissions

1. Click the menu bar icon and choose **Start Recording**. Allow **Screen & System Audio Recording** in System Settings > Privacy & Security, then quit and reopen the app.
2. Start recording again and allow **Microphone**.
3. macOS may ask for **Calendars**. This is only used to read the current meeting's title, and you can say no.
4. macOS asks to send **Notifications** after your first recording. If you say no, the app shows its own small panel instead.
5. If you save an API key, macOS may ask to let `security` read it from the Keychain. Choose **Always Allow** if you want the helpers to use it without asking again.

The default build is ad-hoc signed, so macOS may forget the Screen Recording
permission after a rebuild. To reset it:

```bash
tccutil reset ScreenCapture com.raynoxis.callrecorder
```

Signing with your own certificate avoids this:

```bash
SIGN_IDENTITY="Apple Development: Your Name (TEAMID)" ./build.sh
```

## Transcription

Transcription starts after each recording by default. Choose an engine in
**Settings > Transcription**.

| Engine | Where it runs | Separates remote speakers | What it needs |
|---|---|---|---|
| **whisper.cpp** (default) | On your Mac | No, labels them "Them" | Homebrew package and a model file |
| **WhisperX** | On your Mac | Yes, with a Hugging Face token | Python package |
| **AssemblyAI** | **Cloud: uploads your mic and call audio** | Yes | API key; paid by audio length |
| **Sarvam** (Malayalam calls only) | **Cloud: uploads your mic and call audio** | Yes | API key; paid by audio length |

### whisper.cpp

The default model, large-v3-turbo, understands many languages and is about 575 MB:

```bash
brew install whisper-cpp
mkdir -p ~/Library/Application\ Support/CallRecorder/models
curl -L -o ~/Library/Application\ Support/CallRecorder/models/ggml-large-v3-turbo-q5_0.bin \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin
```

You can pick a larger or smaller model in **Settings > Transcription**. Check
important details against the recording, because every model makes mistakes.

### WhisperX

```bash
pip install whisperx
```

The `whisperx` command must be in `/opt/homebrew/bin`, `/usr/local/bin` or
`/usr/bin`, or on the `PATH` the app sees.

To separate remote speakers, accept the terms for
`pyannote/speaker-diarization-3.1` and `pyannote/segmentation-3.0` on Hugging
Face, then save your token in Settings. The first run downloads the models.

### AssemblyAI

Save your API key in Settings. It is stored in your Keychain.

### Sarvam, for Malayalam

The Whisper models did badly on Malayalam in our tests, even with the language
set. [Sarvam](https://www.sarvam.ai) did much better on a call that mixed
Malayalam and English. It is off by default, and calls in other languages are
never sent to it automatically.

Save your API key in **Settings > Transcription**. Then either:

- Turn on **Use Sarvam when the call language is Malayalam**. Every call is sent
  to Sarvam while **Call Language** in the menu is Malayalam, so change it back
  for other calls.
- Pick a finished call in the menu and choose **Transcribe with Sarvam**. The app
  shows the likely cost and asks first.

Your mic and the call are mixed into one track, so you pay for the call once
(about ₹35 an hour plus tax in December 2026). The app works out which lines are
yours from the moments when the call audio is quiet. Calls can be up to two hours
long. Sarvam may keep uploaded audio until you set a data policy in your Sarvam
workspace settings.

### Transcribe a recording by hand

```bash
python3 tools/transcribe.py --recording "~/Movies/Call Recordings/Call 2026-01-15 at 10.30.15.mov"
```

This uses whisper.cpp unless you pass `--engine whisperx`, `--engine assemblyai`
or `--engine sarvam`. Those read `HF_TOKEN`, `ASSEMBLYAI_API_KEY` and
`SARVAM_API_KEY` from the environment when you run them by hand. Add `--language en` (or another code) if
automatic language detection gets it wrong.

Headphones give the best transcripts. With speakers, your mic also picks up the
other side. The app removes those repeated words from your lines and keeps them
under `removed_echo` in the `.json` file. You can turn this off in
**Settings > Transcription**.

## Search

After each transcript is written, the app adds it to a local search index. The
transcript itself isn't changed. Choose a provider in **Settings > Search & AI Tools**.

| Provider | Sends transcript text off your Mac? | Setup |
|---|---|---|
| **Automatic** (default) | No, with a local Ollama | Uses the built-in local model if it's installed, then Ollama if it's running, otherwise Basic |
| **Built-in local model** | No | `llama.cpp` and one model file (below) |
| **Ollama** | No, with a local Ollama | `brew install ollama`, `ollama serve`, `ollama pull nomic-embed-text` |
| **Basic** | No | None. Matches words, not meaning |
| **OpenAI** | **Yes** | API key; uses `text-embedding-3-small` |
| **Voyage AI** | **Yes** | API key; uses `voyage-3.5` |
| **Gemini** | **Yes** | API key; uses `gemini-embedding-001` |

### Built-in local model

This is the recommended setup. It uses Qwen3-Embedding-0.6B, a multilingual model
of about 640 MB:

```bash
brew install llama.cpp
mkdir -p ~/Library/Application\ Support/CallRecorder/models
curl -L -o ~/Library/Application\ Support/CallRecorder/models/Qwen3-Embedding-0.6B-Q8_0.gguf \
  https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/main/Qwen3-Embedding-0.6B-Q8_0.gguf
```

There is no background service to manage. The app starts the model when a new
transcript is indexed or a tool searches by meaning, and stops it straight after.

### Other providers

Cloud providers also receive your search queries. Changing the provider
re-indexes every call the next time the index updates.

```bash
python3 tools/call_index.py status
python3 tools/call_index.py index
python3 tools/call_index.py search "what did we agree about the invoice?"
python3 tools/call_index.py reindex
```

## Connect a coding tool (MCP)

The coding tool you connect can read your transcripts. If it uses a cloud model,
the text it reads is sent to that model's provider, even when transcription and
search run on your Mac.

The easiest way is **Settings > Search & AI Tools** in the app: pick your tool and
click **Connect**. The setup window offers the same step. To set it up by hand instead:

**Claude Code**, for all projects:

```bash
claude mcp add --scope user callgrep -- /usr/bin/python3 "/Applications/Callgrep.app/Contents/Resources/mcp_server.py"
```

**Antigravity CLI**, which has replaced Gemini CLI for many users:

```bash
agy mcp add callgrep /usr/bin/python3 "/Applications/Callgrep.app/Contents/Resources/mcp_server.py"
```

**Gemini CLI**, if you still use it:

```bash
gemini mcp add --scope user callgrep /usr/bin/python3 "/Applications/Callgrep.app/Contents/Resources/mcp_server.py"
```

**Codex**:

```bash
codex mcp add callgrep -- /usr/bin/python3 "/Applications/Callgrep.app/Contents/Resources/mcp_server.py"
```

**Cursor**: add the JSON below to `~/.cursor/mcp.json`.

**Antigravity IDE**: open MCP Servers > Manage MCP Servers > View raw config, and add
it to `~/.gemini/config/mcp_config.json`.

```json
{
  "mcpServers": {
    "callgrep": {
      "command": "/usr/bin/python3",
      "args": ["/Applications/Callgrep.app/Contents/Resources/mcp_server.py"]
    }
  }
}
```

| Tool | What it does |
|---|---|
| `list_calls` | Lists calls, newest first |
| `list_clients` | Lists client tags and how many calls each has |
| `get_transcript` | Reads one transcript |
| `get_bookmarks` | Reads bookmarks with the transcript around them |
| `search_calls` | Searches with the provider chosen above |
| `search_transcripts` | Finds lines containing exact words |
| `request_delete_call` | Asks you to delete a call |
| `delete_request_status` | Checks your answer |

### Continue a call in Claude Code

When a transcript is ready, a card appears with these choices. They are also in
**Recent Calls** in the menu.

- **New Session** opens Claude Code in the client's project folder with a request already typed in: a summary, decisions, action items and a plan.
- **Add to Session > Latest in This Project** opens the most recent session in that folder. Press ⌘V to paste the request.
- **Add to Session > Choose…** opens Claude Code's session list. Pick one, then press ⌘V.

Nothing is sent until you press Return, so you can edit the request or change the
model first. If Claude Code is new on your Mac, New Session also needs ⌘V until
you have sent it one message.

To change the model without losing the request, press Ctrl+S to set it aside,
use `/model`, then press Ctrl+S again to bring it back.

The app asks for the project folder the first time and remembers it for that
client. This needs the `claude` command. Once you send the request, the
transcript goes to the model Claude Code uses. Close a session in other windows before you add a call to it.

### Deletes need your confirmation

The MCP server has no tool that deletes a call. `request_delete_call` makes the
app show a prompt that lists every file. Only **Move to Trash** removes the call
and its search entries; **Keep** declines.

- The app must be running for you to answer.
- `latest` isn't accepted as a call to delete.
- Requests older than an hour expire.
- A call that is still recording can't be deleted.

## Files and privacy

Recordings are saved to `~/Movies/Call Recordings/` unless you change the folder:

| File | Contents |
|---|---|
| `Call <date> at <time>.mov` | Screen, with call audio on track 1 and your mic on track 2 |
| `… - call audio.m4a`, `… - my mic.m4a` | Each audio source, used for transcription |
| `….transcript.md`, `….transcript.json` | Transcript with times, speakers and bookmarks |
| `….meta.json` | Client tag, meeting title and bookmarks |
| `….transcribe.log` | Transcription log |

Settings for the helpers, the models and the search index (`index.sqlite`) are in
`~/Library/Application Support/CallRecorder/` (the app's first name). API keys saved in Settings go in
your Keychain.

Retention is off by default. When you turn it on, it moves recordings made by the
app to the Trash once they are older than the limit you set (90 days by default).
Other files in the folder are left alone.

## Known limitations

- **Transcripts** contain mistakes, sometimes in names, dates and "can" or "can't". Check anything important against the recording.
- **Browser calls:** the app can't tell which tab is using the mic, so any site that uses it can trigger the prompt.
- **Meeting names:** only the front tab's title is visible, and Meet often shows just a code. The calendar is a better source for client tags.
- **Auto-stop** waits about 12 seconds after the call app releases the mic. It only applies to recordings started from the prompt.
- **After a crash,** the video file should survive, but its separate audio files may not, so that call may not be transcribed.
- **Long calls** haven't been checked for audio and video drift.
- **Bookmark times** can be a second or two off.
- **Shortcuts** can be refused if another app already uses them. The menu tells you when that happens.
- **AssemblyAI, WhisperX, Ollama and the cloud embedding providers** haven't been tested with real calls. Sarvam has been tried on two short recordings.

## Development

```bash
swift test                    # app logic
python3 Tests/test_tools.py   # Python helpers, using stand-ins for whisper.cpp and the cloud APIs
log stream --predicate 'process == "Callgrep"'   # app logs
```

`build.sh` copies the Python helpers into the app, so rebuild and reinstall after
changing anything in `tools/`.

```
Sources/Callgrep/
  CallgrepApp.swift          menu bar menu
  SettingsView.swift             settings window
  RecorderModel.swift            state, settings, start/stop, permissions
  RecorderModel+Features.swift   shortcuts, detection, bookmarks, tags, transcription, deletes, retention
  RecorderModel+Feedback.swift   notices, notifications, warnings, crash recovery, open at login
  Onboarding.swift               first-launch setup window
  SetupCheck.swift               finds and installs missing tools and models
  TranscriptWindow.swift         reading a transcript in the app
  ClaudeHandoff.swift            the card after a call, and opening Claude Code
  AppDelegate.swift              saving before quit, notification clicks
  CaptureEngine.swift            ScreenCaptureKit stream
  AudioHealth.swift              silent mic and call audio detection
  RecordingWriter.swift          video, two audio tracks and .m4a files
  MeetingDetector.swift          mic-in-use detection and calendar lookup
  GlobalHotKey.swift             system-wide shortcuts
  Panels.swift                   floating prompts
  Support.swift                  Keychain, files and running the Python helpers
tools/
  transcribe.py                  transcription engines and speaker labels
  call_index.py                  embeddings, SQLite index and search
  mcp_server.py                  MCP server (stdio)
Tests/
  CallgrepTests/             Swift tests
  test_tools.py                  Python tests
Resources/                       Info.plist and entitlements
build.sh                         builds and signs the app
project.yml                      XcodeGen project
```

## License

[MIT](LICENSE)
