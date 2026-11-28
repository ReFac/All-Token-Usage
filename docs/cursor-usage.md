# Cursor CLI usage / Cursor CLI 用量

## English

Open the Cursor card under **Sources and quota** to check the CLI installation, see the usage source, or expand **Record Cursor CLI usage**. Verify the standalone Cursor CLI with `agent --version` after installation. [Cursor installation instructions](https://cursor.com/docs/cli/installation)

Copy the capture command from the card, or run the example below. `--mode ask` uses Cursor's read-only question mode. The app keeps the model when Cursor reports it. Automatically routed requests can still appear under **Unknown model**.

```sh
agent -p --mode ask --output-format stream-json 'Summarize this repository' | token-usage capture cursor
```

You can also import a saved structured CLI output file from the card. Interactive history can contain conversations and model settings without token counts, so those files cannot supply exact historical usage.

Account quota uses your current Cursor sign-in. If macOS restricts access to Keychain, select **Use Cursor sign-in…** on the card to authorize access in the macOS prompt.

Cursor Enterprise teams can import OTLP JSON or JSON Lines logs produced by an OpenTelemetry Collector. Enable `model_usage` to collect CLI model-call records. Use one collection source per conversation to avoid overlapping counts. [Cursor OpenTelemetry export](https://cursor.com/docs/enterprise/opentelemetry-export)

## 简体中文

打开「数据源与配额」中的 Cursor 卡片，可查看 CLI 安装状态、用量来源，以及「记录 Cursor CLI 用量」中的捕获和导入入口。安装独立的 Cursor CLI 后，可用 `agent --version` 验证。 [Cursor 官方安装说明](https://cursor.com/docs/cli/installation)

在终端运行复制的捕获命令，或执行下列示例。`--mode ask` 用于只读提问。CLI 报告模型时，应用会保留它，自动路由仍可能显示为未知模型。

```sh
agent -p --mode ask --output-format stream-json '概述这个仓库' | token-usage capture cursor
```

若已有结构化的 Cursor CLI 输出文件，可从卡片导入。普通的交互式历史文件可能只记录对话内容和模型设置，无法从这些文件回溯精确的 Token 用量。

Cursor 账户配额读取当前登录状态。若 macOS 阻止访问钥匙串，可在 Cursor 卡片中选择「使用 Cursor 登录状态…」并完成系统授权。

Cursor Enterprise 团队可以导入 OpenTelemetry Collector 输出的 OTLP JSON 或 JSON Lines 日志。启用 `model_usage`，应用会选取 CLI 的模型调用记录。一个会话选用一种采集来源，以免重叠计数。 [Cursor OpenTelemetry 文档](https://cursor.com/docs/enterprise/opentelemetry-export)
