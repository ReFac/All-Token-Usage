import Foundation

public extension AppLanguage {
    func quotaTitle(_ name: String) -> String {
        guard isChinese else { return name }
        let names = [
            "Five-hour limit": "5 小时上限", "Weekly limit": "每周上限", "Monthly limit": "每月上限",
            "Daily limit": "每日上限", "Primary limit": "主要上限", "Secondary limit": "次要上限",
        ]
        return name.components(separatedBy: " · ").map { names[$0] ?? $0 }.joined(separator: " · ")
    }

    func accountNote(_ message: String) -> String {
        guard isChinese else { return message }
        switch message {
        case "The provider did not return account quota. Check your sign-in or API key.":
            return "服务商未返回账户配额。请检查登录状态或 API 密钥。"
        case "Cursor account quota is available in the Cursor dashboard.":
            return "可在 Cursor 账户面板查看配额。"
        case "Grok account quota is available through /usage in Grok Build.":
            return "可在 Grok Build 中使用 /usage 查看账户配额。"
        case "Claude Code quota requires a status-line snapshot or the /usage command.":
            return "可通过 Claude Code 的状态行快照或 /usage 查看配额。"
        case "OpenCode Go quota requires a Go API key.":
            return "获取 OpenCode Go 配额需要 Go API 密钥。"
        case "Kimi Code quota requires a Kimi Code API key.":
            return "获取 Kimi Code 配额需要 Kimi Code API 密钥。"
        case "ZCode quota requires a Z.ai Coding Plan API key.":
            return "获取 ZCode 配额需要 Z.ai Coding Plan API 密钥。"
        case "The provider returned no quota windows.":
            return "服务商未返回任何配额周期。"
        case "CLI executable not found.":
            return "未找到 CLI 可执行文件。"
        default:
            return message
        }
    }

    func sourceNote(_ message: String) -> String {
        guard isChinese else { return message }
        switch message {
        case "Account quota has not been checked.": return "尚未检测账户配额。"
        case "Reads local agy conversation databases. Usage is unavailable for legacy encrypted .pb files and requests without recorded counts.":
            return "读取本机 agy 会话数据库。旧版加密 .pb 文件及未记录用量的请求无法统计。"
        case "Reads the local usage database and falls back to retained request logs for conversations without database usage.":
            return "读取本机用量数据库。没有数据库用量的会话可从仍保留的请求日志回溯。"
        case "OpenCode is using an in-memory database. Its usage is unavailable from local storage.":
            return "OpenCode 正在使用内存数据库，无法从本机存储读取用量。"
        case "Some legacy Kimi logs omit the model name. Their token usage is attributed to Unknown model.":
            return "部分旧版 Kimi 日志缺少模型名称，相关用量归入未知模型。"
        case "Reads Grok Build's saved usage and completed session turns. Some older versions did not save model usage.":
            return "读取 Grok Build 保存的用量及已完成轮次。部分旧版本未保存模型用量。"
        case "Reads Cursor CLI structured results. Interactive history does not expose token counts. Auto-routed usage can lack a resolved model.":
            return "读取 Cursor CLI 的结构化结果。交互式历史不包含 Token 计数，自动路由记录可能缺少实际模型。"
        default:
            return message
        }
    }
}
