# Windows and Ubuntu desktop editions

The Windows and Ubuntu editions share one Electron application. The bundled Python collector uses the same history, settings, pricing and SSH records as the portable `token-usage` command on that computer.

## Install

Download the installer for your operating system and architecture from [GitHub Releases](https://github.com/ReFac/All-Token-Usage/releases/latest). Choose `x64` for a 64-bit Intel or AMD machine and `arm64` for a 64-bit ARM machine.

- **Windows**. Open `All-Token-Usage-windows-ARCH.exe` and launch **All Token Usage** from Start.
- **Ubuntu 24.04 or later**. Install `All-Token-Usage-ubuntu-ARCH.deb` with Ubuntu's package installer or run the command below. Launch **All Token Usage** from the application menu.

```sh
sudo apt install ./All-Token-Usage-ubuntu-x64.deb
```

The Ubuntu AppImage is a portable download for a desktop configured to run AppImages. Give `All-Token-Usage-ubuntu-ARCH.AppImage` execute permission before opening it.

The installer bundles the collector and its Python runtime. The application uses Windows OpenSSH or Ubuntu's `openssh-client` to collect from saved SSH hosts.

## Build

Use Node.js 22.12 or later and Python 3.14 on the target operating system and architecture. From the repository root, run:

```sh
python -m pip install pyinstaller==6.22.3
python desktop/scripts/freeze.py
cd desktop
npm ci
npm run dist
```

The installers are written to `desktop/dist`. The [Desktop installers workflow](../.github/workflows/desktop.yml) installs and launches the native Windows installer and Ubuntu package in CI and uploads each platform's release files. The release publisher signs the resulting files with the project's Ed25519 release key.
