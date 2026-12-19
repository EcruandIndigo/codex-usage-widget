# Codex Usage for macOS

Codex Outrun is a desktop widget for macOS 14 and later. It shows the weekly quota and reset time returned by the signed-in Codex app server. The local meter averages tokens per minute over one minute, one hour or one day. Click the OpenAI symbol to switch to active chats and spawned agents.

## Build and test

Run `./build.zsh` from this directory in a logged-in macOS desktop session with the Xcode command line tools. The script compiles the widget, runs the meter and AppKit tests, verifies the ad hoc signature and prints the new app path. It leaves an existing installation untouched. Running two copies against one meter is unsupported.

The account panel needs the Codex executable bundled with ChatGPT. An unavailable account leaves local readings independent. The app reads local Codex thread metadata, writer locks and usage events. It stores response IDs, counts, timestamps and file positions under `~/Library/Application Support/HCOS/Codex Usage`. Keep that directory and the Codex session files out of Git.

## How the meter handles rewritten files

The meter remembers the file identity, observed size, modification time, change time and last complete line. An unchanged file needs no content read or database write. A same-length rewrite with a changed timestamp triggers a replay, including when a writer restores the modification time. Previously recorded response IDs still count only once. A partial final line waits for a newline.

The first launch after upgrading indexes available files once, keeping the old cursor table, lifetime baseline and response history. Replacing the app with the previous build leaves its original table available. Quit the running copy before switching builds.

The meter assumes growth is an append. A rewrite followed by an append between samples, or a filesystem that reports both timestamps unchanged, can hide an earlier edit. The tests cover an in-place middle edit across restart, restored modification time, unchanged polls, rotation, truncation and partial lines.
