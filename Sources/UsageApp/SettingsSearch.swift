import UsageCore

enum SettingsLocation: String, CaseIterable, Identifiable {
    case appearance, launch, terminal, updates, activity, overviewLayout, accounts, menu, menuTokens, menuProviders, sidebar
    case liveSpeed, polling, remote, pricing

    var id: Self { self }

    var page: SettingsPage {
        switch self {
        case .appearance, .launch, .terminal, .updates: .general
        case .activity, .overviewLayout: .layout
        case .accounts: .accounts
        case .menu, .menuTokens, .menuProviders: .menuBar
        case .sidebar: .sidebar
        case .liveSpeed, .polling: .checks
        case .remote: .remote
        case .pricing: .pricing
        }
    }

    func title(_ language: AppLanguage) -> String {
        switch self {
        case .appearance: language.text("Appearance, language and widget materials", "外观、语言与小组件材质")
        case .launch: language.text("Menu bar and Dock icons", "菜单栏与程序坞图标")
        case .terminal: language.text("Install the Terminal command", "安装终端命令")
        case .updates: language.text("App updates", "应用更新")
        case .activity: language.text("Overview activity calendar", "概览活动日历")
        case .overviewLayout: language.text("Overview layout", "概览布局")
        case .accounts: language.text("Accounts and coding plans", "账户与编程套餐")
        case .menu: language.text("Menu bar appearance and quota labels", "菜单栏外观与配额标签")
        case .menuTokens: language.text("Menu bar tokens and activity calendar", "菜单栏用量与活动日历")
        case .menuProviders: language.text("Menu bar provider order", "菜单栏服务商顺序")
        case .sidebar: language.text("Floating sidebar", "悬浮侧栏")
        case .liveSpeed: language.text("Live CLI output update interval", "CLI 实时输出更新频率")
        case .polling: language.text("Usage and quota polling", "用量与配额检测频率")
        case .remote: language.text("Remote SSH hosts", "远程 SSH 主机")
        case .pricing: language.text("Official API prices", "官方 API 价格")
        }
    }

    func matches(_ query: String) -> Bool {
        let synonyms = switch self {
        case .appearance: "theme dark light system glass icon widgets UI 深色 浅色 液态玻璃 颜色 单色 透明"
        case .launch: "show hide dock status background 关闭 窗口 隐藏 后台"
        case .terminal: "token-usage cli 命令行"
        case .updates: "GitHub release download feed version 自动更新 版本 发布"
        case .activity: "heatmap months adaptive width square 每日活动 月份 正方形"
        case .overviewLayout: "arrange card grid drag module 自定义 拖拽 排版 模块"
        case .accounts: "login API keys quota manage account Codex Claude Kimi 额度 登录 API 密钥 管理账户"
        case .menu: "status compact text two lines speed pro 5h 套餐 配额 双行 速度"
        case .menuTokens: "host range heatmap trend models 主机 范围 模型 趋势"
        case .menuProviders: "reorder hide visibility sort plan 提供商 隐藏 排序"
        case .sidebar: "floating quota speed panel auto hide hover handle size edge display monitor left right 挂件 套餐 速度 自动隐藏 悬停 隐藏条 大小 边缘 显示器 左侧 右侧"
        case .liveSpeed: "output token speed tokens/s monitor devices host running conversations 输出 Token 速度 输出速度 测速 设备 主机 运行中的对话"
        case .polling: "minutes per-cli all apply 15 refresh 同步 分钟 一键"
        case .remote: "devices Linux Windows macOS connections SSH deploy 设备 连接 服务器"
        case .pricing: "DeepSeek Anthropic context long overflow rates cost cache 峰谷 成本 长上下文 溢出 费率"
        }
        let terms = [title(.english), title(.simplifiedChinese), page.title(.english), page.title(.simplifiedChinese), synonyms]
            .joined(separator: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { terms.localizedStandardContains($0) }
    }
}
