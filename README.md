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
ditto ./RemoteAgent ~/.local/bin/RemoteAgent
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
token-usage settings polling all both default
token-usage refresh
token-usage settings language zh-CN
token-usage pricing refresh
token-usage watch
```

In **Settings → Polling**, both token usage and account quota default to 15 minutes. Set intervals per CLI or apply both intervals to all CLIs at once. Enter 0.25–1,440 minutes. Both `4.5` and `4"30` mean 4 minutes and 30 seconds. Use the refresh buttons for an immediate check, even when automatic polling is off. In Terminal, use `settings polling` with `all` and `usage`, `quota`, or `both` to change intervals in bulk, `refresh` to run both checks immediately, and `watch` to run continuous checks.

### Portable Terminal and SSH

Download `Clis-Token-Usage-server.zip` on Linux or Windows. The portable edition supports x64 and ARM64 with Python 3.9+ available for the target architecture. On Apple silicon macOS 26 or later, use the native Terminal archive for the shared desktop data store.

- Linux runs `./install.sh`.
- Windows runs `.\install.ps1` in PowerShell.

Both installers provide `token-usage` and a compatibility `token-usage-agent` launcher. Run `token-usage help` or `token-usage help COMMAND` for reports, accounts, plans, settings, import/export, pricing, updates, and SSH management.

The macOS app reads aliases and included files from your OpenSSH config. In **Settings → Remote Hosts**, select a host and install, or use the native Terminal commands below. On a verified SSH connection, the client transfers the included portable runtime and runs it in the SSH user's home. The remote user needs Python 3.9+ and read access to the CLI logs. Use your operating system's normal OpenSSH host verification and sign-in before adding a host.

```sh
token-usage remote discover
token-usage remote add build-host
token-usage remote deploy build-host
token-usage remote scan
```

Remote records keep their machine identity. [Portable and SSH installation](remote/README.md)

## Usage sources

- **Codex** reads session rollouts and archived transcripts, including Zstandard archives. **Claude Code** reads project transcripts and deduplicates repeated assistant message usage.
- **Grok** reads Grok Build CLI usage ledgers and legacy CLI session updates. **Antigravity** reads conversation databases and transcripts from the desktop app, CLI, and IDE. Legacy encrypted conversations without a transcript do not expose token counts.
- **OpenCode** reads V1 and V2 SQLite and legacy JSON history, with message deduplication across format migrations. **ZCode** reads local SQLite usage and retained request logs. **Kimi CLI** reads session wire logs. Older Kimi versions may report counts without a model ID.
- **Cursor** indexes locally saved IDE conversations, including archived conversations, and reads desktop and CLI token telemetry when Cursor reports it. Cursor account usage is also available as a day/model breakdown after authorization. Capture headless CLI results or import Cursor Enterprise telemetry for exact per-conversation usage when native history lacks counts. [Cursor usage guide](docs/cursor-usage.md)

```sh
agent -p --output-format stream-json "Summarize this repository" |
  token-usage capture cursor
```

You can import structured Cursor or Grok reports from the app or with `token-usage import FILE --provider cursor`. Both editions can import and export canonical JSON. Each exported usage record has `provider`, `conversationID`, `eventID`, `tokens`, and any available model, timestamp, project, or host metadata. Canonical JSON Lines is accepted as an import format.

## Dashboard and account quotas

Overall shows token activity, composition, provider cards, and costs by model. The model list starts with the three most recently used models. Expand it to see the rest. Select a CLI in the Overview toolbar to see its cache hit rate, hourly usage, and costs. Switch the chart to Day for daily totals. Click the Input, Output, Cache, or Reasoning legend buttons to show or hide those series.

Click a date in the activity calendar for its hourly usage and provider totals. Conversation history groups parent sessions and their subagents by project and host. Open a session to inspect member IDs and usage. The recent sessions table shows the last activity, project, model, events, input, output, and total tokens. In Terminal, use `sessions --json` for member IDs and `sessions --session ID` to inspect a session or agent.

The dark theme uses the VS Code Dark Modern palette. **Settings → Appearance** switches the bundled provider logos between original colors and monochrome. The Terminal equivalent is `token-usage settings logo-style official|monochrome`.

Open **Customize layout** in the Overview toolbar or **Settings → Layout**. Turn on the custom layout to show, hide, or reorder sections and choose the column layout and spacing. The all-CLI view and individual CLI views have separate layouts. Turning off customization restores the standard view and keeps your saved layouts.

The menu bar shows account usage in compact or detailed views, with used percentages and reset times by default. Select Remaining to highlight available allowance instead. Expand a provider to see each reported window. Settings lets you change provider order, visible providers, the menu bar label, and the default quota view. Cache hit rate is cached input divided by measured input over requests that report both counts.

Counts use reported request telemetry. **Input** includes ordinary input, cache hits, and cache writes. **Cache miss** is input minus cache hits, so it includes any newly written cache tokens. **Cache tokens** combines reported cache reads and writes. **Cache write** and **Reasoning** are component counts. A dash means unavailable and `+` indicates an aggregate with incomplete telemetry.

Estimates use current standard USD API prices per million tokens from the official pricing pages for OpenAI, Anthropic, xAI, Google Gemini, Cursor, Z.ai, and Moonshot AI. The app tracks which rates were successfully retrieved and retains prior successful results if a page becomes unavailable. Each request uses its model and applicable input tier, and cache read/write prices where the source publishes them. Estimates omit subscription charges, taxes, tool fees, storage fees, and usage missing price inputs. Where a cache-write lifetime is unspecified, the estimate uses the standard shorter write tier.

**Sources & Quota** shows detected executables and available quota windows and reset times. The app uses existing signed-in CLI sessions for supported native probes. Some providers require a usage credential in the process environment. See [Account quota setup](docs/account-quotas.md) for the exact variables and the supported fallbacks.

## Account profiles and coding plans

Open **Settings → Accounts** to use the system login or create a managed profile for supported CLIs. Select Account or API Key when the CLI offers both methods. Choose an active profile for quota checks and new sessions started with `token-usage account run`. Existing sessions retain their original login. Antigravity also supports a Gemini API key or Google Cloud Application Default Credentials.

Use the plan cards for OpenCode Go or Black, Kimi Membership, GLM Coding Plan, and MiniMax. Kimi reports its rolling five-hour window, shared monthly credits, and legacy weekly quota according to the membership and credentials used. API keys and optional console cookies stay in a private local credential directory and are omitted from usage exports. [Kimi Membership](https://www.kimi.ai/membership/pricing) · [Account and plan setup](docs/account-quotas.md)

```sh
token-usage account add codex Work
token-usage account login codex Work
token-usage account use codex Work
token-usage account run codex -- resume
token-usage plan configure glm --region global --key
token-usage plan check kimi
```

Local history and settings are stored in `~/Library/Application Support/CLI Token Usage`. The app reads CLI source logs without modifying them. Its usage history stores token counts and identifying metadata.

## Updates and building

The desktop app checks public GitHub Releases at launch and every 12 hours. **Settings → App updates** lets you disable automatic installation or select **Check for updates** and **Install and relaunch**. The updater verifies the signed archive and replaces the installed bundle before relaunching. The refreshed app also updates its installed Terminal command.

Use `token-usage updates check` or `token-usage updates install` in Terminal. The install command updates the desktop app when present, or updates the standalone command at `~/.local/bin/token-usage`. The GitHub updater was introduced in v1.1.0. An installation of v1.0.0 needs a one-time upgrade to v1.1.0.

The portable Terminal can also install signed public GitHub updates with OpenSSL 3 available on PATH. An optional HTTPS manifest containing `version`, `url`, and optional `notes` can also provide custom release notices.

On Apple silicon with Xcode 26 or later:

```sh
swift test
./Scripts/package.sh
```

The release archives, manifest, and SHA-256 checksums are generated in `dist/`. For a distributable automatic update, run `RELEASE_REQUIRE_SIGNATURE=1 ./Scripts/package.sh` with the release key. Publish all edition archives together with their `.zip.sig` sidecars. [Release signing instructions](docs/release-signing.md)

The CLI integration and polling settings were informed by [Orca's open-source usage tracking](https://orca.dev/docs/agents/usage-tracking).
