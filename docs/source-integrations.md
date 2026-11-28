# Source integrations

Token Usage reads the usage records your tools write locally. You can optionally enable a lifecycle hook to make the running collector check a source sooner.

```sh
token-usage sources hooks codex status
token-usage sources hooks codex enable
token-usage sources hooks codex disable
```

Available hook IDs are `claude`, `codex`, `acode`, `gemini`, `opencode`, `openclaw`, `every-code`, `codebuddy`, `workbuddy`, `workbuddy-ai`, `grok`, and `omp`. The callback updates the time of an empty file. Token counts still come from the provider's local usage records. Restart the relevant tool or gateway if it loads hooks only at startup.

Token Usage adds an independent hook entry or plugin where the tool supports one. Codex, AStudio, and Every Code use a single TOML `notify` setting. If that setting already belongs to another integration, you can continue using passive collection. OpenClaw's automatic hook setup requires its settings to be valid JSON. OpenCode live notifications use the [V1 plugin API](https://opencode.ai/v1/docs/plugins/). Passive collection also works with supported OpenCode V2 usage files.

## Windows Subsystem for Linux

Windows first discovers tools that store data on Windows. To add supported sources inside a running WSL distribution, set the distribution and Linux username for the Terminal watcher or the SSH worker.

```powershell
$env:TOKEN_USAGE_WSL_DISTRO = "Ubuntu-24.04"
$env:TOKEN_USAGE_WSL_USER = "alex"
token-usage sources --all
```

If the Linux home is in a different location, set `TOKEN_USAGE_WSL_HOME` to its absolute path, for example `\\wsl$\Ubuntu-24.04\home\alex`. A directly selected source file or folder is also usable through `token-usage sources path ID PATH`. Windows 11's [`\\wsl.localhost` alias](https://learn.microsoft.com/en-us/windows/dev-environment/wsl-interop#access-linux-files-from-windows) may start the selected distribution when accessed. A named distribution uses `\\wsl$`, which is available while the distribution is running.

This discovery covers Devin, Claude Science, Kiro, Hermes Agent, OpenSquilla, GitHub Copilot, Copilot Chat telemetry, and Goose. If Windows cannot read an active SQLite database through WSL, run the Terminal edition inside the distribution. Fixture tests exercise provider discovery and queries using the Linux layout and verify UNC path encoding. Live WSL access depends on the host's WSL configuration and file permissions.

## Qoder credits

Qoder and Qoder CN quota use recent timestamped Qoder Desktop usage summaries. Plan and add-on credits appear separately when reported. Credits stay separate from per-conversation tokens. [Qoder credits documentation](https://docs.qoder.com/Credits), [Qoder CN usage documentation](https://docs.qoder.cn/en/cli/usage).
