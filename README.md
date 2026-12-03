<div align="center">

<img src="desktop/icons/icon-light.png" alt="All Token Usage" width="96" />

# All-Token-Usage

**English** · [简体中文](./README.zh-CN.md)

**[Download for Mac (Apple silicon)](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-macOS-arm64.zip)** · **[Download for Windows x64 (.exe)](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-windows-x64.exe)** · **[Download for Ubuntu x64 (.deb)](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-ubuntu-x64.deb)**

### Track AI coding token usage, API costs, and account quotas across every CLI and machine

A local-first desktop dashboard, menu bar monitor, **6 native macOS widgets**, and shared Terminal / SSH collector covering **51 AI coding tool & plan entries** across macOS, Windows, and Ubuntu.

[App screenshots](#screenshots) · [Multi-host sync over SSH](#ssh-sync)

</div>

---

<a id="screenshots"></a>

## App screenshots

[![All Token Usage overview showing token totals, estimated costs, cache hit rate, daily usage, and activity](docs/screenshots/dashboard.png)](docs/screenshots/dashboard.png)

The Overview brings token usage, cache hit rate, estimated API costs, and coding plan quotas into one view. Filter by host, CLI, and time range to compare workloads.

<details>
<summary>Conversation history and model breakdown</summary>

<br/>

<a href="docs/screenshots/conversations.png"><img src="docs/screenshots/conversations.png" alt="Conversation history grouped by project with token counts, cache hit rate, estimated cost, and per-model breakdown" /></a>

</details>

### Menu bar and floating sidebar

<p>
  <a href="docs/screenshots/menu-bar.png"><img src="docs/screenshots/menu-bar.png" alt="macOS menu bar Plans and Tokens panels side by side" width="620" /></a>
  <a href="docs/screenshots/sidebar.png"><img src="docs/screenshots/sidebar.png" alt="Floating sidebar showing usage, quota rings and live output speed" width="72" /></a>
</p>

**Plans** shows tracked quotas and reset times. **Tokens** shows usage totals, an activity calendar, and a trend for the last 24 hours, 7 days, or 30 days. Open **Settings → Sidebar** to show or hide individual metrics, choose a screen edge, and set the display and auto-hide behavior.

### macOS widgets

[![Native WidgetKit previews for All Token Usage](docs/screenshots/widgets.png)](docs/screenshots/widgets.png)

Choose from six WidgetKit widgets and configure the host, theme, or material for each instance. The screenshots show the app's native UI and widget previews with demo data.

---

<a id="install"></a>

## ⚡ Quick Start

Download the latest release for your platform.

| Edition | Platform & requirements | Download | Installation |
|---|---|---|---|
| **macOS Desktop** | macOS 26+ on Apple silicon, includes menu bar and 6 widgets | [Download Mac app](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-macOS-arm64.zip) | [Mac app guide](#macos-desktop) |
| **Windows Desktop** | Windows x64 (Intel or AMD) | [Download EXE](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-windows-x64.exe) | [Windows guide](desktop/README.md#install) |
| **Ubuntu Desktop** | Ubuntu 24.04+ x64 (Intel or AMD) | [Download DEB](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-ubuntu-x64.deb) · [AppImage](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-ubuntu-x64.AppImage) | [Ubuntu guide](desktop/README.md#install) |
| **macOS Native Terminal** | macOS 26+ on Apple silicon | [Download Mac CLI](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-terminal-macOS-arm64.zip) | [Terminal guide](#macos-native-terminal) |
| **Portable Terminal & SSH** | Linux or Windows, x64 or ARM64 | [Download portable CLI](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-server.zip) | [Portable guide](remote/README.md) |

For a Windows or Ubuntu ARM64 desktop build, see the [native build instructions](desktop/README.md#build).

### macOS Desktop

1. Extract `All-Token-Usage-macOS-arm64.zip`.
2. Move **All Token Usage.app** to **Applications** and open it.
3. On first launch, the app installs `token-usage` into `~/.local/bin` (invoke as `~/.local/bin/token-usage` or add `~/.local/bin` to your `PATH`).

The desktop app shares its usage history, settings, official prices, and SSH hosts with the Rust Terminal CLI. It continues polling when the main window closes. The Dock icon appears whenever the window is open. In **Settings → General**, choose whether to keep it in the Dock after closing the window. Reopen **All Token Usage.app** from Applications to bring back the main window.

> [!NOTE]
> The current macOS release uses ad-hoc signing. After verifying the archive against `SHA256SUMS.txt`, approve first launch via **System Settings → Privacy & Security → Open Anyway**.

### macOS Native Terminal

Extract `All-Token-Usage-terminal-macOS-arm64.zip` and install the shared binary and remote runtime:

```sh
mkdir -p ~/.local/bin
install -m 755 ./token-usage ~/.local/bin/token-usage
ditto ./RemoteAgent ~/.local/bin/RemoteAgent
~/.local/bin/token-usage help
```

If the archive includes a `bin` directory, set `TOKEN_USAGE_REMOTE_BIN_DIR` to its absolute path to use the bundled SSH workers offline.

### Portable Terminal & SSH

On Linux or Windows, download `All-Token-Usage-server.zip` from Releases. The installer selects the Rust binary for your platform and architecture. The same Rust executable collects usage and reads compressed Codex archives.

- **Linux**: run `./install.sh`
- **Windows (PowerShell)**: run `.\install.ps1`

Both installers set up the Rust `token-usage` binary and the `token-usage-agent` SSH compatibility command. The Windows and Ubuntu desktop packages bundle their collector. See the [Terminal and SSH guide](remote/README.md).

### Essential CLI Commands

```sh
token-usage overview --days 7
token-usage sessions --provider codex --json
token-usage models --from 2026-10-01 --until 2026-11-01 --sort cacheHitRate --descending
token-usage accounts
token-usage account quotas codex --cached
token-usage refresh
token-usage watch
token-usage settings language zh-CN
token-usage pricing refresh
token-usage speed --cached --days 7
```

Save the current host, date range, CLI and project under **Workspaces** in the desktop sidebar. Open **Output token speed** in the same sidebar to view the active-minute average, peak minute and latest recorded hour.

---

## ✨ Features

- 🔌 **51 catalog entries out of the box** — 50 local usage sources plus MiniMax coding plan quota, with automatic discovery, full-catalog search, hide/restore, and custom path overrides
- 🖥️ **Cross-platform desktop & Terminal** — native SwiftUI app + 6 WidgetKit widgets on macOS 26+, unified Electron app on Windows and Ubuntu 24.04+, and a shared `token-usage` CLI
- 🎨 **Independent surface themes & materials** — follow System, Light, or Dark separately for the main window, menu bar, and macOS widgets, each with Standard or Liquid Glass material (dark theme uses the VS Code Dark Modern palette)
- 📊 **Interactive charts & conversation tree** — daily/hourly token charts (toggle Input, Output, Cache, Reasoning), 3–12 month activity calendar, project history, and root conversations with nested subagent/coordinator attribution
- 📐 **Customizable overview layout** — show, hide, reorder sections, and adjust column layout & spacing separately for the All-CLI overview and individual CLI views
- 📈 **Real-time account quotas & coding plans** — tracks quota windows and reset times across **12 quota providers**, with 5-hour vs. other window prioritization, per-CLI polling intervals (0.25–1,440 min), named account profiles (`account run`), and Codex banked reset redemption
- 💰 **Official USD cost engine** — pulls standard per-million-token rates from 11 pricing sources (OpenAI, Anthropic, xAI, Google Gemini, Grok Build, Z.ai, MiniMax, Moonshot AI, DeepSeek, Xiaomi MiMo, and Muse) with cached fallback, tiered input pricing, and cache read/write rates
- 🌐 **Remote SSH multi-host tracking** — discover aliases from OpenSSH config (including `Include` files), deploy the portable collector over SSH, and view per-host or unified **All hosts** reports with deduplicated account identities
- 🔄 **Canonical JSON / JSONL & capture** — pipe legacy Cursor CLI `stream-json` via `token-usage capture cursor`, import Grok Build and OTLP telemetry, and import/export canonical usage records
- 🔒 **Local-first & privacy-focused** — reads CLI files in place, stores usage metrics and conversation metadata, and keeps credentials out of usage exports and SSH collection
- 🔏 **Ed25519-signed self-updates** — automatic or manual GitHub Release updates for desktop and Terminal (`token-usage updates check|install`), including seamless migration from `CLIs Token Usage.app`

---

## 🔌 Supported AI Tools (51 Catalog Entries)

Enable the full catalog in **Sources** or run `token-usage sources --all` to inspect, add, hide, restore, or override paths for all 51 entries. See [remote/SOURCE_FORMATS.md](remote/SOURCE_FORMATS.md) for exact file paths, collection rules, and limitations.

| Category | Tools & Source IDs | Collection Method |
|---|---|---|
| **Session Logs** | **Codex** (`codex`), **AStudio** (`acode`), **Every Code** (`every-code`) | Rollout JSONL under `~/.codex`, `~/.acode`, `~/.code` (including Codex `.zst` archives) |
| | **Claude Code** (`claude`), **CodeBuddy** (`codebuddy`), **WorkBuddy** (`workbuddy`), **WorkBuddy AI** (`workbuddy-ai`) | `projects/**/*.jsonl` transcripts with assistant message deduplication |
| | **Grok Build CLI** (`grok`), **Gemini CLI** (`gemini`) | Grok Build ledgers / `updates.jsonl` / `signals.json`; Gemini `chats/session-*.json` or JSONL |
| | **KIMI** (`kimi`), **Command Code** (`command-code`), **Muse Code** (`muse`) | Kimi `wire.jsonl` (`~/.kimi-code/sessions` / `~/.kimi/sessions`); Command Code & Muse session logs |
| | **OpenClaw** (`openclaw`), **pi** (`pi`), **Dots** (`dots`), **oh-my-pi** (`omp`), **OmO** (`omo`), **Prime Agent** (`prime-agent`), **DeepAI Code** (`deepai`), **MiniMax Code** (`minimax-code`) | Per-turn JSONL session histories (`Dots` split from `pi` via provider marker) |
| | **Craft Agents** (`craft`), **Droid** (`droid`), **Reasonix** (`reasonix`), **Cline CLI v3** (`cline`), **DeepSeek Harness** (`dsh`), **LM Studio** (`lmstudio`) | Workspace sessions, `.settings.json`, telemetry sidecars, `messages.json`, `.jsonl[.zst]`, finalized server logs |
| **Databases & Editors** | **OpenCode** (`opencode`), **Kilo CLI** (`kilo-cli`), **Mimo Code** (`mimo`), **DuMate** (`dumate`) | OpenCode V1/V2 SQLite & legacy JSON; OpenCode-family SQLite stores |
| | **Antigravity** (`antigravity`), **ZCode** (`zcode`), **Kiro** (`kiro`) | Conversation DBs & transcripts (`~/.gemini/antigravity*`, `~/.zcode`, `~/.kiro`) |
| | **Grok Build** (`cursor`) | Local IDE chat index, desktop capture hooks, `token-usage capture cursor`, CSV/OTLP import, & authorized account breakdown ([guide](docs/cursor-usage.md)) |
| | **GitHub Copilot App / CLI** (`copilot`), **GitHub Copilot Chat / Legacy CLI** (`copilot-chat`) | `session-store.db` / `data.db`; local OpenTelemetry file exports (`COPILOT_OTEL_FILE_EXPORTER_PATH`) |
| | **Kilo Code** (`kilocode`), **Roo Code** (`roocode`) | Editor `globalStorage/.../tasks/*/ui_messages.json` |
| | **OpenSquilla** (`opensquilla`), **Hermes Agent** (`hermes`), **Goose** (`goose`), **Devin** (`devin`), **Claude Science** (`claude-science`) | Local SQLite session/frame stores |
| | **Qoder** (`qoder`), **Qoder CN** (`qoder-cn`), **Zed Agent** (`zed`), **Unsloth Studio** (`unsloth`), **AnythingLLM Desktop** (`anythingllm`) | Local SQLite caches & thread stores (Qoder desktop logs also report plan/add-on credits) |
| **Authorized Exports / Opt-In** | **TRAE International** (`trae`), **TRAE Work CN** (`trae-cn`) | Authorized JSON/JSONL exports; optional SQLCipher key (`trae`) or Enterprise Flagship query (`trae-cn`) |
| **Plan Quota Only** | **MiniMax** (`minimax`) | Coding plan quota & reset windows (CLI conversations tracked under `minimax-code`) |

### Opt-in Lifecycle Hooks & Quota Providers

- **Opt-in lifecycle hooks (12)** — `claude`, `codex`, `acode`, `gemini`, `opencode`, `openclaw`, `every-code`, `codebuddy`, `workbuddy`, `workbuddy-ai`, `grok`, `omp`. Manage with `token-usage sources hooks <id> status|enable|disable`; hooks notify the running collector sooner while token counts always come from local logs ([docs/source-integrations.md](docs/source-integrations.md)).
- **Quota & coding plan providers (12)** — `codex`, `claude`, `antigravity`, `grok`, `cursor`, `opencode`, `zcode`, `kimi`, `devin`, `minimax`, `qoder`, `qoder-cn` ([docs/account-quotas.md](docs/account-quotas.md)).

---

## 🏗️ How It Works

```mermaid
flowchart LR
    A["51 Local AI Tools & Plans<br/>Session Logs · SQLite · Telemetry"] -->|read-only scan<br/>optional hooks| B["Local Collector<br/>Shared Rust backend"]
    R["Remote SSH Hosts<br/>OpenSSH Config Discovery"] -->|SSH worker| B
    P["11 Pricing Sources<br/>Cached USD Rates"] --> B
    B --> C[("Shared Local Store<br/>History · Settings · Prices")]
    C --> D["macOS Desktop & Menu Bar<br/>6 WidgetKit Widgets"]
    C --> E["Windows & Ubuntu<br/>Electron Desktop App"]
    C --> F["Terminal CLI<br/>token-usage"]
```

1. **Local & SSH collection** — The Rust worker reads session logs, SQLite databases and local telemetry. Desktop and Terminal use the same worker for local collection, account quotas and SSH hosts.
2. **Token & cache accounting** — **Input** includes ordinary input, cache hits, and cache writes; **Cache miss** = `input − cache hits`; **Cache tokens** combines reported cache reads and writes; **Cache hit rate** = `sum(cache hits) / sum(inputs)` across requests reporting both counts. A dash (`—`) means unavailable, and `+` marks an aggregate with incomplete telemetry.
3. **USD cost estimation** — Estimates apply official standard USD per-million-token rates (with input tiers and cache read/write rates) for OpenAI, Anthropic, xAI, Google Gemini, Grok Build, Z.ai, MiniMax, Moonshot AI, DeepSeek, Xiaomi MiMo, and Muse, retaining prior successful rates if a pricing page is temporarily unreachable. Subscription fees, taxes, tool fees, and unpriced tokens are excluded.
4. **Unified surfaces** — Desktop apps, menu bar, widgets, and Terminal CLI all read and write the same shared store (`~/Library/Application Support/CLI Token Usage` on macOS; `%LOCALAPPDATA%\CLI Token Usage` on Windows).

---

<a id="ssh-sync"></a>

## Multi-host sync over SSH

Track usage from a workstation, build server, or VM in one dashboard. All Token Usage connects with your existing OpenSSH setup. A Rust collector on each host reads the SSH user's CLI history and returns normalized usage records, account quota readings, and source status when available. Those readings are saved in the client's local store and appear alongside its own usage with their host labels.

[![Remote Hosts settings showing OpenSSH alias discovery, collector deployment, and connection status](docs/screenshots/remote-sync.png)](docs/screenshots/remote-sync.png)

### Connect and collect

1. **Verify SSH access.** Connect with your SSH client first, verify the host key, and make sure the account can sign in without an interactive password prompt, such as with a key or SSH agent. Give that account read access to the CLI logs you want to collect.
2. **Add the host.** In the macOS app, open **Settings → Remote Hosts → Add and install**. Choose an OpenSSH alias or enter `user@host`. In the Windows or Ubuntu app, open **Remote Hosts → Connect and deploy**. Alias discovery reads your OpenSSH config and its `Include` files.
3. **Refresh and filter.** Check the host's connection status, then select the host in the dashboard or choose **All Hosts** for a combined view. The app's scheduled refresh follows each host's usage and quota settings.

From the terminal, replace `build-host` with your SSH alias.

```sh
token-usage remote discover
ssh build-host
token-usage remote add build-host
token-usage remote deploy build-host
token-usage remote scan --provider codex
token-usage speed --live --follow --origin remote:build-host
```

### What the client deploys and transfers

- **Platform-specific collector.** The client can reuse a compatible collector, install the matching Rust binary from its bundle or local worker directory, or retrieve a matching worker from a verified signed release. Supported targets are Linux and Windows on x64 or ARM64, and macOS on Apple silicon. Linux and macOS deployment uses the remote shell and a SHA-256 utility. Windows uses PowerShell. An archive that bundles the target worker supports offline deployment over your SSH connection.
- **Incremental Codex history.** The first scan fills the client in batches, starting with recent history. Later scans send data from new or changed transcripts. The client advances the host's checkpoint after saving the received records. A manual scan can also check older archives.
- **Usage and identity.** SSH collection returns token counts, models, timestamps, and metadata such as conversation titles and project paths. Full prompt and response bodies are omitted from usage records. Account credentials stay on the host where they were configured. In **All Hosts**, matching account identities are grouped when the provider supplies one. If multiple hosts report the same account, use the host selector for that account in **Settings → Accounts** to choose the quota source. Usage records retain their host attribution.

### Tune a host and recover a connection

Usage and quota polling default to 15 minutes on hosts above 4 GiB of memory, 30 minutes from 2 to 4 GiB, and 45 minutes below 2 GiB. Live output sampling defaults to 15, 30, or 60 seconds respectively. The client calculates an average using each host's sampling window, then adds the rates for the selected hosts. You can tune either interval in the host's polling settings or from the terminal.

```sh
token-usage settings polling codex both 30 --host build-host
token-usage settings live-speed 0.75 --host build-host
```

The second command sets live sampling to 45 seconds. If a host stops reporting, run `ssh -o BatchMode=yes build-host` to check unattended sign-in, then use **Install or repair collector** on macOS or **Redeploy** on Windows and Ubuntu. An alternate OpenSSH config can be supplied through `TOKEN_USAGE_SSH_CONFIG` with an absolute path. See the [Terminal and SSH guide](remote/README.md) for manual installation and offline worker setup.

---

## 🖥️ Desktop, Menu Bar, Widgets & Accounts

<details>
<summary><b>Menu Bar & 6 Native macOS Widgets</b></summary>

<br/>

- **Plans & Tokens tabs** — Switch between **Plans** for tracked accounts, used/remaining quota bars, and reset times, and **Tokens** for summary cards, a 3–12 month activity calendar, trends, and model breakdowns.
- **Status bar label**: Choose which CLI quota percentages to show as command names, display live output speed and estimated USD cost, and use one or two lines. The menu calendar and the Overview calendar have separate settings.
- **Custom ordering**: Drag to reorder providers separately in the Menu Bar vs. Sources/Overview.
- **Floating sidebar (macOS)**: In **Settings → Sidebar**, choose which CLI quotas, today's totals, active sessions, and output speed to show in a separate panel. The window, menu, sidebar, and widgets can each use Standard, Liquid Glass, or Clear Liquid Glass.
- **6 WidgetKit desktop widgets**: Right-click the macOS desktop → **Edit Widgets → All Token Usage** to add **Token Totals**, **Activity Calendar**, **Usage Overview**, **Top Models**, **Account Quota**, or **Output Token Speed**. Right-click a placed widget to choose its filters, theme, or material.

</details>

<details>
<summary><b>Dashboard, Models & Custom Layouts</b></summary>

<br/>

- **Time ranges.** Today starts at local midnight. Last 24 hours counts back from the current time. The dashboard charts those ranges by hour and restores your Day or Hour choice when you switch back. The dashboard chart displays the latest 30 days under All Time. Input, Output, Cache and Reasoning can be toggled individually.
- **Live output speed.** Each conversation shows its own output plus its subagents' output in tokens per second. Expand the conversation to see individual rates.
- **Mini Apps → Skills Manager.** Choose a local or SSH host, select skills, then select the CLI tools to install to or uninstall from. An installed tool has a checkmark at the lower right. A lock at the upper left marks a protected installation. Open History to undo a specific operation on that host. Settings offers retention periods of 24 hours (default), 7 days and 30 days.
- **Conversation & subagent tree**: Select a project to open its full conversation history on that host across all dates. Each root conversation appears once and nests agents with positive token usage (keeping coordinator titles when only child agents logged tokens).
- **Models table** — Choose displayed columns in **Models → Filter** (`name`, `input`, `cacheHitRate`, `cost`, etc.), set custom date ranges via **Period → Custom**, and click a header to cycle through descending, ascending, and default order.
- **Custom layouts & branding**: Toggle **Customize layout** to reorder or hide sections separately for All-CLI and single-CLI views; switch provider logos between original color and monochrome in **Settings → Appearance** (`token-usage settings logo-style official|monochrome`).

</details>

<details>
<summary><b>Account Profiles, Coding Plans, Polling & SSH Hosts</b></summary>

<br/>

- **Named profiles**: Create multiple Account or API Key profiles under **Settings → Accounts** for supported CLIs (`codex`, `claude`, `grok`, `opencode`, `kimi`, plus Antigravity Gemini/gcloud credentials) and launch sessions with `token-usage account run <provider> -- ...`.
- **Codex banked reset**: Eligible Codex accounts can redeem a banked reset from the **Plans** menu or `token-usage account reset codex default` (both require two confirmations).
- **Coding plan cards**: Configure credentials and regions for **OpenCode Go / Black**, **Kimi Membership** (5-hour rolling window, shared monthly credits, legacy weekly quota), **GLM Coding Plan**, and **MiniMax** (`token-usage plan configure ...`).
- **Polling intervals** — Configure usage and quota polling per CLI or in bulk. The accepted interval is `0.25–1,440` minutes, and inputs like `4.5` and `4"30` are supported. Use `token-usage settings polling all both default` or trigger a check with `token-usage refresh`. See [multi-host sync](#ssh-sync) for memory-based defaults and per-host settings.

</details>

---

## 🛡️ Privacy & Security

| Protection | How All-Token-Usage Handles It |
|---|---|
| **Read-only local parsing** | Reads CLI session logs, SQLite databases, and telemetry without modifying existing tool logs. |
| **No prompts or code stored** | Usage history stores token counts, timestamps, model names, and identifying metadata — not prompt/completion bodies. |
| **Isolated credentials** | API keys and optional console cookies stay in a private local credential directory and are excluded from usage exports and SSH transfers. |
| **No forced cloud account** | All tracking, cost calculation, and dashboard analytics run locally on your machine and your own SSH hosts. |
| **Signed release updates** | Desktop and Terminal updates verify the Ed25519 signatures in `update.json` against the embedded publisher public key before replacing binaries. |

---

## 📦 Configuration & CLI Reference

### Common Environment Variables

| Variable | Purpose | Scope |
|---|---|---|
| `TOKEN_USAGE_DATA_DIR` | Override shared history and settings directory | Desktop / CLI |
| `TOKEN_USAGE_SSH_CONFIG` | Use a custom OpenSSH config file (absolute path) | SSH client |
| `TOKEN_USAGE_WSL_DISTRO` / `TOKEN_USAGE_WSL_USER` / `TOKEN_USAGE_WSL_HOME` | Discover and scan AI tools inside a Windows WSL distribution | Windows |
| `CODEX_HOME` / `CLAUDE_CONFIG_DIR` / `GEMINI_HOME` / `GROK_HOME` | Override default home directories for Codex, Claude Code, Gemini, Grok | Collector / Hooks |
| `CURSOR_USAGE_COOKIE` | Explicit `WorkosCursorSessionToken` override for Grok Build quota | Grok Build quota |
| `KIMI_CODE_API_KEY` | Kimi Code Console key for Kimi Membership quota | Kimi quota |
| `ZAI_CODING_PLAN_API_KEY` / `ZAI_CODING_PLAN_REGION` | GLM Coding Plan key and region (`cn` for BigModel) | GLM quota |
| `TOKENTRACKER_TRAE_SQLCIPHER_KEY` / `TOKENTRACKER_TRAE_DB` / `TOKENTRACKER_TRAE_HOME` | Authorized 64-hex SQLCipher key or path override for TRAE International | TRAE |
| `TOKEN_USAGE_TRAE_CN_ACCESS_TOKEN` / `TOKEN_USAGE_TRAE_CN_MEMBER_ID` | Optional Enterprise Flagship credentials (`statistics:read`) for TRAE Work CN | TRAE Work CN |

<details>
<summary><b>More CLI commands (Sources, Appearance, Polling, Remote, Accounts, Plans, Import/Export)</b></summary>

```sh
# Sources & catalog
token-usage sources --all --search kiro --cached
token-usage sources add hermes /absolute/path/to/state.db
token-usage sources remove hermes
token-usage sources restore hermes
token-usage sources hooks codex enable

# Appearance, layout & menu bar
token-usage settings model-columns name,input,cacheHitRate,cost
token-usage settings activity-calendar 5
token-usage settings surface-theme menu dark
token-usage settings surface menu glass
token-usage settings menu-tab tokens
token-usage settings menu-token-sections cards,heatmap,trend,models
token-usage settings menu-quota on
token-usage settings quota-window fiveHour   # or: other
token-usage settings logo-style official     # or: monochrome
token-usage settings app-icon dark           # or: light

# Polling
token-usage settings polling codex usage 0.5
token-usage settings polling codex quota '4"30'
token-usage settings polling all both default

# Accounts & coding plans
token-usage account add codex Work
token-usage account login codex Work
token-usage account use codex Work
token-usage account run codex -- resume
token-usage plan configure glm --region global --key
token-usage plan check kimi

# SSH remote hosts
token-usage remote discover
token-usage remote add build-host
token-usage remote deploy build-host
token-usage remote scan

# Capture, import, export & updates
agent -p --output-format stream-json "Summarize this repository" | token-usage capture cursor
token-usage import FILE --provider cursor
token-usage export --format json
token-usage updates check
token-usage updates install
```

</details>

---

## 🛠️ Development & Building

### macOS Native App & CLI (Apple silicon, Xcode 26+)

```sh
swift test
./Scripts/package.sh
```

Release archives, `update.json`, and `SHA256SUMS.txt` are written to `dist/`. For distributable Ed25519-signed updates or Apple Developer ID notarization, run `RELEASE_REQUIRE_SIGNATURE=1 ./Scripts/package.sh` (see [docs/release-signing.md](docs/release-signing.md)).

### Windows & Ubuntu Desktop (Node.js 22.12+ and stable Rust)

```sh
cd desktop
npm ci
npm run dist
```

Installers are written to `desktop/dist/` (see [desktop/README.md](desktop/README.md)).

### Rust Collector Smoke Tests

```sh
cargo build --locked --release --manifest-path terminal/Cargo.toml
TOKEN_USAGE_RUST_BINARY=terminal/target/release/token-usage python3 Tests/portable_smoke.py
python3 Tests/extended_sqlite_smoke.py terminal/target/release/token-usage
python3 Tests/extended_logs_smoke.py terminal/target/release/token-usage
python3 Tests/extended_hooks_smoke.py terminal/target/release/token-usage
python3 Tests/rust_live_accounts.py terminal/target/release/token-usage
python3 Tests/rust_desktop_reads.py terminal/target/release/token-usage
```

---

## 🔧 Troubleshooting

<details>
<summary><b>macOS Gatekeeper warning on ad-hoc signed builds</b></summary>

<br/>

The standard release uses ad-hoc signing. Verify your download against `SHA256SUMS.txt` from the release page, then open **System Settings → Privacy & Security → Open Anyway**.

</details>

<details>
<summary><b>macOS widgets do not appear in the desktop widget gallery</b></summary>

<br/>

During testing under ad-hoc signing, macOS registered the WidgetKit extension, though visibility of all six layouts in the desktop gallery has not been verified on every system. On systems that omit ad-hoc extensions from the gallery, a Developer ID–signed build is required (see [docs/release-signing.md](docs/release-signing.md)).

</details>

<details>
<summary><b>Upgrading from CLIs Token Usage.app or v1.0.0</b></summary>

<br/>

- Users running **CLIs Token Usage.app** can use the built-in updater (**Settings → App updates**) to upgrade directly to **All Token Usage.app** while keeping all existing usage history and settings.
- The GitHub updater was introduced in `v1.1.0`; installations on `v1.0.0` require a one-time manual upgrade to `v1.1.0+`.

</details>

<details>
<summary><b>Grok Build conversation counts or macOS App Management prompt</b></summary>

<br/>

- If macOS restricts access to Grok Build's saved session data, open **Sources & Quota → Grok Build** and select **Use Grok Build sign-in…**, or set `CURSOR_USAGE_COOKIE`.
- For exact CLI token counts, enable **Grok Build desktop capture** (`token-usage cursor-hooks enable`), pipe headless CLI output through `token-usage capture cursor`, or import Grok Build CSV / Enterprise OTLP telemetry. See [docs/cursor-usage.md](docs/cursor-usage.md).

</details>

<details>
<summary><b>SSH remote collection or Windows WSL discovery issues</b></summary>

<br/>

- **SSH hosts**: Verify login with standard `ssh <host>` first. The SSH user needs read access to the CLI logs. The client can deploy a verified platform worker or reuse a collector on the non-interactive SSH `PATH`. See [remote/README.md](remote/README.md).
- **Windows WSL**: Set `TOKEN_USAGE_WSL_DISTRO`, `TOKEN_USAGE_WSL_USER`, or `TOKEN_USAGE_WSL_HOME` to discover tools inside a running WSL distribution. If Windows cannot read an active SQLite DB over `\\wsl$`, run the portable Terminal edition inside WSL. See [docs/source-integrations.md](docs/source-integrations.md).

</details>

---

## License

[MIT](LICENSE)

---

<div align="center">

**All-Token-Usage** — Track every AI token across your local tools and remote hosts.

<a href="https://github.com/ReFac/All-Token-Usage">GitHub</a> · <a href="https://github.com/ReFac/All-Token-Usage/releases/latest">Releases</a> · <a href="https://github.com/ReFac/All-Token-Usage/issues">Issues</a>

</div>
