# Grok Build usage / Grok Build 用量

## English

Open the Grok Build card under **Sources and quota** to check the CLI installation, manage desktop capture, or expand **Record legacy CLI usage**. Verify the legacy Cursor CLI with `agent --version` after installation. [Grok Build installation instructions](https://docs.grok.com/build/agents-window/help/getting-started/install)

### Desktop conversations

The app indexes local Grok Build IDE conversations and displays a family in history once it or a child reports positive token usage. Only measured members appear in the details. The app reads completed-turn token counters from Grok Build's retained desktop hook logs when available. Select **Enable** next to **Grok Build desktop capture**, or run `token-usage cursor-hooks enable`, to keep future reported counters independently of Grok Build's log rotation. The hook keeps the conversation and generation IDs, reported model, timestamp, and token counts. Existing hooks stay configured. Use **Disable** or `token-usage cursor-hooks disable` to remove this app's hook. [Grok Build hooks documentation](https://docs.grok.com/build/agents-window/hooks)

Grok Build's desktop completion hook covers the parent agent. Earlier conversation metadata may have no counters, subagent tokens may only appear in request telemetry, and a routed model may appear as **Unknown model**. When sources overlap for one host, conversation, and UTC day, request telemetry takes precedence over desktop turn counters, followed by dashboard-linked records. A day with partial coverage in its higher-priority source can therefore show a partial total. [Grok Build support on hook counters](https://forum.cursor.com/t/real-time-cost-governance-using-cursor-hooks/178548)

The SSH collector also reads Grok Build desktop conversation and subagent metadata, including conversations with missing token counts. History is kept by SSH host. Older workers still supply their available token usage, and unavailable inventory reads keep the last successful metadata for that host.

### CLI conversations and account exports

Copy the capture command from the card, or run the example below. `--mode ask` uses Grok Build's read-only question mode. The app keeps the model when Grok Build reports it. Automatically routed requests can still appear under **Unknown model**.

```sh
agent -p --mode ask --output-format stream-json 'Summarize this repository' | token-usage capture cursor
```

You can also import a saved structured CLI output file from the card. Interactive history can contain conversations and model settings without token counts, so those files cannot supply exact historical usage.

Account quota uses your current Grok Build sign-in. If macOS restricts access to Keychain, select **Use Grok Build sign-in…** on the card to authorize access in the macOS prompt.

To load an account export, open Grok Build **Dashboard → Usage → Export CSV**, then select **Import Grok Build usage CSV…** on the Grok Build card or run `token-usage import FILE.csv --provider cursor`. View the report under **Grok Build account activity** or with `token-usage cursor-usage --imported`. Standard CSV exports contain counts by billing event and model. The imported report is shown separately from live account activity and local conversation totals. [Grok Build dashboard export instructions](https://forum.cursor.com/t/new-spending-usage-tabs-no-longer-shows-spent/166548/6)

Grok Build Enterprise teams can import OTLP JSON or JSON Lines logs produced by an OpenTelemetry Collector. Enable `model_usage` to collect CLI model-call records. Use one collection source per conversation to avoid overlapping counts. [Grok Build OpenTelemetry export](https://cursor.com/docs/enterprise/opentelemetry-export)

## 简体中文

打开「数据源与配额」中的 Grok Build 卡片，可查看 CLI 安装状态、管理桌面端采集，以及在「记录旧版 CLI 用量」中查看捕获和导入入口。安装旧版 Cursor CLI 后，可用 `agent --version` 验证。 [Grok Build 官方安装说明](https://docs.grok.com/build/agents-window/help/getting-started/install)

### 桌面端对话

应用会索引本机 Grok Build IDE 对话。主对话或子代理产生正数 Token 后，该组才会出现在历史中，详情中仅显示有用量的成员。应用会读取 Grok Build 保留的桌面端钩子日志中已完成轮次的 Token 计数。在「Grok Build 桌面端采集」旁选择「启用」，或运行 `token-usage cursor-hooks enable`，即可保存之后报告的计数，不受 Grok Build 日志轮换影响。钩子只保存对话和生成 ID、报告的模型、时间戳和 Token 计数，并保留现有钩子配置。选择「关闭」或运行 `token-usage cursor-hooks disable` 可移除此应用的钩子。 [Grok Build 钩子文档](https://docs.grok.com/build/agents-window/hooks)

桌面端完成钩子覆盖主智能体。旧对话可能只有会话信息，子智能体用量可能只出现在请求级遥测中，路由模型也可能显示为「未知模型」。对于同一主机、对话和 UTC 日期，请求遥测优先于桌面端轮次计数，其次是能匹配对话的账户面板记录。若当天优先来源覆盖不全，显示的总量也可能不完整。 [Grok Build 关于钩子计数的说明](https://forum.cursor.com/t/real-time-cost-governance-using-cursor-hooks/178548)

SSH 采集器也会读取 Grok Build 桌面端对话和子智能体信息，包括缺少 Token 计数的对话，并按主机保存。旧版采集器仍能提供已有的用量记录。如果暂时无法读取对话信息，应用会保留该主机上次成功读取的结果。

### CLI 对话和账户导出

在终端运行复制的捕获命令，或执行下列示例。`--mode ask` 用于只读提问。CLI 报告模型时，应用会保留它，自动路由仍可能显示为未知模型。

```sh
agent -p --mode ask --output-format stream-json '概述这个仓库' | token-usage capture cursor
```

若已有结构化的 Grok Build CLI 输出文件，可从卡片导入。普通的交互式历史文件可能只记录对话内容和模型设置，无法从这些文件回溯精确的 Token 用量。

Grok Build 账户配额读取当前登录状态。若 macOS 阻止访问钥匙串，可在 Grok Build 卡片中选择「使用 Grok Build 登录状态…」并完成系统授权。

在 Grok Build 的「Dashboard → Usage → Export CSV」导出用量文件后，可在 Grok Build 卡片中选择「导入 Grok Build 用量 CSV…」，或运行 `token-usage import FILE.csv --provider cursor`。在「Grok Build 账户活动」中查看导入的报告，或运行 `token-usage cursor-usage --imported`。标准 CSV 包含计费事件和模型的 Token 计数，导入报告与实时账户以及本机对话用量分开显示。 [Grok Build 账户面板导出说明](https://forum.cursor.com/t/new-spending-usage-tabs-no-longer-shows-spent/166548/6)

Grok Build Enterprise 团队可以导入 OpenTelemetry Collector 输出的 OTLP JSON 或 JSON Lines 日志。启用 `model_usage`，应用会选取 CLI 的模型调用记录。一个会话选用一种采集来源，以免重叠计数。 [Grok Build OpenTelemetry 文档](https://cursor.com/docs/enterprise/opentelemetry-export)
