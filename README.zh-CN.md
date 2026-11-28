# Clis-Token-Usage

[English](README.md)

在 macOS 上按 CLI、对话和模型追踪 Token 用量与 API 估算费用。完整版和 Terminal 版共用历史、设置、官方价格与 SSH 主机。默认英文，可切换简体中文。外观支持深色、浅色和跟随系统。

## 安装

从 [GitHub Releases](https://github.com/ReFac/Clis-Token-Usage/releases/latest) 下载对应版本。

- **macOS 完整版**支持 macOS 26 及以上、Apple Silicon。解压 `Clis-Token-Usage-macOS-arm64.zip`，将应用放入「应用程序」并打开。首次启动会安装 `~/.local/bin/token-usage`。
- **Terminal 版**也支持 macOS 26 及以上、Apple Silicon。解压 `Clis-Token-Usage-terminal-macOS-arm64.zip`，将 `token-usage` 安装到 `~/.local/bin`，可用 `token-usage help` 查看命令。
- **SSH 服务端**运行在有 Python 3.9 及以上的 macOS、Linux 或 Windows 主机。解压 `Clis-Token-Usage-server.zip` 后，在 macOS 或 Linux 执行 `./install.sh`，在 Windows PowerShell 执行 `.\install.ps1`。随后在 macOS 客户端添加 SSH 主机。 [服务端安装指引](remote/README.md)

发行页提供 `SHA256SUMS.txt`。如果 macOS 要求手动批准应用，请先校验下载，再到「系统设置 → 隐私与安全性」选择「仍要打开」。

## 查看用量

总览展示每日活动、Token 构成、各 CLI 用量与各模型费用。默认显示最近用过的三个模型，展开后可查看其余模型。在总览切换到某个 CLI，可以按日、模型和项目查看用量，并单独开关图表中的输入、输出、缓存和推理。

菜单栏可查看账户已用或剩余比例，展开提供商可看其报告的配额周期和重置时间。五小时、每周和套餐等周期随账户和提供商而定。Cursor 的账户用量与对话 Token 由不同来源提供。 [Cursor 采集指南](docs/cursor-usage.md) · [配额配置说明](docs/account-quotas.md)

每个 CLI 的 Token 和配额检测间隔都以分钟设置。`4.5`、`4"30` 和 `4'30"` 都表示 4 分 30 秒。

## 自动更新

完整版默认从公开 GitHub Releases 自动检查并安装新版本。也可在「设置 → 应用更新」中立即检查，选择「安装并重新启动」。应用下载并验签后替换原应用，重启后同步更新已安装的 Terminal 命令。

终端支持 `token-usage updates check` 和 `token-usage updates install`。v1.0.0 需先升级到 v1.1.0，后续版本即可通过更新器安装。
