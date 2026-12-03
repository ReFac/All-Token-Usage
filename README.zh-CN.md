<div align="center">

<img src="desktop/icons/icon-light.png" alt="All Token Usage" width="96" />

# All-Token-Usage

[English](./README.md) · **简体中文**

**[下载 Mac 版（Apple 芯片）](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-macOS-arm64.zip)** · **[下载 Windows x64 安装程序 (.exe)](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-windows-x64.exe)** · **[下载 Ubuntu x64 安装包 (.deb)](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-ubuntu-x64.deb)**

### 跨所有 CLI 与主机，清晰追踪 AI Token 用量、API 估算费用与账户配额

本地优先的桌面看板、菜单栏监视器、**6 款 macOS 原生桌面小组件**，以及与桌面端共享数据的终端 / SSH 采集器 —— 开箱覆盖 **51 项 AI 编程工具与套餐目录**，支持 macOS、Windows 与 Ubuntu。

[运行截图](#screenshots) · [通过 SSH 同步多台主机](#ssh-sync)

</div>

---

<a id="screenshots"></a>

## 运行截图

[![All Token Usage 概览，展示 Token 用量、估算成本、缓存命中率和每日活动](docs/screenshots/dashboard.png)](docs/screenshots/dashboard.png)

「概览」汇总 Token 用量、缓存命中率、估算 API 成本和编程套餐配额。可以按主机、CLI 和时间范围筛选，比较不同来源的用量。

<details>
<summary>对话历史与模型明细</summary>

<br/>

<a href="docs/screenshots/conversations.png"><img src="docs/screenshots/conversations.png" alt="按项目分组的对话历史，显示 Token 数、缓存命中率、估算成本和模型明细" /></a>

</details>

### 菜单栏和悬浮侧栏

<p>
  <a href="docs/screenshots/menu-bar.png"><img src="docs/screenshots/menu-bar.png" alt="macOS 菜单栏的套餐与用量面板并排展示" width="620" /></a>
  <a href="docs/screenshots/sidebar.png"><img src="docs/screenshots/sidebar.png" alt="悬浮侧栏显示用量、配额圆环和实时输出速度" width="72" /></a>
</p>

「套餐」显示已跟踪的配额及重置时间。「用量」显示统计卡片、活动日历，以及最近 24 小时、7 天或 30 天的趋势。在 **设置 → 侧栏** 可以开关各项指标，选择屏幕边缘和显示器，还可以设置自动隐藏。

### macOS 小组件

[![All Token Usage 的 WidgetKit 原生小组件预览](docs/screenshots/widgets.png)](docs/screenshots/widgets.png)

六款 WidgetKit 小组件可分别设置主机、主题和材质。截图来自应用的原生界面和小组件预览，使用演示数据。

---

<a id="install"></a>
<a id="安装"></a>

## ⚡ 快速开始

选择对应平台即可下载最新版本。

| 版本 | 平台与要求 | 下载 | 安装说明 |
|---|---|---|---|
| **macOS 完整版** | macOS 26+，Apple Silicon，含菜单栏与 6 款桌面小组件 | [下载 Mac 应用](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-macOS-arm64.zip) | [Mac 应用安装步骤](#macos-完整版) |
| **Windows 桌面版** | Windows x64（Intel 或 AMD） | [下载 EXE](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-windows-x64.exe) | [Windows 安装说明](desktop/README.zh-CN.md#安装) |
| **Ubuntu 桌面版** | Ubuntu 24.04+ x64（Intel 或 AMD） | [下载 DEB](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-ubuntu-x64.deb) · [AppImage](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-ubuntu-x64.AppImage) | [Ubuntu 安装说明](desktop/README.zh-CN.md#安装) |
| **macOS 原生终端版** | macOS 26+，Apple Silicon | [下载 Mac CLI](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-terminal-macOS-arm64.zip) | [终端安装步骤](#macos-原生终端版) |
| **便携终端与 SSH 版** | Linux 或 Windows，x64 或 ARM64 | [下载便携终端版](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-server.zip) | [便携版安装说明](remote/README.md) |

如需 Windows 或 Ubuntu ARM64 桌面版，可参照[本地构建说明](desktop/README.zh-CN.md#本地构建)。

### macOS 完整版

1. 解压 `All-Token-Usage-macOS-arm64.zip`。
2. 将 **All Token Usage.app** 拖入「应用程序」并打开。
3. 首次启动会自动安装 `~/.local/bin/token-usage`（可直接运行或将 `~/.local/bin` 加入 `PATH`）。

完整版和终端版共用用量历史、设置、官方价格与 SSH 主机配置。关闭主窗口后，应用仍会在后台轮询。窗口打开时，程序坞始终显示图标。可在「设置 → 通用」选择关闭窗口后是否保留图标。从「应用程序」再次打开 All Token Usage 即可唤回主窗口。

> [!NOTE]
> 当前 macOS 发布包使用临时签名（ad-hoc）。请先核对 `SHA256SUMS.txt` 校验和，若系统拦截，前往「系统设置 → 隐私与安全性」点击 **仍要打开**。

### macOS 原生终端版

解压 `All-Token-Usage-terminal-macOS-arm64.zip` 后在解压目录执行：

```sh
mkdir -p ~/.local/bin
install -m 755 ./token-usage ~/.local/bin/token-usage
ditto ./RemoteAgent ~/.local/bin/RemoteAgent
~/.local/bin/token-usage help
```

如果压缩包内有 `bin` 目录，将 `TOKEN_USAGE_REMOTE_BIN_DIR` 设为该目录的绝对路径，即可离线部署随包提供的 SSH 采集器。

### 便携终端与 SSH 版

在 Linux 或 Windows 上，从 Release 下载 `All-Token-Usage-server.zip`。安装脚本会根据本机平台和架构选择 Rust 终端程序。同一 Rust 程序负责采集用量和读取 Codex 压缩归档。

- **Linux**：运行 `./install.sh`
- **Windows（PowerShell）**：运行 `.\install.ps1`

安装器会部署 Rust 版 `token-usage` 和兼容旧版 SSH 客户端的 `token-usage-agent`。Windows 和 Ubuntu 桌面版已内置采集器。详见[终端与 SSH 安装指南](remote/README.md)。

### 常用终端指令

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

在桌面侧栏的「工作区」中保存当前主机、时间范围、CLI 和项目筛选。点击侧栏的「输出 Token 速度」，可查看活跃分钟平均值、峰值及最近有记录的一小时。

---

## ✨ 核心特性

- 🔌 **开箱覆盖 51 项工具与套餐目录** —— 包含 50 个本机用量数据源与 MiniMax 套餐配额，支持自动探测、完整目录搜索、隐藏/恢复以及自定义路径覆盖
- 🖥️ **跨平台桌面端与终端** —— macOS 26+ 原生 SwiftUI 应用与 6 款 WidgetKit 桌面小组件、Windows / Ubuntu 24.04+ 统一 Electron 桌面端，以及共享数据的 `token-usage` 终端命令
- 🎨 **独立外观主题与材质** —— 主窗口、菜单栏、悬浮侧栏和 macOS 小组件可各自选择跟随系统、浅色或深色主题（深色采用 VS Code Dark Modern 配色），并独立切换标准材质、液态玻璃或更透明的液态玻璃
- 📊 **多维图表与子代理归因** —— 支持按天 / 按小时柱状图（可单独开关输入、输出、缓存、推理系列）、3–12 个月活动日历、项目全历史对话，并在主对话下归集产生用量的子代理与协调器
- 📐 **可自定义概览布局** —— 总体概览与单个 CLI 页面均支持自定义显示、隐藏、模块排序与栏数间距
- 📈 **实时账户配额与编程套餐** —— 追踪 **12 家配额提供商** 的限额与重置时间，支持优先展示 5 小时或长周期窗口、逐 CLI 独立轮询间隔（0.25–1,440 分钟）、多套账号配置切换（`account run`）及 Codex 重置卡兑换
- 💰 **官方 API 美元成本引擎** —— 自动从 OpenAI、Anthropic、xAI、Google Gemini、Grok Build、Z.ai、MiniMax、Moonshot AI、DeepSeek、Xiaomi MiMo、Muse 的 11 个定价来源拉取标准费率（支持输入阶梯价与缓存读写费率），并保留离线兜底缓存
- 🌐 **SSH 远程主机多机聚合** —— 读取本机 OpenSSH 配置（含 `Include` 文件）自动发现主机、一键部署便携采集器，支持按单机或去重合并后的 **全部主机** 视图查看用量、配额与检测频率
- 🔄 **标准 JSON / JSONL 导入导出与捕获** —— 支持通过 `token-usage capture cursor` 捕获旧版 Cursor CLI 结构化输出、导入 Grok Build / OTLP 报告，以及标准 JSON / JSONL 导入导出
- 🔒 **本地优先与隐私保护** —— 只读解析 CLI 文件，保存用量指标和会话元数据，凭据不随用量导出或 SSH 采集传输
- 🔏 **Ed25519 验签自动更新** —— 桌面端与终端版均支持从 GitHub Releases 检查并验签更新（`token-usage updates check|install`），并支持从旧版 **CLIs Token Usage.app** 无缝升级

---

## 🔌 已支持的 AI 工具（51 项目录）

在应用侧边栏打开 **数据源** 或运行 `token-usage sources --all` 即可搜索全部 51 项、添加、隐藏、恢复或指定自定义本地路径。各来源精确路径与采集限制见 [remote/SOURCE_FORMATS.md](remote/SOURCE_FORMATS.md)。

| 分类 | 工具与来源 ID | 采集方式 |
|---|---|---|
| **会话日志** | **Codex** (`codex`)、**AStudio** (`acode`)、**Every Code** (`every-code`) | 读取 `~/.codex`、`~/.acode`、`~/.code` 下的 rollout JSONL（含 Codex `.zst` 归档） |
| | **Claude Code** (`claude`)、**CodeBuddy** (`codebuddy`)、**WorkBuddy** (`workbuddy`)、**WorkBuddy AI** (`workbuddy-ai`) | 读取 `projects/**/*.jsonl` 对话历史并按消息去重 |
| | **Grok Build CLI** (`grok`)、**Gemini CLI** (`gemini`) | 读取 Grok Build 账本 / `updates.jsonl` / `signals.json`；Gemini `chats/session-*.json` 或 JSONL |
| | **KIMI** (`kimi`)、**Command Code** (`command-code`)、**Muse Code** (`muse`) | 读取 Kimi `wire.jsonl`（`~/.kimi-code/sessions` / `~/.kimi/sessions`）、Command Code 与 Muse 会话事件 |
| | **OpenClaw** (`openclaw`)、**pi** (`pi`)、**Dots** (`dots`)、**oh-my-pi** (`omp`)、**OmO** (`omo`)、**Prime Agent** (`prime-agent`)、**DeepAI Code** (`deepai`)、**MiniMax Code** (`minimax-code`) | 读取逐轮 JSONL 会话日志（`Dots` 通过供应商标记从 `pi` 目录拆分） |
| | **Craft Agents** (`craft`)、**Droid** (`droid`)、**Reasonix** (`reasonix`)、**Cline CLI v3** (`cline`)、**DeepSeek Harness** (`dsh`)、**LM Studio** (`lmstudio`) | 读取工作区会话、`.settings.json`、遥测辅助文件、`messages.json`、`.jsonl[.zst]` 及本地服务完成日志 |
| **数据库与编辑器** | **OpenCode** (`opencode`)、**Kilo CLI** (`kilo-cli`)、**Mimo Code** (`mimo`)、**DuMate** (`dumate`) | 读取 OpenCode V1/V2 SQLite 与旧版 JSON，以及 OpenCode 系列 SQLite 数据库 |
| | **Antigravity** (`antigravity`)、**ZCode** (`zcode`)、**Kiro** (`kiro`) | 读取会话数据库与转录日志（`~/.gemini/antigravity*`、`~/.zcode`、`~/.kiro`） |
| | **Grok Build** (`cursor`) | 索引本地 IDE 对话、桌面端采集 Hook、`token-usage capture cursor`、CSV / OTLP 导入与授权账户统计（[设置指南](docs/cursor-usage.md)） |
| | **GitHub Copilot App / CLI** (`copilot`)、**GitHub Copilot Chat / Legacy CLI** (`copilot-chat`) | 读取 `session-store.db` / `data.db`，以及本地 OpenTelemetry 导出文件（`COPILOT_OTEL_FILE_EXPORTER_PATH`） |
| | **Kilo Code** (`kilocode`)、**Roo Code** (`roocode`) | 读取编辑器 `globalStorage/.../tasks/*/ui_messages.json` |
| | **OpenSquilla** (`opensquilla`)、**Hermes Agent** (`hermes`)、**Goose** (`goose`)、**Devin** (`devin`)、**Claude Science** (`claude-science`) | 读取各自的本地 SQLite 会话或运行帧数据库 |
| | **Qoder** (`qoder`)、**Qoder CN** (`qoder-cn`)、**Zed Agent** (`zed`)、**Unsloth Studio** (`unsloth`)、**AnythingLLM Desktop** (`anythingllm`) | 读取本地 SQLite 缓存与线程表（Qoder 桌面日志同时可读取套餐与附加额度） |
| **授权导出 / 选配** | **TRAE 国际版** (`trae`)、**TRAE Work CN** (`trae-cn`) | 读取用户选择的授权 JSON/JSONL 导出；可选 SQLCipher 密钥（`trae`）或企业旗舰版接口（`trae-cn`） |
| **仅套餐配额** | **MiniMax** (`minimax`) | 展示 MiniMax 编程套餐额度与重置周期（CLI 对话用量由 `minimax-code` 采集） |

### 主动启用 Hook 与配额提供商

- **支持主动 Hook 的工具（12 项）**：`claude`、`codex`、`acode`、`gemini`、`opencode`、`openclaw`、`every-code`、`codebuddy`、`workbuddy`、`workbuddy-ai`、`grok`、`omp`。可通过 `token-usage sources hooks <id> status|enable|disable` 管理，Hook 仅用于提醒采集器尽快扫描，真实 Token 计数仍源自本地日志文件（[docs/source-integrations.md](docs/source-integrations.md)）。
- **支持配额与套餐查询的提供商（12 项）**：`codex`、`claude`、`antigravity`、`grok`、`cursor`、`opencode`、`zcode`、`kimi`、`devin`、`minimax`、`qoder`、`qoder-cn`（[docs/account-quotas.md](docs/account-quotas.md)）。

---

## 🏗️ 工作原理

```mermaid
flowchart LR
    A["51 项本地 AI 工具与套餐<br/>会话日志 · SQLite · 本地遥测"] -->|只读扫描<br/>可选 Hook 唤醒| B["本地采集器<br/>跨平台 Rust 后端"]
    R["远程 SSH 主机<br/>读取 OpenSSH 配置发现"] -->|SSH 采集器| B
    P["11 个定价来源<br/>本地缓存 USD 费率"] --> B
    B --> C[("共享本地存储<br/>历史用量 · 设置 · 价格")]
    C --> D["macOS 桌面端与菜单栏<br/>6 款 WidgetKit 小组件"]
    C --> E["Windows & Ubuntu<br/>Electron 桌面端"]
    C --> F["终端命令<br/>token-usage"]
```

1. **本机与 SSH 采集**：各平台共用的 Rust 采集器以只读方式解析会话日志、SQLite 与遥测文件，不改动源工具数据。
2. **Token 与缓存口径**：**输入**包含普通输入、缓存命中与缓存写入；**缓存未命中** = `输入 − 缓存命中`；**缓存 Token** 合并已报告的缓存读取与写入；**缓存命中率** = 同时报告输入与命中计数的请求之 `sum(缓存命中) / sum(输入)`。短横线 `—` 表示缺少该字段，`+` 表示汇总中包含不完整遥测的记录。
3. **USD 估算成本**：按 OpenAI、Anthropic、xAI、Google Gemini、Grok Build、Z.ai、MiniMax、Moonshot AI、DeepSeek、Xiaomi MiMo、Muse 官方标准每百万 Token 美元定价（含输入阶梯价与缓存读写价）计算；若定价页暂时不可用则保留上次成功获取的费率。估算不含订阅月费、税费、工具费及缺少价格输入的用量。
4. **多端共享数据**：桌面端、菜单栏、小组件与终端共用同一份本地存储（macOS 位于 `~/Library/Application Support/CLI Token Usage`，Windows 位于 `%LOCALAPPDATA%\CLI Token Usage`）。

---

<a id="ssh-sync"></a>

## 通过 SSH 同步多台主机

在同一个面板查看工作站、构建服务器和虚拟机上的用量。All Token Usage 通过已有的 OpenSSH 连接访问远程主机，由 Rust 采集器读取 SSH 用户的 CLI 历史。客户端接收标准化的用量记录，以及可读取的账户配额和数据源状态，将这些记录按主机标记后保存到本地，与本机用量一起展示。

[![远程主机设置，展示 SSH 别名发现、采集器部署和连接状态](docs/screenshots/remote-sync.png)](docs/screenshots/remote-sync.png)

### 连接主机并开始采集

1. **确认 SSH 连接。** 先用现有 SSH 客户端连接一次，核对主机密钥，再确认可以通过密钥或 SSH Agent 等方式登录，无需交互输入密码。SSH 用户还需有权读取该主机上需要采集的 CLI 日志。
2. **添加主机。** 在 macOS 打开 **设置 → 远程主机 → 添加并安装**，选择 SSH 别名或输入 `user@host`。在 Windows 或 Ubuntu 打开 **远程主机 → 连接并部署**。发现别名时会读取 OpenSSH 配置及其 `Include` 文件。
3. **刷新并筛选。** 查看连接状态，在看板选择一台主机或切到 **全部主机**。后台会按各主机的用量和配额设置刷新。

通过终端操作时，把 `build-host` 换成自己的 SSH 别名。

```sh
token-usage remote discover
ssh build-host
token-usage remote add build-host
token-usage remote deploy build-host
token-usage remote scan --provider codex
token-usage speed --live --follow --origin remote:build-host
```

### 部署内容和传输数据

- **按平台部署采集器。** 客户端可复用兼容的采集器，也可从随包或本地目录提供的 Rust 二进制部署，或从已校验的签名版本获取对应的工作端。远程主机支持 Linux、Windows 的 x64 和 ARM64，以及 Apple Silicon Mac。Linux 和 macOS 部署使用远程 Shell 和 SHA-256 校验工具，Windows 使用 PowerShell。安装包已包含目标架构时，可以通过 SSH 离线部署。
- **增量同步 Codex 历史。** 首次扫描从近期数据开始分批回填，之后传输新增或发生变化的会话日志所产生的用量记录。客户端在保存记录后更新对应主机的同步检查点。手动扫描也可检查较旧的归档。
- **用量与账户归属。** SSH 采集返回 Token 计数、模型、时间戳以及对话标题和项目路径等元数据。用量记录省略完整的提示词和回复正文。账户凭据保留在配置它的设备上。「全部主机」会在提供商给出可匹配的账户标识时合并同一账户。如果多台主机上报同一账户，可在 **设置 → 账户** 为该账户选择配额来源。各条用量仍归属原主机。

### 调整检测频率和恢复连接

默认用量和配额轮询间隔随主机内存变化。大于 4 GiB 时每 15 分钟检查，2–4 GiB 时每 30 分钟检查，小于 2 GiB 时每 45 分钟检查。对应的实时输出采样间隔为 15、30、60 秒。汇总速度时，先按各主机的窗口计算速率，再将所选主机的结果相加。可以在该主机的检测频率设置中调整，也可以从终端操作。

```sh
token-usage settings polling codex both 30 --host build-host
token-usage settings live-speed 0.75 --host build-host
```

第二条命令将实时输出采样设为 45 秒。主机停止上报时，可用 `ssh -o BatchMode=yes build-host` 检查能否非交互式登录，然后在 macOS 点击 **安装或修复采集器**，或在 Windows 和 Ubuntu 点击 **重新部署**。如需指定其他 OpenSSH 配置，可将 `TOKEN_USAGE_SSH_CONFIG` 设置为它的绝对路径。手动安装和离线工作端配置详见[终端与 SSH 安装指南](remote/README.md)。

---

## 🖥️ 桌面端、菜单栏、小组件与账户

<details>
<summary><b>菜单栏与 6 款 macOS 原生桌面小组件</b></summary>

<br/>

- **套餐与用量切换**：菜单栏顶部可切换 **套餐**（已跟踪账户的额度进度与重置时间）与 **用量**（可自定义的统计卡片、3–12 个月活动日历、趋势曲线与模型占比）。
- **状态栏文字**　可在菜单栏图标旁显示 CLI 配额百分比、累计估算费用和实时输出速度。
- **自定义排序**：支持拖拽排序——菜单栏拥有独立排序，「数据源」与「概览」共用另一套排序。
- **菜单栏自定义**：可逐个勾选显示 CLI 命令名和配额百分比，选用单行或双行。菜单栏和概览的活动日历月份可分别设置。
- **悬浮侧栏（macOS）**：可在**设置 → 侧栏**独立开启，并逐项选择配额、用量、估算成本、运行中的对话和实时输出速度。
- **6 款 WidgetKit 小组件**：在 Mac 桌面右键选择 **编辑小组件 → All Token Usage**，可添加 **Token 总量**、**活动日历**、**用量概览**、**模型排行**、**账户配额**和**输出 Token 速度**。右键已添加的小组件可单独更改筛选条件、主题及材质。

</details>

<details>
<summary><b>看板图表、模型明细与自定义布局</b></summary>

<br/>

- **时间范围**　「今天」从本地零点开始，「最近 24 小时」从当前时刻向前滚动。主看板在这两个时段下按小时绘图，离开后恢复此前的「天」或「小时」设置。「全部时间」下的主看板图表展示最近 30 天。输入、输出、缓存和推理可独立开关。
- **实时输出速度**　主对话显示自身和子对话合计的每秒输出 Token 数。展开主对话可查看各自的速度。
- **小应用 → Skill 管理**　选择本机或 SSH 主机，勾选所需 Skill，再选择要安装或卸载的 CLI。右下角对勾表示已安装，左上角锁表示该安装受保护。在「操作记录」中可撤回该主机的一次操作。在 Skill 设置里可以把日志保留期从默认的 24 小时改为 7 天或 30 天。
- **对话树与子代理归因**：点击项目可打开该主机上该项目的跨日期完整对话历史。每组对话以根会话展示一次，并归集产生正数 Token 的子代理（若仅子代理产生用量，仍保留协调器主标题）。
- **模型列表与排序**　在 **模型 → 筛选** 自选指标列（`name`、`input`、`cacheHitRate`、`cost` 等），通过 **时段 → 自定义** 指定精确起止时间，点击列标题可循环切换降序、升序与默认顺序。
- **自定义布局与图标样式**：打开 **自定义布局** 可分别为总体概览和单 CLI 页面编排模块与栏数；在 **设置 → 外观** 可切换官方标志原色或单色样式（`token-usage settings logo-style official|monochrome`）。

</details>

<details>
<summary><b>多账户配置、编程套餐、检测频率与 SSH 主机</b></summary>

<br/>

- **多账户配置**：在 **设置 → 账户** 为支持的 CLI（`codex`、`claude`、`grok`、`opencode`、`kimi`，以及 Antigravity 的 Gemini / gcloud 凭据）添加并切换账户登录或 API Key 配置，可通过 `token-usage account run <provider> -- ...` 启动新会话。
- **Codex 重置卡兑换**：符合条件的 Codex 账户可通过菜单栏「套餐」或 `token-usage account reset codex default` 兑换备用重置额度（均需二次确认）。
- **编程套餐卡片**：支持 **OpenCode Go / Black**、**Kimi 会员**（5 小时滚动窗口、共享月度额度及旧套餐周额度）、**GLM Coding Plan** 与 **MiniMax**（`token-usage plan configure ...`）。
- **检测频率**　可以按 CLI 或批量设置用量和配额检测，支持 `0.25–1,440` 分钟（如 `4.5` 或 `4"30`）。运行 `token-usage settings polling all both default` 恢复默认，或用 `token-usage refresh` 立即检测。内存相关的默认值和按主机配置方式见 [SSH 多机同步](#ssh-sync)。

</details>

---

## 🛡️ 隐私与安全

| 保护机制 | 说明 |
|---|---|
| **只读解析本地日志** | 仅读取各 AI 工具已写入的会话文件、SQLite 数据库与遥测记录，绝不修改原始文件。 |
| **不存储正文与代码** | 本地历史仅保存 Token 计数、时间戳、模型名与关联元数据，不保留提示词、模型回复与代码正文。 |
| **凭据隔离存放** | API 密钥与可选控制台 Cookie 存储在私有本地目录，不包含在用量导出文件或 SSH 传输包内。 |
| **无需云端账号** | 所有采集、定价计算与多机聚合均在你的本地设备和自有 SSH 主机上完成。 |
| **Ed25519 签名校验** | 桌面端与终端更新器在替换应用或二进制文件前，均会使用内置公钥校验 `update.json` 中的签名。 |

---

## 📦 配置项与命令速查

### 常用环境变量

| 变量名 | 用途 | 适用范围 |
|---|---|---|
| `TOKEN_USAGE_DATA_DIR` | 覆盖共享历史与配置存储目录 | 桌面端 / 终端 |
| `TOKEN_USAGE_SSH_CONFIG` | 指定自定义 OpenSSH 配置文件（绝对路径） | SSH 客户端 |
| `TOKEN_USAGE_WSL_DISTRO` / `TOKEN_USAGE_WSL_USER` / `TOKEN_USAGE_WSL_HOME` | 发现并采集 Windows WSL 发行版中的工具 | Windows |
| `CODEX_HOME` / `CLAUDE_CONFIG_DIR` / `GEMINI_HOME` / `GROK_HOME` | 覆盖 Codex、Claude Code、Gemini、Grok 默认目录 | 采集器 / Hook |
| `CURSOR_USAGE_COOKIE` | 显式提供 `WorkosCursorSessionToken` 以读取 Grok Build 配额 | Grok Build 配额 |
| `KIMI_CODE_API_KEY` | 提供 Kimi Code Console 密钥以查询 Kimi 会员额度 | Kimi 配额 |
| `ZAI_CODING_PLAN_API_KEY` / `ZAI_CODING_PLAN_REGION` | 配置 GLM Coding Plan 密钥与区域（BigModel 使用 `cn`） | GLM 配额 |
| `TOKENTRACKER_TRAE_SQLCIPHER_KEY` / `TOKENTRACKER_TRAE_DB` / `TOKENTRACKER_TRAE_HOME` | 提供 TRAE 国际版授权 64 位十六进制 SQLCipher 密钥或路径 | TRAE 国际版 |
| `TOKEN_USAGE_TRAE_CN_ACCESS_TOKEN` / `TOKEN_USAGE_TRAE_CN_MEMBER_ID` | 可选 TRAE Work CN 企业旗舰版查询令牌（`statistics:read`）与成员 ID | TRAE Work CN |

<details>
<summary><b>更多终端命令（数据源、外观、轮询、SSH、账户、套餐、导入导出）</b></summary>

```sh
# 数据源与目录管理
token-usage sources --all --search kiro --cached
token-usage sources add hermes /absolute/path/to/state.db
token-usage sources remove hermes
token-usage sources restore hermes
token-usage sources hooks codex enable

# 外观、布局与菜单栏
token-usage settings model-columns name,input,cacheHitRate,cost
token-usage settings activity-calendar 5
token-usage settings surface-theme menu dark
token-usage settings surface menu glass
token-usage settings menu-tab tokens
token-usage settings menu-token-sections cards,heatmap,trend,models
token-usage settings menu-quota on
token-usage settings quota-window fiveHour   # 或: other
token-usage settings logo-style official     # 或: monochrome
token-usage settings app-icon dark           # 或: light

# 检测频率
token-usage settings polling codex usage 0.5
token-usage settings polling codex quota '4"30'
token-usage settings polling all both default

# 账户与编程套餐
token-usage account add codex Work
token-usage account login codex Work
token-usage account use codex Work
token-usage account run codex -- resume
token-usage plan configure glm --region global --key
token-usage plan check kimi

# SSH 远程主机
token-usage remote discover
token-usage remote add build-host
token-usage remote deploy build-host
token-usage remote scan

# 捕获、导入导出与更新
agent -p --output-format stream-json "Summarize this repository" | token-usage capture cursor
token-usage import FILE --provider cursor
token-usage export --format json
token-usage updates check
token-usage updates install
```

</details>

---

## 🛠️ 本地开发与构建

### macOS 原生应用与终端版（Apple Silicon，Xcode 26+）

```sh
swift test
./Scripts/package.sh
```

构建产物、更新清单 `update.json` 与 `SHA256SUMS.txt` 会生成在 `dist/`。如需生成可分发的 Ed25519 签名包或配合 Apple Developer ID 公证，请运行 `RELEASE_REQUIRE_SIGNATURE=1 ./Scripts/package.sh`（详见 [docs/release-signing.md](docs/release-signing.md)）。

### Windows 与 Ubuntu 桌面端（Node.js 22.12+、Rust 稳定版）

```sh
cd desktop
npm ci
npm run dist
```

安装包输出在 `desktop/dist/`（详见 [desktop/README.zh-CN.md](desktop/README.zh-CN.md)）。

### Rust 采集器冒烟测试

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

## 🔧 排障与常见问题

<details>
<summary><b>macOS 提示未识别开发者或无法打开应用</b></summary>

<br/>

当前公开发布包使用临时签名（ad-hoc）。请先用发布页的 `SHA256SUMS.txt` 校验压缩包，随后在「系统设置 → 隐私与安全性」点击 **仍要打开**。

</details>

<details>
<summary><b>macOS 桌面小组件图库中未显示 All Token Usage</b></summary>

<br/>

在临时签名构建的测试中，系统已注册小组件扩展，但六种布局在桌面图库中的可见性尚未在所有设备上得到验证。如果图库中未列出扩展，需使用 Developer ID 签名的构建进行验证（详见 [docs/release-signing.md](docs/release-signing.md)）。

</details>

<details>
<summary><b>从旧版 CLIs Token Usage.app 或 v1.0.0 升级</b></summary>

<br/>

- 已安装 **CLIs Token Usage.app** 的用户可直接在「设置 → 应用更新」升级到 **All Token Usage.app**，原有历史记录与设置会自动保留。
- GitHub 自动更新功能自 `v1.1.0` 起引入；`v1.0.0` 用户需先手动升级至 `v1.1.0` 及以上版本。

</details>

<details>
<summary><b>Grok Build 用量缺失或 macOS 访问授权提示</b></summary>

<br/>

- 若 macOS 限制访问 Grok Build 登录状态或本地数据，可在「数据源与配额 → Grok Build」点击 **使用 Grok Build 登录…** 授权，或配置 `CURSOR_USAGE_COOKIE`。
- 如需精确的 CLI 逐条用量，可启用 **Grok Build 桌面端采集**（`token-usage cursor-hooks enable`）、通过 `token-usage capture cursor` 管道捕获无头 CLI 输出，或导入 Grok Build CSV / 企业 OTLP 遥测。详见 [docs/cursor-usage.md](docs/cursor-usage.md)。

</details>

<details>
<summary><b>SSH 远程采集或 Windows WSL 发现异常</b></summary>

<br/>

- **SSH 主机**：请先确认能通过系统常规 `ssh <host>` 正常登录并建立主机信任。SSH 用户需有权读取 CLI 日志。客户端可自动部署经过校验的对应平台采集器，也可使用非交互式 SSH `PATH` 中已安装的采集器。详见 [remote/README.md](remote/README.md)。
- **Windows WSL**：配置 `TOKEN_USAGE_WSL_DISTRO`、`TOKEN_USAGE_WSL_USER` 或 `TOKEN_USAGE_WSL_HOME` 以发现运行中的 WSL 发行版工具。若 Windows 无法通过 `\\wsl$` 读取活跃的 SQLite 数据库，请在 WSL 内部直接运行便携终端版。详见 [docs/source-integrations.md](docs/source-integrations.md)。

</details>

---

## License

[MIT](LICENSE)

---

<div align="center">

**All-Token-Usage** —— 跨本机工具与远程主机，精确追踪每一份 AI Token 消耗。

<a href="https://github.com/ReFac/All-Token-Usage">GitHub</a> · <a href="https://github.com/ReFac/All-Token-Usage/releases/latest">Releases</a> · <a href="https://github.com/ReFac/All-Token-Usage/issues">Issues</a>

</div>
