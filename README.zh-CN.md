# All-Token-Usage

[English](README.md)

在 macOS 上按 CLI、对话和模型追踪 Token 用量与 API 估算费用。完整版和 Terminal 版共用历史、设置、官方价格与 SSH 主机。默认英文，可切换简体中文。外观支持深色、浅色和液态玻璃。

## 安装

从 [GitHub Releases](https://github.com/ReFac/All-Token-Usage/releases/latest) 下载对应版本。

- **Windows 和 Ubuntu 桌面版**使用一套 Electron 代码，支持 x64 与 ARM64。Ubuntu 支持 24.04 及以上。安装包自带采集器，和终端版共享用量及设置。[安装指南](desktop/README.zh-CN.md)
- **macOS 完整版**支持 macOS 26 及以上、Apple Silicon。解压 `All-Token-Usage-macOS-arm64.zip`，将 **All Token Usage.app** 放入「应用程序」并打开。首次启动会安装 `~/.local/bin/token-usage`。
- **Terminal 版**也支持 macOS 26 及以上、Apple Silicon。解压 `Clis-Token-Usage-terminal-macOS-arm64.zip`，将 `token-usage` 安装到 `~/.local/bin`，可用 `token-usage help` 查看命令。
- **便携 Terminal 版（原服务端）**支持 Linux、Windows 的 x64 与 ARM64，需要对应架构的 Python 3.9 及以上。Apple Silicon 上使用原生 Terminal 版。解压 `Clis-Token-Usage-server.zip` 后，在 macOS 或 Linux 执行 `./install.sh`，在 Windows PowerShell 执行 `.\install.ps1`。完整帮助可用 `token-usage help` 或 `token-usage help 命令` 查看。 [服务端安装指引](remote/README.md)

发行页提供 `SHA256SUMS.txt`。如果 macOS 要求手动批准应用，请先校验下载，再到「系统设置 → 隐私与安全性」选择「仍要打开」。

## 查看用量

总览和各 CLI 的用量页可查看缓存命中率、按模型估算的费用，以及已追踪的本机套餐剩余额度。费用列表默认展示最近用过的三个模型，展开后可查看其余模型。模型页支持按 Token、费用、缓存命中率、名称或最近使用时间升序和降序排列。Terminal 示例为 `token-usage models --sort cost --descending`。

用量图默认按天汇总。切换为「小时」或点击活动日历中的日期，可查看当天逐小时的分布。输入、输出、缓存和推理图例可单独开关。点击项目可打开该主机上该项目所有日期的对话。子代理归在主对话标题下，仅显示有正数 Token 记录的成员。如果只有子代理产生用量，仍保留主标题；整组没有用量时隐藏。打开对话可查看成员 ID、各模型费用和缓存命中率。Terminal 可用 `sessions --json` 或 `sessions --session ID` 查看同一份分组。

深色主题采用 VS Code Dark Modern 配色。「设置 → 外观」可切换官方标志的原色或单色样式，Terminal 对应指令为 `token-usage settings logo-style official|monochrome`。

从概览工具栏打开「自定义布局」，或进入「设置 → 布局」。启用后可显示、隐藏和排序模块，并选择栏数与间距。总体概览和单个 CLI 的概览各有独立布局。关闭自定义会恢复标准视图，保存的布局仍可重新启用。

菜单栏的精简和详细视图仅列出已启用配额追踪且已有读数的账户。选择提供商可在左侧查看各配额周期、剩余额度和重置时间。菜单栏高亮已用比例。若账户提供有效的 5 小时额度，默认显示该周期。可在「设置 → 菜单栏 → 优先显示的配额周期」改为优先显示其他周期，或运行 `token-usage settings quota-window other`。使用 `fiveHour` 可恢复默认值。在主窗口的「编程套餐配额」卡片可切换高亮已用或剩余，同一选择也用于数据源。「设置 → 菜单栏」可调整套餐列表开关、提供商顺序、可见项及状态栏文字。Terminal 可用 `token-usage settings menu-quota on|off` 开关套餐列表。图标沿用外观中的原色或单色设置。缓存命中率仅统计同时报告输入和命中计数的请求。 [Cursor 采集指南](docs/cursor-usage.md) · [配额配置说明](docs/account-quotas.md)

在「设置 → 检测频率」中，Token 用量和账户配额的默认检测间隔均为 15 分钟。可单独设置每个 CLI，也可一键应用到全部。`4.5`、`4"30` 和 `4'30"` 都表示 4 分 30 秒。关闭自动检测后仍可点击「立即更新」。Terminal 版可用 `token-usage refresh` 立即检测，也可用 `token-usage settings polling all both default` 将两项间隔恢复为 15 分钟。

## 菜单栏、小组件和模型

菜单栏图标旁可以显示今日或累计的估算成本。菜单栏上方可以切换「套餐」与「用量」。「套餐」显示已跟踪账户的额度和重置时间，「用量」显示可自定义的统计卡片、活动日历、趋势曲线和模型占比。将指针停在日历方格上即可看到日期和当天的 Token 用量。「自定义排序」支持拖拽。菜单栏单独排序，数据源与概览共用另一套顺序。

在「模型 → 列」选择需要查看的计数、缓存命中率、费用或活动指标。点击列标题依次按降序、升序和原有顺序排列。报表中的「时段 → 自定义」可指定起止日期和时间。

「设置 → 布局 → 活动日历范围」可选择 3–12 个月，默认 5 个月。此设置适用于菜单栏和概览「全部时间」的活动日历。选择「全部时间」时，概览的每日 Token 图表显示最近 30 天。

「设置 → 通用 → 外观」可为主窗口、菜单栏和小组件分别选择跟随系统、浅色或深色主题。每处也可以独立选择标准材质或液态玻璃。在 Mac 桌面右键选择「编辑小组件」，搜索 All Token Usage，可以添加 Token 总量、活动日历、用量概览、模型排行或账户配额。右键小组件可更改当前小组件的主题和材质。小组件显示本机最后一次同步的数据。

当前 macOS 发布包使用临时签名。测试中系统已注册小组件扩展，五种布局在桌面图库中的可见性仍待验证。如果图库中找不到应用，仍需使用 Developer ID 签名的构建验证。

数据源默认列出已检测和手动添加的工具，打开完整目录后可搜索全部 51 项。手动添加支持指定路径，移除后可恢复。已登录且有重置卡的 Codex 账户可在套餐菜单或 `token-usage account reset codex default` 中重置，两处都需要两次确认。[工具目录与采集限制](remote/SOURCE_FORMATS.md)

## 账户和 SSH

Kimi 会员配额支持 Kimi Code 登录和对应的控制台密钥，可显示官方接口返回的五小时窗口、共享月度额度及旧套餐的周额度。开放平台 API 另行计费。[Kimi 会员套餐](https://www.kimi.ai/membership/pricing)

在「设置 → 账户」添加并切换各 CLI 的配置。支持两种认证的 CLI 可选择账户登录或 API 密钥。切换会影响接下来的配额检查及用 `token-usage account run` 启动的新会话。Antigravity 还可使用 Gemini API 密钥或 gcloud。设置也可保存 Kimi 会员、GLM Coding Plan、OpenCode Go/Black 和 MiniMax 所需凭据。 [套餐与凭据说明](docs/account-quotas.md)

在「设置 → 远程主机」选择本机 OpenSSH 配置中的主机。成功验证主机和登录后，应用会通过 SSH 传输便携运行环境并开始采集。目标主机需要 Python 3.9 及以上。终端也可以通过 `token-usage remote discover` 和 `token-usage remote deploy 主机` 使用同样的功能。

## 自动更新

完整版默认从公开 GitHub Releases 自动检查并安装新版本。也可在「设置 → 应用更新」中立即检查，选择「安装并重新启动」。应用下载并验签后替换原应用，重启后同步更新已安装的 Terminal 命令。

已安装 **CLIs Token Usage.app** 的用户可通过同一个更新器升级到 **All Token Usage.app**，继续使用原有的用量历史和设置。

终端支持 `token-usage updates check` 和 `token-usage updates install`。v1.0.0 需先升级到 v1.1.0，后续版本即可通过更新器安装。
