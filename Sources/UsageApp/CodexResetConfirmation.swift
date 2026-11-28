import AppKit
import Foundation
import UsageCore

enum CodexResetPresentation {
    static func credits(_ count: Int64, language: AppLanguage) -> String {
        let value = count.formatted(.number.locale(language.locale))
        return language.text(count == 1 ? "\(value) reset credit available" : "\(value) reset credits available", "可用重置额度：\(value)")
    }

    static func expiry(_ account: CodexAccountQuota, language: AppLanguage) -> String {
        if let expiry = account.nextCreditExpiry {
            let date = expiry.formatted(.dateTime.month().day().hour().minute().locale(language.locale))
            return language.text("Next reported expiry: \(date)", "最近到期时间：\(date)")
        }
        if let details = account.resetCredits, let count = account.availableCredits, count > 0,
           details.count >= count, details.allSatisfy({ $0.expiryReported && $0.expiresAt == nil }) {
            return language.text("No expiry", "无到期时间")
        }
        return language.text("Expiry not reported", "未报告到期时间")
    }
}

extension UsageAppModel {
    func reviewCodexReset(_ account: CodexAccountQuota) async {
        var pending: UUID?
        do {
            let review = try await prepareCodexReset(profileID: account.profileID)
            pending = review.id
            let target = snapshot.accountTitle(for: .codex, profileID: review.account.profileID,
                                               settings: settings, language: language)
            let credits = review.account.availableCredits.map { CodexResetPresentation.credits($0, language: language) }
                ?? language.text("Available reset credits unavailable", "暂无法读取可用重置额度")
            let expiry = CodexResetPresentation.expiry(review.account, language: language)
            let accountSummary = language.text("Codex account: \(target)", "Codex 账户：\(target)") + "\n" + credits + "\n" + expiry
            let first = askReset(
                title: language.text("Review Codex quota reset", "查看 Codex 配额重置"),
                information: accountSummary,
                button: language.text("Continue to confirmation", "继续确认")
            )
            guard first else {
                await cancelCodexReset(reviewID: review.id)
                return
            }
            try await confirmCodexReset(reviewID: review.id)
            let deadline = review.expiresAt.formatted(.dateTime.hour().minute().second().locale(language.locale))
            let message = language.text("This uses one reset credit immediately for this account. Confirm by \(deadline).",
                                        "此操作会立即使用此账户的一份重置额度。请在 \(deadline) 前确认。")
            let second = askReset(
                title: language.text("Use one Codex reset credit?", "使用一份 Codex 重置额度？"),
                information: accountSummary + "\n\n" + message,
                button: language.text("Use one reset credit", "使用一份重置额度")
            )
            guard second else {
                await cancelCodexReset(reviewID: review.id)
                return
            }
            let outcome = try await redeemCodexReset(reviewID: review.id)
            pending = nil
            showResetResult(title: language.text("Codex quota reset", "Codex 配额重置"), message: outcome.text(language))
        } catch {
            if let pending { await cancelCodexReset(reviewID: pending) }
            showResetResult(title: language.text("Codex quota reset unavailable", "无法重置 Codex 配额"),
                            message: error.localizedDescription)
        }
    }

    func useCodexQuotaAccount(_ account: CodexAccountQuota) {
        do {
            try activateCodexQuotaAccount(profileID: account.profileID)
        } catch {
            showResetResult(title: language.text("Could not select the Codex account", "无法选择 Codex 账户"),
                            message: error.localizedDescription)
        }
    }

    private func askReset(title: String, information: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = information
        alert.addButton(withTitle: language.text("Cancel", "取消")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: button).keyEquivalent = ""
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func showResetResult(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: language.text("OK", "好"))
        NSApp.activate()
        alert.runModal()
    }
}
