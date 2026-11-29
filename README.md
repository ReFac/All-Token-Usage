# All-Token-Usage

[简体中文](README.zh-CN.md)

All Token Usage is a local macOS dashboard and Terminal tool for tracking AI tool token usage by conversation and model. The desktop and Terminal editions share the same usage history, settings, prices, and SSH hosts. The interface defaults to English and also supports Simplified Chinese.

## Install

Download the installer or archive for your platform from [GitHub Releases](https://github.com/ReFac/All-Token-Usage/releases/latest).

- **Windows and Ubuntu desktop**. One Electron application for x64 and ARM64 on Windows and Ubuntu 24.04 or later. The installer includes the shared Terminal collector. [Installation guide](desktop/README.md).
- **Native macOS desktop and Terminal**. Apple silicon with macOS 26 or later. The desktop app includes WidgetKit widgets.
- **Portable Terminal and SSH collector**. [Install on Windows, Linux, or macOS](remote/README.md).

### Desktop

1. Extract `All-Token-Usage-macOS-arm64.zip`.
2. Move **All Token Usage.app** to **Applications** and open it.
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

Use the **Host** selector in **Data Sources**, **Accounts**, or **Polling Frequency** to view this computer, an SSH host, or all hosts. Those settings pages share a saved selection. Remote rows show the settings reported by their collector. In **All hosts**, an account with a matching provider identity appears once, using the local report first when available. Choose another reporting host on the account row to save that preference.

## Menu, widgets and models

Choose **Plans** or **Tokens** at the top of the menu. Plans shows tracked accounts and reset times. The status label can show today's or lifetime estimated cost. Tokens displays configurable summaries, a calendar, a trend curve and the model breakdown. Hover over a calendar cell to see the date and exact reported tokens. **Settings → Layout → Activity calendar span** sets the menu calendar and the All Time activity calendar in Overview to 3–12 months, with 5 months by default. Under All Time, the Overview daily token chart displays the last 30 days. Drag to reorder providers in the menu under Custom order. Sources and Overview share a separate order.

In **Models → Columns**, choose any of the available token, cache, cost and activity columns. Click the same heading three times to cycle through descending, ascending and the original order. Use **Period → Custom** to set an exact interval.

In **Settings → General → Appearance**, choose Follow System, Light or Dark separately for the main window, menu and widgets. Each also has an independent Standard or Liquid Glass material. Right-click the Mac desktop and select **Edit Widgets → All Token Usage** to add Token Totals, Activity Calendar, Usage Overview, Top Models or Account Quota. Right-click an added widget to change its host, theme and material. WidgetKit uses the app’s last reading for its selected host. The menu bar has its own remembered host choices for Plans and Tokens.

The current macOS release uses ad hoc signing. The system registered the widget extension during testing, but its five layouts have not been verified in the desktop gallery. On systems that omit the extension from the gallery, a Developer ID–signed build is needed for further verification.

**Sources** shows detected tools and manual additions. Enable the full catalog to search all 51 entries. Remove and restore actions remember your choice. Use a path override to read a supported alternate installation. [Supported tools, input formats and limits](remote/SOURCE_FORMATS.md)

```sh
token-usage sources --all --search kiro --cached
token-usage sources add hermes /absolute/path/to/state.db
token-usage sources remove hermes
token-usage sources restore hermes
token-usage models --from 2026-10-01 --until 2026-11-01 --sort cacheHitRate --descending
token-usage settings model-columns name,input,cacheHitRate,cost
token-usage settings activity-calendar 5
token-usage settings surface-theme menu dark
token-usage settings surface menu glass
token-usage settings menu-tab tokens
token-usage settings menu-token-sections cards,heatmap,trend,models
token-usage account quotas codex --cached
```

An eligible Codex account can redeem a banked reset with `token-usage account reset codex default` or the Plans menu. Both interfaces ask for two confirmations. The official CLI reports eligibility and the current number of credits. [Codex reset details](https://help.openai.com/en/articles/20001498-how-resets-work-in-codex)

## Usage sources

- **Codex** reads session rollouts and archived transcripts, including Zstandard archives. **Claude Code** reads project transcripts and deduplicates repeated assistant message usage.
- **Grok** reads Grok Build CLI usage ledgers and legacy CLI session updates. **Antigravity** reads conversation databases and transcripts from the desktop app, CLI, and IDE. Legacy encrypted conversations without a transcript do not expose token counts.
- **OpenCode** reads V1 and V2 SQLite and legacy JSON history, with message deduplication across format migrations. **ZCode** reads local SQLite usage and retained request logs. **KIMI** reads session wire logs. Older Kimi versions may report counts without a model ID.
- **Cursor** indexes locally saved IDE conversations, including archived conversations, and reads desktop and CLI token telemetry when Cursor reports it. Cursor account usage is also available as a day/model breakdown after authorization. Capture headless CLI results or import Cursor Enterprise telemetry for exact per-conversation usage when native history lacks counts. [Cursor usage guide](docs/cursor-usage.md)

```sh
agent -p --output-format stream-json "Summarize this repository" |
  token-usage capture cursor
```

You can import structured Cursor or Grok reports from the app or with `token-usage import FILE --provider cursor`. Both editions can import and export canonical JSON. Each exported usage record has `provider`, `conversationID`, `eventID`, `tokens`, and any available model, timestamp, project, or host metadata. Canonical JSON Lines is accepted as an import format.

## Dashboard and account quotas

Overall and individual CLI overviews show token activity, cache hit rate, estimated costs by model, and the remaining allowance for tracked local plans. Model costs start with the three most recently used models. Expand the list to see the rest. In Models, sort by tokens, cost, cache hit rate, name, or last use in either direction. In Terminal, use `token-usage models --sort cost --descending`.

Token charts start with daily totals. Switch to Hour or click a date in the activity calendar to inspect its hourly distribution. Click Input, Output, Cache, or Reasoning to toggle a series. Select a project to open its full conversation history on that host across all dates. Each root conversation appears once and includes the agents with measured token usage. A coordinator can provide the title even when only its children recorded tokens. Open a conversation for agent IDs, model costs, and cache hit rate. Terminal provides the same groups with `sessions --json` and `sessions --session ID`.

The dark theme uses the VS Code Dark Modern palette. **Settings → Appearance** switches the bundled provider logos between original colors and monochrome. The Terminal equivalent is `token-usage settings logo-style official|monochrome`.

Open **Customize layout** in the Overview toolbar or **Settings → Layout**. Turn on the custom layout to show, hide, or reorder sections and choose the column layout and spacing. The all-CLI view and individual CLI views have separate layouts. Turning off customization restores the standard view and keeps your saved layouts.

The compact and detailed menu bar views show tracked accounts with a reported quota. Select a provider to open its quota windows on the left and inspect remaining allowance and reset times. The menu highlights the used percentage. By default it shows the active five-hour limit when the provider reports one. Choose **Settings → Menu Bar → Preferred quota window** to prioritize other limits, or run `token-usage settings quota-window other`. Use `fiveHour` to restore the default. In the dashboard’s Coding plan quota card, choose Used or Remaining to change the emphasis in both the dashboard and Sources. **Settings → Menu Bar** controls plan visibility, providers, order, and the status label. To toggle the plan list in Terminal use `token-usage settings menu-quota on|off`. The menu follows the logo style in Appearance. Cache hit rate is the sum of cache hits divided by the sum of inputs for requests reporting both counts.

Counts use reported request telemetry. **Input** includes ordinary input, cache hits, and cache writes. **Cache miss** is input minus cache hits, so it includes any newly written cache tokens. **Cache tokens** combines reported cache reads and writes. **Cache write** and **Reasoning** are component counts. A dash means unavailable and `+` indicates an aggregate with incomplete telemetry.

Estimates use current standard USD API prices per million tokens from the official pricing pages for OpenAI, Anthropic, xAI, Google Gemini, Cursor, Z.ai, MiniMax, and Moonshot AI. The app tracks which rates were successfully retrieved and retains prior successful results if a page becomes unavailable. Each request uses its model and applicable input tier, and cache read/write prices where the source publishes them. Estimates omit subscription charges, taxes, tool fees, storage fees, and usage missing price inputs. Where a cache-write lifetime is unspecified, the estimate uses the standard shorter write tier.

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

If you have **CLIs Token Usage.app**, use the same updater to upgrade to **All Token Usage.app**. The renamed app opens with your existing history and settings.

Use `token-usage updates check` or `token-usage updates install` in Terminal. The install command updates the desktop app when present, or updates the standalone command at `~/.local/bin/token-usage`. The GitHub updater was introduced in v1.1.0. An installation of v1.0.0 needs a one-time upgrade to v1.1.0.

The portable Terminal can also install signed public GitHub updates with OpenSSL 3 available on PATH. An optional HTTPS manifest containing `version`, `url`, and optional `notes` can also provide custom release notices.

On Apple silicon with Xcode 26 or later:

```sh
swift test
./Scripts/package.sh
```

The release archives, manifest, and SHA-256 checksums are generated in `dist/`. For a distributable automatic update, run `RELEASE_REQUIRE_SIGNATURE=1 ./Scripts/package.sh` with the release key. Publish all edition archives together with their `.zip.sig` sidecars. [Release signing instructions](docs/release-signing.md)

The CLI integration and polling settings were informed by [Orca's open-source usage tracking](https://orca.dev/docs/agents/usage-tracking).
