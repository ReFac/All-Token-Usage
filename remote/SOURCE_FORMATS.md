# Usage sources · 用量来源

The macOS app and Terminal edition discover supported local tools and usage files. The Terminal edition also runs on Linux and Windows with Python 3.9 or later. An SSH worker reads usage under the account that runs it and returns normalized records to the client.

macOS 应用和终端版会发现受支持的本机工具及用量文件。终端版还支持装有 Python 3.9 或更高版本的 Linux 和 Windows。SSH 采集器读取其运行账户下的用量文件，并将统一格式的记录返回给客户端。

## Discover and configure · 发现与配置

In the macOS app, choose **Sources** in the sidebar to see detected tools, add a source, hide or restore it, or select an alternate local data path. The equivalent Terminal commands are below. Removing a source stops collecting it. Restoring it returns it to its previous mode.

在 macOS 应用侧边栏选择**数据源**，可查看已发现的工具、手动添加来源、隐藏或恢复来源，以及指定其他本地数据路径。终端版提供下列对应命令。移除来源会停止采集它，恢复来源会回到移除前的模式。

```sh
token-usage sources --all
token-usage sources --search "gemini"
token-usage sources add gemini
token-usage sources path gemini /absolute/path/to/gemini
token-usage scan --provider gemini
token-usage sources remove gemini
token-usage sources restore gemini
```

Use an absolute path on the machine running the collector, including a drive or UNC path on Windows. Enter `-` to clear a path override. Run discovery on the SSH host to check what the SSH user can read. A tool can be detected before it has saved any measured usage.

请使用采集器所在机器上的绝对路径。Windows 可使用盘符路径或 UNC 路径。输入 `-` 可清除自定义路径。在 SSH 主机上运行发现命令，可查看该 SSH 账户可读取的数据。工具可能在写入首条实测用量之前就已被发现。

## Built-in readers · 内置读取器

Each entry below gives a CLI source ID and the usage files it reads. Paths starting with `~` are relative to the collecting account. `XDG_DATA_HOME` defaults to `~/.local/share` on Unix. Desktop data generally lives under `~/Library/Application Support` on macOS, `%APPDATA%` or `%LOCALAPPDATA%` on Windows, and `XDG_CONFIG_HOME` or `XDG_DATA_HOME` on Linux. Use a manual path if your tool moves its data.

下面列出终端命令中的来源 ID 和读取的用量文件。`~` 表示采集账户的主目录。Unix 上 `XDG_DATA_HOME` 默认为 `~/.local/share`。桌面工具通常使用 macOS 的 `~/Library/Application Support`、Windows 的 `%APPDATA%` 或 `%LOCALAPPDATA%`，以及 Linux 的 `XDG_CONFIG_HOME` 或 `XDG_DATA_HOME`。工具数据迁移后，可手动设置路径。

### Session logs · 会话日志

- **Codex (`codex`), AStudio (`acode`), Every Code (`every-code`)** read measured turn usage in rollout JSONL under `~/.codex`, `~/.acode`, or `~/.code`. Codex compressed archives need Python 3.14 or `zstd` in the Terminal edition. ／ 从这些目录的 rollout JSONL 读取每轮实测用量。终端版读取 Codex 压缩归档需 Python 3.14 或 `zstd`。
- **Claude Code (`claude`), CodeBuddy (`codebuddy`), WorkBuddy (`workbuddy`), WorkBuddy AI (`workbuddy-ai`)** read assistant usage in each tool's `projects/**/*.jsonl` history under `~/.claude`, `~/.codebuddy`, `~/.workbuddy`, or `~/.workbuddy-ai`. ／ 读取各自目录下 `projects/**/*.jsonl` 历史中的助手用量。
- **Grok Build (`grok`)** uses `usage.json`, `updates.jsonl`, and captured telemetry with token measurements. **Gemini CLI (`gemini`)** reads per-message tokens from `~/.gemini/tmp/*/chats/session-*.json` or matching JSONL. ／ Grok Build 读取用量账本、会话更新和带 Token 用量的采集记录；Gemini CLI 读取本地会话文件中的逐条消息用量。
- **OpenClaw (`openclaw`), pi (`pi`), Dots (`dots`), oh-my-pi (`omp`), OmO (`omo`), Prime Agent (`prime-agent`), DeepAI Code (`deepai`), MiniMax Code (`minimax-code`)** read JSONL with measured assistant-message usage. OpenClaw uses `~/.openclaw/agents/*/sessions`. pi and Dots share `~/.pi/agent/sessions`; Dots is identified by its provider marker. oh-my-pi and OmO use `~/.omp/agent/sessions` and `~/.omo/agent/sessions`. Prime Agent uses `~/.prime/agent/sessions`. DeepAI Code and MiniMax Code use their own agent session trees under `~/.deepai-code/userdata` and `~/.minimax`. ／ 从各自的 JSONL 会话读取助手消息的实测用量。pi 和 Dots 共用目录，并通过供应商标记区分。
- **Kimi CLI / Kimi Code (`kimi`)** reads measured usage from current `~/.kimi-code/sessions` or legacy `~/.kimi/sessions`. **Command Code (`command-code`)** reads saved project events under `~/.commandcode/projects`. **Muse Code (`muse`)** reads session events in `$XDG_DATA_HOME/muse`. ／ 分别读取 Kimi 新旧会话目录、Command Code 项目事件和 Muse 会话事件中的实测用量。
- **Craft Agents (`craft`), Droid (`droid`), Reasonix (`reasonix`)** read measured counters from Craft workspace sessions, Droid's `~/.factory/sessions/**/*.settings.json`, and Reasonix telemetry sidecars in `~/.reasonix`. **Cline CLI v3 (`cline`)** reads usage metadata in `~/.cline/data/sessions/*/*.messages.json`. **DeepSeek Harness (`dsh`)** reads session events in `~/.dsh/sessions`, including compressed files when a Zstandard reader is available. ／ 读取 Craft 工作区会话、Droid 设置文件、Reasonix 遥测文件、Cline 会话消息和 DeepSeek Harness 会话事件中的实测计数。有 Zstandard 读取器时可读取压缩会话。
- **LM Studio (`lmstudio`)** reads finalized API responses containing `usage` under `~/.lmstudio/server-logs`. Sessions can be joined when the server logs a conversation ID or a response link. ／ 读取本地服务日志中已完成且含 `usage` 的 API 响应。有会话 ID 或响应关联时，可合并同一会话。

### Databases, editor data, and telemetry · 数据库、编辑器数据与遥测

- **OpenCode (`opencode`)** reads its SQLite databases and legacy JSON storage under `$XDG_DATA_HOME/opencode`. **Kilo CLI (`kilo-cli`), Mimo Code (`mimo`), DuMate (`dumate`)** read their own OpenCode-family SQLite stores. ／ OpenCode 读取自身的 SQLite 和旧版 JSON 用量。Kilo CLI、Mimo Code 和 DuMate 读取各自的 OpenCode 系列数据库。
- **Antigravity (`antigravity`)** reads measured generations in supported `~/.gemini/antigravity*` conversation databases and transcript logs. **ZCode (`zcode`)** reads `~/.zcode/cli/db/db.sqlite` and model-I/O rollouts. ／ Antigravity 读取受支持的会话数据库和会话日志；ZCode 读取 CLI 数据库和模型 I/O 日志。
- **Grok Build (`cursor`)** discovers IDE chat metadata in local workspace data. Measured tokens come from supported Grok Build hooks, structured CLI output piped into `token-usage capture cursor`, or authorized telemetry exports. Account-wide usage stays separate when the dashboard lacks conversation IDs. ／ Grok Build 可发现本地 IDE 会话。实测 Token 来自受支持的 Hook、传入 `token-usage capture cursor` 的结构化 CLI 输出，或授权的遥测导出。缺少会话 ID 的账户级用量会单独显示。[Grok Build usage setup / Grok Build 用量设置](https://github.com/ReFac/All-Token-Usage/blob/main/docs/cursor-usage.md)
- **Kiro (`kiro`)** reads linked editor and CLI SQLite records and supported `~/.kiro/sessions` history. The recorded session must contain token measurements. ／ 读取可关联的编辑器和 CLI SQLite 记录及受支持的会话历史。会话需含实测 Token。
- **GitHub Copilot App / CLI (`copilot`)** reads the local `~/.copilot/session-store.db` and `data.db`. **GitHub Copilot Chat / Legacy CLI (`copilot-chat`)** reads explicit local OTel usage exports, including a file selected through `COPILOT_OTEL_FILE_EXPORTER_PATH`. ／ App 和 CLI 读取本地 SQLite；Chat 和旧版 CLI 读取显式写出的本地 OpenTelemetry 文件。
- **Kilo Code (`kilocode`), Roo Code (`roocode`)** read per-message usage in the corresponding editor extension's `globalStorage/.../tasks/*/ui_messages.json`. ／ 从各自编辑器扩展的任务消息文件中读取逐条用量。
- **OpenSquilla (`opensquilla`)** reads finalized request usage from its local `state/sessions.db`. **Hermes Agent (`hermes`)** reads `~/.hermes/state.db`. **Goose (`goose`)** reads its local `sessions/sessions.db`. **Devin (`devin`)** reads measured CLI messages from `$XDG_DATA_HOME/devin/cli/sessions.db`. **Claude Science (`claude-science`)** reads frame counters from `~/.claude-science` Operon SQLite databases. ／ 从各自的本地会话或运行数据库读取实测用量。
- **Qoder (`qoder`), Qoder CN (`qoder-cn`)** read measured assistant usage in their desktop SQLite cache. Separately, a recent timestamped desktop log can show plan and add-on credits without account credentials. ／ 从桌面 SQLite 缓存读取实测助手用量。有最近带时间戳的桌面日志时，还可读取套餐与附加额度，无需账户凭证。[Qoder credits / Qoder 额度](https://docs.qoder.com/Credits)
- **Zed Agent (`zed`), Unsloth Studio (`unsloth`), AnythingLLM Desktop (`anythingllm`)** read their local agent-thread or chat SQLite stores when token counters are available. Some Zed builds store compressed thread data. **MiniMax (`minimax`)** exposes plan quota; its CLI conversation source is **MiniMax Code (`minimax-code`)**. ／ 在数据库含实测 Token 时读取本地线程或聊天用量。部分 Zed 版本的线程数据需要解压。MiniMax 显示套餐额度，MiniMax Code 则采集 CLI 会话。

### Authorized exports · 授权导出

**TRAE International (`trae`) and TRAE Work CN (`trae-cn`)** accept a user-selected authorized usage export. Add the source and select a supported JSON or JSONL file. The reader accepts normalized records or a TRAE Enterprise response with `session_id`, `model_name`, `start_time`, and measured `usage`. Exports work without a separate runtime or sign-in.

**TRAE 国际版（`trae`）和 TRAE Work CN（`trae-cn`）**支持用户主动选择的授权用量导出。添加来源并选择 JSON 或 JSONL 文件。可读取统一格式的记录，或含有 `session_id`、`model_name`、`start_time` 及实测 `usage` 的 TRAE 企业版会话统计。使用导出文件无需额外运行时或登录。[TRAE Enterprise session usage / TRAE 企业版会话用量](https://docs.trae.cn/enterprise_query-usage-details-by-session-id)

For **TRAE International**, supply your authorized 64-digit hexadecimal SQLCipher key through the collector's `TOKENTRACKER_TRAE_SQLCIPHER_KEY` environment variable. The collector also needs a SQLCipher 4 command-line runtime with JSON output on its `PATH`. Use `TOKENTRACKER_TRAE_DB` for an absolute database path or `TOKENTRACKER_TRAE_HOME` for a TRAE data directory. The local query reads session IDs, model metadata, and measured counters from supported `chat_turn` tables. A key whose format or database is incompatible requires a compatible export. [SQLCipher 4 documentation](https://www.zetetic.net/sqlcipher/sqlcipher-api/)

**TRAE 国际版**可通过采集器进程的 `TOKENTRACKER_TRAE_SQLCIPHER_KEY` 环境变量提供自己有权使用的 64 位十六进制 SQLCipher 密钥。采集器的 `PATH` 中还需有支持 JSON 输出的 SQLCipher 4 命令行运行时。用 `TOKENTRACKER_TRAE_DB` 指定数据库绝对路径，或用 `TOKENTRACKER_TRAE_HOME` 指定 TRAE 数据目录。本地查询只读受支持的 `chat_turn` 表中的会话 ID、模型和实测计数。若密钥格式或数据库不兼容，可改用兼容的导出文件。

**TRAE Work CN** supports an optional Enterprise Flagship query for one selected member. Set `TOKEN_USAGE_TRAE_CN_ACCESS_TOKEN` to a current bearer with `statistics:read` and `TOKEN_USAGE_TRAE_CN_MEMBER_ID` to the member's ID. The collector queries the last 30 days of Work activity at the official default enterprise console host. Consumer accounts and enterprises with a dedicated domain can use an authorized export. Keep credentials in the local collector process's environment. A worker on another host needs its own opt-in configuration. [TRAE Enterprise permissions](https://docs.trae.cn/enterprise_authentication) · [Usage details by member](https://docs.trae.cn/enterprise_query-usage-details-by-member)

**TRAE Work CN** 可选用企业旗舰版接口查询一个指定成员。将具有 `statistics:read` 权限的有效访问令牌和成员 ID 分别设置在 `TOKEN_USAGE_TRAE_CN_ACCESS_TOKEN` 与 `TOKEN_USAGE_TRAE_CN_MEMBER_ID` 中。采集器向官方默认企业控制台查询最近 30 天的 Work 用量。个人账户和使用专属域名的企业可改用授权导出。凭证仅配置在本机采集器的进程环境中。远程主机上的采集器需要单独启用。[TRAE 企业版鉴权](https://docs.trae.cn/enterprise_authentication) · [按成员查询用量明细](https://docs.trae.cn/enterprise_query-usage-details-by-member)

## Hooks, WSL, and credit details · Hook、WSL 和额度说明

Hooks are opt-in. They request an earlier scan from the running collector. Windows can add supported WSL sources by selecting a distribution and Linux user or supplying a WSL home path. For the supported hook IDs, configuration details, WSL commands, and Qoder credit behavior, see the integration guide.

Hook 需主动启用，用于提醒正在运行的采集器尽早扫描。Windows 可指定发行版和 Linux 用户来添加受支持的 WSL 来源，也可直接指定 WSL 主目录。支持 Hook 的工具、配置方法、WSL 命令和 Qoder 额度说明详见集成指南。[Source integrations / 来源集成指南](https://github.com/ReFac/All-Token-Usage/blob/main/docs/source-integrations.md)

A missing model is shown as unknown where the file provides only a measured session total. The collector accepts exact recorded token counts; older formats can omit cache, reasoning, or per-model fields.

只有会话 Token 总量且未记录模型时，模型会显示为未知。采集器使用文件记录的精确 Token 数量，部分旧版格式可能缺少缓存、推理或逐模型字段。

Format reference / 格式参考 [TokenTracker, source revision `c638d187` (MIT)](https://github.com/xiufengsun/TokenTracker/tree/c638d187a3774754bcac824fcaee28bd9de86cb1).
