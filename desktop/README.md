# Windows and Ubuntu desktop editions

The Windows and Ubuntu editions share one Electron application. The bundled Python collector uses the same history, settings, pricing and SSH records as the portable `token-usage` command on that computer.

## Install

Prebuilt desktop installers are available for 64-bit Intel and AMD computers (x64).

- **Windows**. Download and run the [Windows installer](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-windows-x64.exe), then open **All Token Usage** from Start.
- **Ubuntu 24.04 or later**. Download the [Ubuntu package](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-ubuntu-x64.deb) and open it with the package installer. From the download directory, you can also run `sudo apt install ./All-Token-Usage-ubuntu-x64.deb`.
- **Ubuntu AppImage**. Download the [portable AppImage](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-ubuntu-x64.AppImage), run `chmod +x All-Token-Usage-ubuntu-x64.AppImage`, and open it.

On ARM64, install the [portable Terminal and SSH edition](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-server.zip) or follow the [desktop build instructions](#build).

The installer bundles the collector and its Python runtime. The application uses Windows OpenSSH or Ubuntu's `openssh-client` to collect from saved SSH hosts.

## Build

Build on Windows or Ubuntu using the target architecture (x64 or ARM64). Install Node.js 22.12 or later, Python 3.14, and stable Rust for that architecture, then run these commands from the repository root.

```sh
python -m pip install pyinstaller==6.22.3
python desktop/scripts/freeze.py
cd desktop
npm ci
npm run dist
```

The installers are written to `desktop/dist`. The [Desktop installers workflow](../.github/workflows/desktop.yml) builds the Windows and Ubuntu x64 installers, launches the installed applications in CI, and uploads the packages for release. The release publisher signs the resulting files with the project's Ed25519 release key.
