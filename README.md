# Codex Usage Widget for macOS

See your weekly OpenAI Codex quota, reset time and tokens per minute on your desktop. Click the OpenAI symbol to switch from token rate to active chats and spawned agents.

[**Download v2.1.0 for Apple silicon**](https://github.com/EcruandIndigo/codex-usage-widget/releases/download/v2.1.0/Codex-Usage-2.1.0-macOS-arm64.zip) · [Checksums](https://github.com/EcruandIndigo/codex-usage-widget/releases/download/v2.1.0/SHA256SUMS.txt) · [Release notes](https://github.com/EcruandIndigo/codex-usage-widget/releases/tag/v2.1.0)

**Requires macOS 14 or later.** This build has an ad hoc signature. Apple has not notarized it. You can also [build from source](#build-and-test).

| Token rate | Active agents |
|---|---|
| ![Outrun widget showing weekly quota, reset and a one-minute token average](.github/tokens.png) | ![Outrun widget showing active chats and agents](.github/agents.png) |

Both screenshots use sample data.

## Use the widget

1. Quit any running copy of Codex Usage. Unzip the download and move **Codex Usage.app** into Applications.
2. Sign in to Codex in the ChatGPT desktop app to see your weekly allowance. Open **Codex Usage**.
3. Choose a one-minute, one-hour or 24-hour average. Click the OpenAI symbol to see how many agents are working.

The signed-in Codex app server supplies the weekly quota and reset time. The token meter reads local session events. A burst of local activity can change the rate without telling you exactly how much weekly quota remains.

## Build and test

Run `MACOSX_DEPLOYMENT_TARGET=14.0 ./build.zsh` in a logged-in Mac desktop session with the Xcode command line tools. The script builds the app in a new folder and runs the meter and AppKit tests. It verifies the ad hoc signature and prints the app path. Quit the old copy before launching a new build.

## Local data

The account panel needs the Codex executable bundled with ChatGPT. An unavailable account leaves local readings independent. The app reads local Codex thread metadata, writer locks and usage events. It stores response IDs, counts, timestamps and file positions under `~/Library/Application Support/HCOS/Codex Usage`. Keep that directory and the Codex session files out of Git.

## How the meter handles rewritten files

The meter remembers the file identity, observed size, modification time, change time and last complete line. An unchanged file needs no content read or database write. A same-length rewrite with a changed timestamp triggers a replay, including when a writer restores the modification time. Previously recorded response IDs still count only once. A partial final line waits for a newline.

The first launch after upgrading indexes available files once, keeping the old cursor table, lifetime baseline and response history. Replacing the app with the previous build leaves its original table available. Quit the running copy before switching builds.

The meter assumes growth is an append. A rewrite followed by an append between samples, or a filesystem that reports both timestamps unchanged, can hide an earlier edit. The tests cover an in-place middle edit across restart, restored modification time, unchanged polls, rotation, truncation and partial lines.

---

**Related tools** · [Codex Quality of Life](https://github.com/EcruandIndigo/codex-quality-of-life) · [Maximum Effort](https://github.com/EcruandIndigo/maximum-effort) · [All six projects](https://github.com/EcruandIndigo#readme)
