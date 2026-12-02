import Foundation

public extension AppLanguage {
    func quotaTitle(_ name: String) -> String {
        guard isChinese else { return name.replacingOccurrences(of: "Cursor Models", with: "Grok Build Models") }
        let names = [
            "Five-hour limit": "5 小时上限", "Weekly limit": "每周上限", "Monthly limit": "每月上限",
            "Daily limit": "每日上限", "Primary limit": "主要上限", "Secondary limit": "次要上限",
            "Monthly code limit": "每月编程上限", "Token limit": "Token 上限", "Usage limit": "用量上限",
            "Monthly membership credits": "每月会员共享额度",
            "Cursor Models": "Grok Build 模型", "Other Models": "其他模型", "Plan": "套餐",
            "On-demand limit": "按需用量上限",
        ]
        return name.components(separatedBy: " · ").map { names[$0] ?? $0 }.joined(separator: " · ")
    }

    func accountNote(_ message: String) -> String {
        guard isChinese else { return message.replacingOccurrences(of: "Cursor", with: "Grok Build") }
        switch message {
        case "The selected account configuration is unavailable.":
            return "无法读取所选账户的配置。"
        case AccountProbe.claudeGatewayMessage:
            return "Claude Code 正在使用 API 密钥或网关。查询订阅配额需登录 Anthropic 账户。"
        case "Account subscription quota is unavailable for this API or cloud credential.":
            return "此 API 或云端凭证无法读取账户订阅配额。"
        case "Kimi Open Platform is billed separately. Select Kimi Code API key in subscription settings to check membership quota.":
            return "Kimi 开放平台单独计费。如需查询会员配额，请在订阅设置中选择 Kimi Code API 密钥。"
        case "Kimi Code quota requires a Kimi Code Console API key. Open Platform keys are billed separately.":
            return "Kimi Code 配额需要 Kimi Code 控制台的 API 密钥。开放平台密钥单独计费。"
        case "Kimi Code account quota requires a current run of kimi login. View shared credits in Kimi Membership.":
            return "请运行 kimi login 以获取 Kimi Code 账户配额。可在 Kimi 会员页面查看共享额度。"
        case "Kimi Code returned no membership quota. Open Kimi Membership to view available credits.":
            return "Kimi Code 未返回会员配额。请打开 Kimi 会员页面查看可用额度。"
        case "Kimi Code did not return shared monthly credits. View them in Kimi Membership.":
            return "Kimi Code 未返回每月共享额度。请在 Kimi 会员页面查看。"
        case "The provider did not return account quota. Check your sign-in or API key.":
            return "服务商未返回账户配额。请检查登录状态或 API 密钥。"
        case "Cursor account quota is available in the Cursor dashboard.":
            return "可在 Grok Build 账户面板查看配额。"
        case "Grok account quota is available through /usage in Grok Build.":
            return "可在 Grok Build 中使用 /usage 查看账户配额。"
        case "Claude Code quota requires a status-line snapshot or the /usage command.":
            return "可通过 Claude Code 的状态行快照或 /usage 查看配额。"
        case "OpenCode Go quota requires a Go API key.":
            return "获取 OpenCode Go 配额需要 Go API 密钥。"
        case "OpenCode Go quota requires a Go API key or a console session cookie and workspace.":
            return "获取 OpenCode Go 配额需要 Go API 密钥，或控制台会话 Cookie 和工作区 ID。"
        case "OpenCode console access requires the session cookie and its workspace ID.":
            return "访问 OpenCode 控制台需要会话 Cookie 和对应的工作区 ID。"
        case "Kimi Code quota requires a Kimi Code API key.":
            return "获取 Kimi Code 配额需要 Kimi Code API 密钥。"
        case "Kimi Code quota requires a current CLI sign-in or a Coding Plan API key.":
            return "获取 Kimi Code 配额需要有效的 CLI 登录状态或编程套餐 API 密钥。"
        case "ZCode quota requires a Z.ai Coding Plan API key.":
            return "获取 ZCode 配额需要 Z.ai Coding Plan API 密钥。"
        case "ZCode quota requires a Z.ai or BigModel Coding Plan API key.":
            return "获取 ZCode 配额需要 Z.ai 或智谱开放平台编程套餐的 API 密钥。"
        case "MiniMax quota requires a Token Plan key or a console session cookie.":
            return "获取 MiniMax 配额需要 Token Plan 密钥或控制台会话 Cookie。"
        case "MiniMax did not return quota for the selected model.":
            return "MiniMax 未返回所选模型的配额。"
        case "Devin account quota is unavailable.":
            return "无法读取 Devin 账户配额。"
        case "The provider returned no quota windows.":
            return "服务商未返回任何配额周期。"
        case "Set CURSOR_USAGE_COOKIE to read Cursor quota from the dashboard.":
            return "设置 CURSOR_USAGE_COOKIE 后可从 Grok Build 账户面板读取配额。"
        case "Allow Cursor sign-in access to load account quota.":
            return "允许访问 Grok Build 登录状态后可读取账户配额。"
        case "Sign in to Cursor to load account quota.":
            return "登录 Grok Build 后可读取账户配额。"
        case "Allow Cursor sign-in access to load dashboard token usage.":
            return "允许访问 Grok Build 登录状态后可读取账户面板的 Token 用量。"
        case "Sign in to Cursor to load dashboard token usage.":
            return "登录 Grok Build 后可读取账户面板的 Token 用量。"
        case "Cursor dashboard token usage is temporarily unavailable.":
            return "暂时无法读取 Grok Build 账户面板的 Token 用量。"
        case "Cursor dashboard returned an incomplete usage history.":
            return "Grok Build 账户面板返回的用量记录不完整。"
        case "The Cursor sign-in expired. Sign in again in Cursor.":
            return "Grok Build 登录已过期，请在 Grok Build 中重新登录。"
        case "Cursor reports unlimited account quota.":
            return "Grok Build 报告此账户的配额不限量。"
        case "CLI executable not found.":
            return "未找到 CLI 可执行文件。"
        default:
            return message.replacingOccurrences(of: "Cursor", with: "Grok Build")
        }
    }

    func sourceNote(_ message: String) -> String {
        guard isChinese else { return message.replacingOccurrences(of: "Cursor", with: "Grok Build") }
        for suffix in [CursorHooks.usageNote,
                       "Cursor IDE conversation metadata is available. Token counts appear only when Cursor reports usage for the conversation."]
        where message.hasSuffix(" " + suffix) {
            return sourceNote(String(message.dropLast(suffix.count + 1))) + " " + sourceNote(suffix)
        }
        switch message {
        case "Account quota has not been checked.": return "尚未检测账户配额。"
        case "Account details are unavailable on this host.": return "此主机未提供账户详情。"
        case "The SSH collector could not provide host settings.": return "SSH 采集器未能返回主机设置。"
        case "Reads local agy conversation databases. Usage is unavailable for legacy encrypted .pb files and requests without recorded counts.":
            return "读取本机 agy 会话数据库。旧版加密 .pb 文件及未记录用量的请求无法统计。"
        case "Reads Antigravity app, CLI, and IDE conversation databases and transcripts. Legacy encrypted .pb files without a transcript do not expose token counts.":
            return "读取 Antigravity 桌面版、CLI 和 IDE 的会话数据库及日志。没有会话日志的旧版加密 .pb 文件无法提供 Token 计数。"
        case "Reads the local usage database and falls back to retained request logs for conversations without database usage.":
            return "读取本机用量数据库。没有数据库用量的会话可从仍保留的请求日志回溯。"
        case "OpenCode is using an in-memory database. Its usage is unavailable from local storage.":
            return "OpenCode 正在使用内存数据库，无法从本机存储读取用量。"
        case "Some legacy Kimi logs omit the model name. Their token usage is attributed to Unknown model.":
            return "部分旧版 Kimi 日志缺少模型名称，相关用量归入未知模型。"
        case "Reads Grok Build's saved usage and completed session turns. Some older versions did not save model usage.":
            return "读取 Grok Build 保存的用量及已完成轮次。部分旧版本未保存模型用量。"
        case "Reads Cursor CLI structured results. Interactive history does not expose token counts. Auto-routed usage can lack a resolved model.":
            return "读取 Grok Build CLI 的结构化结果。交互式历史不包含 Token 计数，自动路由记录可能缺少实际模型。"
        case "No Cursor usage files were found. Capture a headless CLI run or import a recorded file.":
            return "未找到 Grok Build 用量文件。可捕获非交互式 CLI 运行，或导入已记录的文件。"
        case "Cursor files were found without recorded token counts. Capture a headless CLI run or import a recorded file.":
            return "已找到 Grok Build 文件，但其中没有记录 Token 计数。可捕获非交互式 CLI 运行，或导入已记录的文件。"
        case "Cursor IDE conversation metadata is available. Token counts appear only when Cursor reports usage for the conversation.":
            return "已读取 Grok Build IDE 的会话信息。只有 Grok Build 提供该会话的用量时，才显示 Token 计数。"
        case CursorHooks.usageNote:
            return "读取 Grok Build 桌面端钩子记录的每轮用量。子智能体用量和自动路由的实际模型可能缺失。"
        case "Import an authorized usage export with explicit conversation, model, and token fields.":
            return "请导入含有对话、模型及 Token 计数的用量文件。"
        case "Rows without a vendor conversation ID are omitted from conversation usage.":
            return "只有含服务商对话 ID 的记录才会计入对话用量。"
        case "Read-only SQLCipher usage for the explicitly configured TRAE database.":
            return "已从指定的 TRAE 数据库以只读方式获取用量。"
        case "The TRAE database could not be read with the supplied key and SQLCipher 4 runtime.":
            return "无法读取 TRAE 数据库，请检查提供的密钥和 SQLCipher 4 运行环境。"
        case "A compatible TRAE database requires an explicit SQLCipher key and SQLCipher 4 runtime.":
            return "读取此 TRAE 数据库需要提供密钥并安装 SQLCipher 4。"
        case "TRAE Enterprise API usage for the explicitly selected Work member.":
            return "通过 TRAE 企业接口读取所选 Work 成员的用量。"
        case "TRAE Enterprise usage could not be read. Check the scoped access token and member ID.":
            return "无法读取 TRAE 企业用量，请检查访问令牌的权限和成员 ID。"
        case "Kiro usage does not report exact token counts with conversation identifiers in this version.":
            return "此版本的 Kiro 未提供可关联到对话 ID 的精确 Token 计数。"
        case "Could not read the configured usage source.":
            return "无法读取指定的用量来源。"
        case "The source reader is unavailable.":
            return "用量采集器不可用。"
        default:
            return message.replacingOccurrences(of: "Cursor", with: "Grok Build")
        }
    }
}
