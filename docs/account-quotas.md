# Account quota setup

Quotas reflect the account and usage window reported by each provider. Set a separate polling interval for every CLI in **Settings → Polling**, or use `token-usage settings polling PROVIDER quota MINUTES`.

- **Codex** uses the locally installed, signed-in Codex app server. Expand its menu-bar row to see all windows the account reports. A plan may return a five-hour window, a weekly window, or both.
- **Antigravity** reads the per-model-group quotas from the locally installed, signed-in `agy -p /usage` command.
- **Claude Code** uses the active Claude Code account when its usage endpoint is available. It can also read a user-provided Claude Code statusline JSON snapshot at `~/Library/Application Support/CLI Token Usage/Captures/Claude/statusline.json`.
- **Grok** queries the installed Grok Build CLI for its account usage where supported. Check the CLI's usage view if the local release has no machine-readable response.
- **OpenCode Go and Black** use the OpenCode Go API key, the key OpenCode saved, or a legacy console session cookie. The OpenCode account card accepts a workspace override for console-based usage. [OpenCode Go](https://opencode.ai/docs/console/go/)
- **Kimi Coding Plan** uses the local Kimi sign-in or a Kimi Code key saved in Settings or provided as `KIMI_API_KEY`. [Kimi Code plan benefits](https://www.kimi.com/en/help/kimi-code/benefits)
- **GLM Coding Plan** uses the selected Z.AI or BigModel region and its Coding Plan API key. The environment alternatives are `ZAI_CODING_PLAN_API_KEY` and `ZAI_CODING_PLAN_REGION=cn` for BigModel. [ZCode configuration](https://zcode.z.ai/en/docs/configuration)
- **MiniMax** uses the selected region's plan key or signed-in console cookie. The group and model fields override the console lookup when applicable. [MiniMax Coding Plan](https://platform.minimax.io/subscribe/coding-plan)
- **Cursor** uses the saved Cursor sign-in to read the Cursor dashboard's reported plan and allowance categories. If macOS requires permission, open **Sources & Quota → Cursor** and select **Use Cursor sign-in…**. The `CURSOR_USAGE_COOKIE` environment variable remains available as an explicit override. [Cursor setup](cursor-usage.md)

Set optional environment variables in the environment that launches the app or Terminal tool. Terminal shell variables are inherited by commands launched in that shell and are generally absent from apps launched by Finder. Credentials are used for the relevant first-party usage endpoint and are excluded from the usage database and exports.

Named profiles use the provider's own CLI sign-in when created. A selected profile is used for quota checks and new commands started through `token-usage account run`. On macOS, the native Terminal and desktop app share settings under `~/Library/Application Support/CLI Token Usage`.
