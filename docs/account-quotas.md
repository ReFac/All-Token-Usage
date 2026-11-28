# Account quota setup

Quotas reflect the account and usage window reported by each provider. Set a separate polling interval for every CLI in **Settings → Polling**, or use `token-usage settings polling PROVIDER quota MINUTES`.

- **Codex** uses the locally installed, signed-in Codex app server. Expand its menu-bar row to see all windows the account reports. A plan may return a five-hour window, a weekly window, or both.
- **Antigravity** reads the per-model-group quotas from the locally installed, signed-in `agy -p /usage` command.
- **Claude Code** uses the active Claude Code account when its usage endpoint is available. It can also read a user-provided Claude Code statusline JSON snapshot at `~/Library/Application Support/CLI Token Usage/Captures/Claude/statusline.json`.
- **Grok** queries the installed Grok Build CLI for its account usage where supported. Check the CLI's usage view if the local release has no machine-readable response.
- **OpenCode** supports OpenCode Go quota. Set `OPENCODE_GO_API_KEY` if the key is unavailable in OpenCode's local auth store.
- **Kimi CLI** supports Kimi Code quotas when the process receives a Kimi Code key in `KIMI_API_KEY`.
- **ZCode** supports Z.ai Coding Plan with `ZAI_CODING_PLAN_API_KEY` or `ZAI_API_KEY`. For the BigModel China endpoint, set `ZAI_CODING_PLAN_REGION=cn`.
- **Cursor** uses the saved Cursor sign-in to read the Cursor dashboard's reported plan and allowance categories. If macOS requires permission, open **Sources & Quota → Cursor** and select **Use Cursor sign-in…**. The `CURSOR_USAGE_COOKIE` environment variable remains available as an explicit override. [Cursor setup](cursor-usage.md)

Set optional environment variables in the environment that launches the app or Terminal tool. Terminal shell variables are inherited by commands launched in that shell and are generally absent from apps launched by Finder. Credentials are used for the relevant first-party usage endpoint and are excluded from the usage database and exports.
