# Portable Terminal and SSH collector

The same Rust Terminal CLI runs on Linux x64 and ARM64, Windows x64 and ARM64, and Apple silicon macOS 26 or later. It reads the shared usage history and settings. Native collectors still handle provider discovery, authentication, and SSH. The standalone Linux and Windows installers require Python 3.9 or later for the collector. Codex Zstandard archives require Python 3.14 or the `zstd` command.

## Install

Choose a platform ZIP from Releases. On Linux, extract it and run `./install.sh`. The default destination is `~/.local/bin`. For a different location, pass an existing PATH directory as the first argument.

On Windows, run `.\install.ps1` in PowerShell. It installs `token-usage.exe` for the current user and adds its directory to the user's PATH. Open a new shell after installation.

Each installation includes `token-usage` for reports, settings, accounts, coding plans, import/export, and SSH operations. It also includes `token-usage-agent` for older clients. Use `token-usage help`, `token-usage help account`, or `token-usage help plan configure` for command syntax. The portable update installer requires OpenSSL 3 on PATH to verify signatures for new public releases.

## Build

With stable Rust installed, run `cargo build --release --locked --manifest-path terminal/Cargo.toml` from the repository root. To package a Linux or Windows build for installation, run `python3 Scripts/package-terminal.py --binary PLATFORM=PATH --output ARCHIVE.zip`. The platform ID is `linux-x64`, `linux-arm64`, `windows-x64`, or `windows-arm64`. On macOS, `Scripts/package.sh` builds the Swift adapter and Rust binary together. Set `TERMINAL_SERVER_BIN_DIR` to a directory containing `PLATFORM/token-usage` or `PLATFORM/token-usage.exe` to include other platform builds in the combined server archive and the signed update manifest.

## Deploy from the macOS client

On the Mac, run `token-usage remote discover` to find aliases from OpenSSH config, including its Include files. In the desktop app, choose the host under **Remote Hosts**. The client connects with the current user's OpenSSH configuration and transfers its bundled portable runtime to the verified host when needed.

Use a regular OpenSSH connection to establish host trust and sign in first. Install Python 3.9 or later on the destination if needed. The transferred collector runs as the SSH user, reads that user's CLI history, and returns normalized usage records.

```sh
token-usage remote add build-host
token-usage remote deploy build-host
token-usage remote scan --provider codex
```

For a manually installed collector, `ssh build-host token-usage-agent scan --provider codex` returns normalized JSON. Make sure its launcher directory is on the non-interactive SSH PATH. Set the optional `TOKEN_USAGE_SSH_CONFIG` environment variable to an absolute path to use a separate OpenSSH configuration.

## Sources and display preferences

Run `token-usage sources --all --search NAME` to search the catalog. Use `sources add ID [PATH]`, `sources remove ID` and `sources restore ID` to edit the shared selection. Model reports accept `--from` and `--until` as local dates or timestamps with offsets. Run `token-usage settings --help` for surface, menu, display columns and polling settings. [Collection formats and limitations](SOURCE_FORMATS.md)
