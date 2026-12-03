# Portable Terminal and SSH collector

The same Rust Terminal CLI runs on Linux x64 and ARM64, Windows x64 and ARM64, and Apple silicon macOS 26 or later. It reads the shared usage history and settings. The Rust worker discovers installed tools, reads their usage, decompresses Codex archives, and handles SSH collection. The binary installers run on systems without Python.

## Install

Choose a platform ZIP from Releases. On Linux, extract it and run `./install.sh`. The default destination is `~/.local/bin`. For a different location, pass an existing PATH directory as the first argument.

On Windows, run `.\install.ps1` in PowerShell. It installs `token-usage.exe` for the current user and adds its directory to the user's PATH. Open a new shell after installation.

Each installation includes `token-usage` for reports, settings, accounts, coding plans, import/export, and SSH operations. It also includes `token-usage-agent` for older clients. Use `token-usage help`, `token-usage help account`, or `token-usage help plan configure` for command syntax. The updater verifies signed release archives using its built-in public key.

## Build

With stable Rust installed, run `cargo build --release --locked --manifest-path terminal/Cargo.toml` from the repository root. To package a Linux or Windows build for installation, run `cargo run --locked --release --manifest-path terminal/Cargo.toml --example package-terminal -- --binary PLATFORM=PATH --output ARCHIVE.zip`. The platform ID is `linux-x64`, `linux-arm64`, `windows-x64`, or `windows-arm64`. On macOS, `Scripts/package.sh` builds the Swift adapter and Rust binary together. Set `TERMINAL_SERVER_BIN_DIR` to a directory containing `PLATFORM/token-usage` or `PLATFORM/token-usage.exe` to bundle other platform workers in the Mac app, Mac Terminal and combined server archive. Installing the combined archive keeps matching workers available for offline SSH deployment.

## Deploy from the macOS client

On the Mac, run `token-usage remote discover` to find aliases from OpenSSH config, including its Include files. In the desktop app, choose the host under **Remote Hosts**. The client connects with the current user's OpenSSH configuration and transfers its bundled portable runtime to the verified host when needed.

Use a regular OpenSSH connection to establish host trust and sign in first. For macOS and Linux destinations, the client verifies and installs the matching Rust binary using the remote shell and SHA-256 utility. On Windows it uses PowerShell and verifies the staged executable. If a matching worker is missing locally, the client fetches and verifies the signed Terminal archive for its current version. A previously installed compatible collector can also serve existing clients. The worker reads the SSH user's CLI history and returns normalized usage records.

```sh
token-usage remote add build-host
token-usage remote deploy build-host
token-usage remote scan --provider codex
```

For a manually installed collector, `ssh build-host token-usage-agent scan --provider codex` returns normalized JSON. Make sure its launcher directory is on the non-interactive SSH PATH. Set the optional `TOKEN_USAGE_SSH_CONFIG` environment variable to an absolute path to use a separate OpenSSH configuration.

Scheduled Codex collection checks the last 7 days and consults Codex's session index for older conversations that have become active again. It checks 8–30 day directories every four usage intervals and older archives every 96 intervals. The default usage and quota interval is 15 minutes, 30 minutes on hosts with at most 4 GiB of memory, and 45 minutes below 2 GiB. The first sync fills history in batches, newest files first. Manual refresh checks older directories immediately. Unchanged transcripts stay out of the results. SSH collection progresses after the receiving device has saved the records.

Live output speed samples every 15 seconds by default, every 30 seconds with at most 4 GiB of memory, and every 60 seconds below 2 GiB. Run `token-usage settings live-speed 0.75 --host build-host` to make a remote collector sample every 45 seconds, or use `default` to restore its recommended interval.

## Sources and display preferences

Run `token-usage sources --all --search NAME` to search the catalog. Use `sources add ID [PATH]`, `sources remove ID` and `sources restore ID` to edit the shared selection. Model reports accept `--from` and `--until` as local dates or timestamps with offsets. Run `token-usage settings --help` for surface, menu, display columns and polling settings. [Collection formats and limitations](SOURCE_FORMATS.md)
