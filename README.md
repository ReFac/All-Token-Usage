# Clis-Token-Usage

[简体中文](README.zh-CN.md)

A local macOS dashboard and Terminal tool for tracking AI CLI token usage by conversation and model. The desktop and Terminal editions share the same usage history, settings, prices, and SSH hosts. The interface defaults to English and also supports Simplified Chinese. Choose Light, Dark, or Match macOS in Appearance.

## Install

Download the archive for your edition from [GitHub Releases](https://github.com/ReFac/Clis-Token-Usage/releases/latest). The desktop and Terminal editions require macOS 26 or later on Apple silicon.

### Desktop

1. Extract `Clis-Token-Usage-macOS-arm64.zip`.
2. Move **CLIs Token Usage.app** to **Applications** and open it.
3. On first launch, the app installs `token-usage` in `~/.local/bin`. Invoke it as `~/.local/bin/token-usage` or add `~/.local/bin` to your shell's PATH.

The desktop app continues polling after its window closes. Settings has independent switches for the menu bar and Dock icons. Open the app from Applications to bring back its window. The release uses ad hoc signing. If macOS asks you to approve the app, use **System Settings → Privacy & Security → Open Anyway** after verifying the archive against the release checksum.

### Terminal

Extract `Clis-Token-Usage-terminal-macOS-arm64.zip` and run these commands from the extracted file's directory.

```sh
mkdir -p ~/.local/bin
install -m 755 ./token-usage ~/.local/bin/token-usage
~/.local/bin/token-usage help
```

Examples when `~/.local/bin` is on your PATH:

```sh
token-usage overview --days 7
token-usage sessions --provider codex --json
token-usage models --provider claude
token-usage accounts
token-usage settings polling codex usage 0.5
token-usage settings polling codex quota '4"30'
token-usage settings language zh-CN
token-usage pricing refresh
token-usage watch
```

In **Settings → Polling** or with the `settings polling` command, set independent token and account-quota intervals for each CLI. The defaults are 1 minute for tokens and 5 minutes for quotas. Enter 0.25–1,440 minutes or disable either interval with `off`. Both `4.5` and `4"30` mean 4 minutes and 30 seconds. Use the desktop refresh button or `token-usage scan` for an immediate check. Use `token-usage watch` for continuous checks in the Terminal edition.

### SSH server

Download `Clis-Token-Usage-server.zip` to the Mac, Linux, or Windows machine running the CLIs. Extract it and run the system-specific installer in the extracted directory. The agent requires Python 3.9 or later.

- macOS and Linux run `./install.sh`.
- Windows runs `.\install.ps1` in PowerShell.

Install as the SSH account that owns the CLI history. Configure OpenSSH key authentication and verify the host key before adding the host. The server binary must be on the PATH of a non-interactive SSH login.

```sh
ssh build-host token-usage-agent scan --provider codex
token-usage remote add build-host
token-usage remote scan
```

You can also add an existing SSH alias or a `user@host` destination in **Settings → SSH Hosts**. Host aliases can use ports and identity files from your OpenSSH config. Remote records retain their machine identity. See the [server installation notes](remote/README.md).

## Usage sources

- **Codex** reads session rollouts and archived transcripts, including Zstandard archives. **Claude Code** reads project transcripts and deduplicates repeated assistant message usage.
- **Grok** reads Grok Build CLI usage ledgers and legacy CLI session updates. **Antigravity** reads conversation databases and transcripts from the desktop app, CLI, and IDE. Legacy encrypted conversations without a transcript do not expose token counts.
- **OpenCode** reads the local SQLite session database or legacy message storage. **ZCode** reads local SQLite usage and retained request logs. **Kimi CLI** reads session wire logs. Older Kimi versions may report counts without a model ID.
- **Cursor** supports structured Cursor CLI results. Ordinary interactive history lacks token counts. Capture a headless session or import compatible Cursor Enterprise telemetry for request-level metering. [Cursor usage guide](docs/cursor-usage.md)

```sh
agent -p --output-format stream-json "Summarize this repository" |
  token-usage capture cursor
```

You can import structured Cursor or Grok reports from the app or with `token-usage import FILE --provider cursor`. Both editions can import and export canonical JSON. Each exported usage record has `provider`, `conversationID`, `eventID`, `tokens`, and any available model, timestamp, project, or host metadata. Canonical JSON Lines is accepted as an import format.

## Dashboard and account quotas

Overall shows token activity, composition, provider cards, and costs by model. The model list starts with the three most recently used models. Expand it to see the rest. Select a CLI in the Overview toolbar to get daily usage and costs for that CLI. Click the Input, Output, Cache, or Reasoning legend buttons to show or hide those series.

The menu bar shows account usage in compact or detailed views, with used or remaining percentages and reset times. Expand a provider to see every reported window, such as a five-hour window, a weekly allowance, or the available Cursor plan buckets.

Counts use reported request telemetry. **Input** includes ordinary input, cache hits, and cache writes. **Cache miss** is input minus cache hits, so it includes any newly written cache tokens. **Cache tokens** combines reported cache reads and writes. **Cache write** and **Reasoning** are component counts. A dash means unavailable and `+` indicates an aggregate with incomplete telemetry.

Estimates use current standard USD API prices per million tokens from the official pricing pages for OpenAI, Anthropic, xAI, Google Gemini, Cursor, Z.ai, and Moonshot AI. The app tracks which rates were successfully retrieved and retains prior successful results if a page becomes unavailable. Each request uses its model and applicable input tier, and cache read/write prices where the source publishes them. Estimates omit subscription charges, taxes, tool fees, storage fees, and usage missing price inputs. Where a cache-write lifetime is unspecified, the estimate uses the standard shorter write tier.

**Sources & Quota** shows detected executables and available quota windows and reset times. The app uses existing signed-in CLI sessions for supported native probes. Some providers require a usage credential in the process environment. See [Account quota setup](docs/account-quotas.md) for the exact variables and the supported fallbacks.

Local history and settings are stored in `~/Library/Application Support/CLI Token Usage`. The app reads CLI source logs without modifying them. Its usage history stores token counts and identifying metadata.

## Updates and building

The desktop app checks public GitHub Releases at launch and every 12 hours. **Settings → App updates** lets you disable automatic installation or select **Check for updates** and **Install and relaunch**. The updater verifies the signed archive and replaces the installed bundle before relaunching. The refreshed app also updates its installed Terminal command.

Use `token-usage updates check` or `token-usage updates install` in Terminal. The install command updates the desktop app when present, or updates the standalone command at `~/.local/bin/token-usage`. The GitHub updater was introduced in v1.1.0. An installation of v1.0.0 needs a one-time upgrade to v1.1.0.

An optional HTTPS manifest containing `version`, `url`, and optional `notes` can also provide custom release notices.

On Apple silicon with Xcode 26 or later:

```sh
swift test
./Scripts/package.sh
```

The release archives, manifest, and SHA-256 checksums are generated in `dist/`. For a distributable automatic update, run `RELEASE_REQUIRE_SIGNATURE=1 ./Scripts/package.sh` with the release key. Publish both macOS archives together with their `.zip.sig` sidecars. [Release signing instructions](docs/release-signing.md)

The CLI integration and polling settings were informed by [Orca's open-source usage tracking](https://orca.dev/docs/agents/usage-tracking).
