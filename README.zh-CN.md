# Clis-Token-Usage

[English](README.md)

在 macOS 上按 CLI、对话和模型追踪 Token 用量与 API 估算费用。完整版和 Terminal 版共用历史、设置、官方价格与 SSH 主机。默认英文，可切换简体中文。外观支持深色、浅色和跟随系统。

## 安装

从 [GitHub Releases](https://github.com/ReFac/Clis-Token-Usage/releases/latest) 下载对应版本。

- **macOS 完整版**支持 macOS 26 及以上、Apple Silicon。解压 `Clis-Token-Usage-macOS-arm64.zip`，将应用放入「应用程序」并打开。首次启动会安装 `~/.local/bin/token-usage`。
- **Terminal 版**也支持 macOS 26 及以上、Apple Silicon。解压 `Clis-Token-Usage-terminal-macOS-arm64.zip`，将 `token-usage` 安装到 `~/.local/bin`，可用 `token-usage help` 查看命令。
- **便携 Terminal 版（原服务端）**支持 Linux、Windows 的 x64 与 ARM64，需要对应架构的 Python 3.9 及以上。Apple Silicon 上使用原生 Terminal 版。解压 `Clis-Token-Usage-server.zip` 后，在 macOS 或 Linux 执行 `./install.sh`，在 Windows PowerShell 执行 `.\install.ps1`。完整帮助可用 `token-usage help` 或 `token-usage help 命令` 查看。 [服务端安装指引](remote/README.md)

发行页提供 `SHA256SUMS.txt`。如果 macOS 要求手动批准应用，请先校验下载，再到「系统设置 → 隐私与安全性」选择「仍要打开」。

## 查看用量

总览展示每日活动、Token 构成、各 CLI 用量与各模型费用。默认显示最近用过的三个模型，展开后可查看其余模型。在总览切换到某个 CLI，可查看该 CLI 的缓存命中率和按小时汇总的用量，切换为按天汇总，并单独开关输入、输出、缓存和推理。点击活动日历中的日期，可查看当天的小时分布和各 CLI 用量。

对话历史按主机和项目归类，子代理收在所属的主对话内，打开后可查看各自的 ID 和用量。最近会话表列出最后活跃时间、项目、模型、事件、输入、输出和总计。Terminal 可用 `sessions --json` 查看成员 ID，用 `sessions --session ID` 查询主对话或子代理。

深色主题采用 VS Code Dark Modern 配色。「设置 → 外观」可切换官方标志的原色或单色样式，Terminal 对应指令为 `token-usage settings logo-style official|monochrome`。

从概览工具栏打开「自定义布局」，或进入「设置 → 布局」。启用后可显示、隐藏和排序模块，并选择栏数与间距。总体概览和单个 CLI 的概览各有独立布局。关闭自定义会恢复标准视图，保存的布局仍可重新启用。

菜单栏默认高亮已用比例，可切换为高亮剩余比例，展开提供商可看其报告的配额周期和重置时间。可自定义提供商顺序、菜单栏显示内容和精简或详细视图。缓存命中率按具备完整输入和命中计数的请求计算。五小时、每周和套餐等周期随账户和提供商而定。Cursor 的账户用量与对话 Token 由不同来源提供。 [Cursor 采集指南](docs/cursor-usage.md) · [配额配置说明](docs/account-quotas.md)

在「设置 → 检测频率」中，Token 用量和账户配额的默认检测间隔均为 15 分钟。可单独设置每个 CLI，也可一键应用到全部。`4.5`、`4"30` 和 `4'30"` 都表示 4 分 30 秒。关闭自动检测后仍可点击「立即更新」。Terminal 版可用 `token-usage refresh` 立即检测，也可用 `token-usage settings polling all both default` 将两项间隔恢复为 15 分钟。

## 账户和 SSH

Kimi 会员配额支持 Kimi Code 登录和对应的控制台密钥，可显示官方接口返回的五小时窗口、共享月度额度及旧套餐的周额度。开放平台 API 另行计费。[Kimi 会员套餐](https://www.kimi.ai/membership/pricing)

在「设置 → 账户」添加并切换各 CLI 的配置。支持两种认证的 CLI 可选择账户登录或 API 密钥。切换会影响接下来的配额检查及用 `token-usage account run` 启动的新会话。Antigravity 还可使用 Gemini API 密钥或 gcloud。设置也可保存 Kimi 会员、GLM Coding Plan、OpenCode Go/Black 和 MiniMax 所需凭据。 [套餐与凭据说明](docs/account-quotas.md)

在「设置 → 远程主机」选择本机 OpenSSH 配置中的主机。成功验证主机和登录后，应用会通过 SSH 传输便携运行环境并开始采集。目标主机需要 Python 3.9 及以上。终端也可以通过 `token-usage remote discover` 和 `token-usage remote deploy 主机` 使用同样的功能。

## 自动更新

完整版默认从公开 GitHub Releases 自动检查并安装新版本。也可在「设置 → 应用更新」中立即检查，选择「安装并重新启动」。应用下载并验签后替换原应用，重启后同步更新已安装的 Terminal 命令。

终端支持 `token-usage updates check` 和 `token-usage updates install`。v1.0.0 需先升级到 v1.1.0，后续版本即可通过更新器安装。
