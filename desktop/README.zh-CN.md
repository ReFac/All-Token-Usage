# Windows 和 Ubuntu 桌面版

[English](README.md)

两个平台共用一套 Electron 界面和采集器。本机的桌面版与便携终端版共用用量记录、账户、价格、SSH 主机和设置。

## 安装

从 [GitHub Releases](https://github.com/ReFac/All-Token-Usage/releases/latest) 下载对应架构的安装包。Intel 或 AMD 选 `x64`，ARM 设备选 `arm64`。

- **Windows**。运行 `All-Token-Usage-windows-ARCH.exe`，从开始菜单打开 **All Token Usage**。
- **Ubuntu 24.04 及以上**。打开 `All-Token-Usage-ubuntu-ARCH.deb` 安装，也可在下载目录运行下面的命令。ARM64 设备使用文件名带 `arm64` 的安装包。

```sh
sudo apt install ./All-Token-Usage-ubuntu-x64.deb
```

Ubuntu 也提供便携 AppImage。赋予 `All-Token-Usage-ubuntu-ARCH.AppImage` 执行权限后打开。需要持久化采集 Hook 时使用 DEB 版。

采集运行环境随安装包提供。SSH 使用系统的 OpenSSH 客户端。已检测到但无权读取的 Cursor 账户用量，可在「账户 → Cursor」配置本人授权的会话凭据。

## 设置与更新

「设置 → 通用」可分别为窗口和系统托盘选择主题与材质。Windows 和 Ubuntu 的毛玻璃效果由 Electron 绘制。Ubuntu 的托盘图标由桌面环境提供。在「设置 → 通用 → 应用更新」检查并验签 GitHub 安装包。Ubuntu 的 DEB 更新由系统安装器完成。

## 本地构建

在目标系统上使用 Node.js 22.12 及以上和 Python 3.14。

```sh
python -m pip install pyinstaller==6.22.3
python desktop/scripts/freeze.py
cd desktop
npm ci
npm run dist
```

安装包位于 `desktop/dist`。Windows 和 Ubuntu 的四组原生安装测试由仓库的 [Desktop installers](../.github/workflows/desktop.yml) 工作流运行。
