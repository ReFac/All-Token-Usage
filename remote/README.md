# SSH usage agent

Install the agent on the machine where the CLI sessions run. It needs Python 3.9 or later. Codex Zstandard archives need Python 3.14 or the `zstd` command on PATH.

## macOS and Linux

Copy this directory to the server and run:

```sh
./install.sh
```

The default destination is `~/.local/bin/token-usage-agent`. If non-interactive SSH sessions use a different PATH, give the installer an existing PATH directory as its first argument, or add `~/.local/bin` to the server's SSH command environment. For example, a system-wide installation can use `sudo ./install.sh /usr/local/bin`.

## Windows

Copy this directory to the server, install Python, and run the installer in PowerShell:

```powershell
.\install.ps1
```

It adds a per-user launcher to PATH. Start a new SSH session to test the launcher.

## Verify the connection

Run `ssh my-server token-usage-agent scan --provider codex` from the Mac. The agent writes a JSON array of usage records to stdout. Capture files can be placed under `Cursor` and `Grok` subdirectories of the directory configured by `TOKEN_USAGE_CAPTURE_DIR`. The agent also reads native sources in the SSH account's home directory.

The Mac's Terminal edition uses your standard OpenSSH configuration. To select another file, run `TOKEN_USAGE_SSH_CONFIG=/absolute/path/to/ssh_config token-usage remote scan`. The alternate configuration can define the host alias, port, identity, and known-hosts file.

Provider IDs are `codex`, `claude`, `grok`, `cursor`, `antigravity`, `opencode`, `zcode`, and `kimi`. Run without `--provider` to return records across all supported sources.
