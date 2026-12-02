# Windows 和 Ubuntu 桌面版

[English](README.md)

两个平台共用一套 Electron 界面和采集器。本机的桌面版与便携终端版共用用量记录、账户、价格、SSH 主机和设置。

## 安装

预构建桌面安装包适用于 64 位 Intel 和 AMD 设备（x64）。

- **Windows**。下载并运行 [Windows 安装程序](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-windows-x64.exe)，然后从开始菜单打开 **All Token Usage**。
- **Ubuntu 24.04 及以上**。下载 [Ubuntu 软件包](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-ubuntu-x64.deb)，用系统安装器打开，或在下载目录执行 `sudo apt install ./All-Token-Usage-ubuntu-x64.deb`。
- **Ubuntu AppImage**。下载[便携 AppImage](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-ubuntu-x64.AppImage)，执行 `chmod +x All-Token-Usage-ubuntu-x64.AppImage` 后打开。需要持久化采集 Hook 时使用 DEB 版。

ARM64 设备可下载[便携终端与 SSH 版](https://github.com/ReFac/All-Token-Usage/releases/latest/download/All-Token-Usage-server.zip)，也可按[本地构建说明](#本地构建)编译桌面版。

采集运行环境随安装包提供。SSH 使用系统的 OpenSSH 客户端。已检测到但无权读取的 Grok Build 账户用量，可在「账户 → Grok Build」配置本人授权的会话凭据。

## 设置与更新

「设置 → 通用」可分别为窗口和系统托盘选择主题与材质。Windows 和 Ubuntu 的毛玻璃效果由 Electron 绘制。Ubuntu 的托盘图标由桌面环境提供。在「设置 → 通用 → 应用更新」检查并验签 GitHub 安装包。Ubuntu 的 DEB 更新由系统安装器完成。

## 本地构建

在目标 Windows 或 Ubuntu 机器上安装与架构（x64 或 ARM64）一致的 Node.js 22.12 及以上版本、Python 3.14 和 Rust 稳定版，然后在仓库根目录执行以下命令。

```sh
python -m pip install pyinstaller==6.22.3
python desktop/scripts/freeze.py
cd desktop
npm ci
npm run dist
```

安装包位于 `desktop/dist`。[Desktop installers 工作流](../.github/workflows/desktop.yml) 会分别构建 Windows 和 Ubuntu 的 x64 安装包，安装并启动应用，通过验证后上传构建产物。
