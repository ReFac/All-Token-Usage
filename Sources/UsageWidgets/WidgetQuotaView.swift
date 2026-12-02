import AppKit
import SwiftUI

struct WidgetQuotaView: View {
    let accounts: [UsageWidgetAccount]
    let entry: UsageWidgetEntry
    let language: WidgetLanguage
    let palette: WidgetPalette
    let narrow: Bool
    let large: Bool

    private var detailed: Bool { entry.quotaLayout == .detailed || (entry.quotaLayout == .automatic && large) }
    private var slotHeight: CGFloat { detailed ? (narrow ? 29 : 23) : 31 }

    var body: some View {
        if accounts.allSatisfy({ $0.windows.isEmpty }) {
            VStack(alignment: .leading, spacing: 5) {
                Text(language.text("No reported quotas", "暂无可用配额")).font(.caption)
                Text(language.text("Check your accounts in All Token Usage.", "请在 All Token Usage 中检查账户。")).font(.caption2)
            }
            .foregroundStyle(palette.secondary)
        } else {
            GeometryReader { proxy in
                let list = quotaList(height: proxy.size.height)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(list.groups.enumerated()), id: \.offset) { index, group in
                        if detailed {
                            accountHeader(group.account)
                                .frame(height: slotHeight, alignment: .center)
                            ForEach(Array(group.windows.enumerated()), id: \.offset) { _, window in
                                periodRow(window).frame(height: slotHeight, alignment: .center)
                            }
                        } else if let window = group.windows.first {
                            compactRow(group.account, window: window)
                                .frame(height: slotHeight, alignment: .center)
                        }
                        if index < list.groups.count - 1 {
                            Rectangle().fill(palette.track).frame(height: 1)
                                .padding(.bottom, -1).accessibilityHidden(true)
                        }
                    }
                    if list.hiddenCount > 0 {
                        Spacer(minLength: 0)
                        Text(moreLabel(list.hiddenCount))
                            .font(.system(size: 9, weight: .medium)).foregroundStyle(palette.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .privacySensitive()
            }
        }
    }

    private func quotaList(height: CGFloat) -> WidgetQuotaList {
        let slots = Int(height / slotHeight)
        let first = WidgetQuotaList(accounts: accounts, now: entry.date, slots: slots, detailed: detailed)
        guard first.hiddenCount > 0 else { return first }
        let available = max(0, Int((height - 14) / slotHeight))
        return available == slots ? first : WidgetQuotaList(accounts: accounts, now: entry.date, slots: available, detailed: detailed)
    }

    private func moreLabel(_ count: Int) -> String {
        if detailed {
            return count == 1 ? language.text("+1 more limit", "另有 1 项额度") : language.text("+\(count) more limits", "另有 \(count) 项额度")
        }
        return count == 1 ? language.text("+1 more account", "另有 1 个账户") : language.text("+\(count) more accounts", "另有 \(count) 个账户")
    }

    private func accountTitle(_ account: UsageWidgetAccount) -> String {
        [widgetProviderName(account.provider), account.accountName].compactMap { $0 }.joined(separator: " · ")
    }

    private func caption(_ account: UsageWidgetAccount) -> String {
        let host = entry.host.id == "all" ? account.origin ?? language.text("This Mac", "本机") : nil
        return [account.planName, host].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func accountHeader(_ account: UsageWidgetAccount) -> some View {
        HStack(spacing: 5) {
            logo(account.provider)
            Text(accountTitle(account)).fontWeight(.semibold).lineLimit(1).layoutPriority(1)
            Spacer(minLength: 2)
            Text(caption(account)).foregroundStyle(palette.secondary).lineLimit(1)
        }
        .font(.system(size: narrow ? 10 : 11))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func compactRow(_ account: UsageWidgetAccount, window: UsageWidgetWindow) -> some View {
        let percent = percentage(window)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                logo(account.provider)
                Text(accountTitle(account)).fontWeight(.semibold).layoutPriority(1)
                if !narrow {
                    Text(caption(account)).font(.caption2).foregroundStyle(palette.secondary)
                }
                Spacer(minLength: 1)
                bar(window).frame(width: narrow ? 17 : 35, height: 4)
                Text(percent).fontWeight(.semibold).monospacedDigit().fixedSize()
            }
            HStack(spacing: 3) {
                Text(period(window.name)).layoutPriority(1)
                if narrow, entry.host.id == "all" { Text(account.origin ?? language.text("This Mac", "本机")) }
                Spacer(minLength: 2)
                if let reset = window.resetsAt { Text(resetLabel(reset)) }
            }
            .padding(.leading, 21)
            .font(.system(size: 9)).foregroundStyle(palette.secondary)
        }
        .lineLimit(1)
        .font(.system(size: narrow ? 10 : 12))
        .accessibilityElement(children: .combine)
    }

    private func periodRow(_ window: UsageWidgetWindow) -> some View {
        let details = [remainingLabel(window), window.resetsAt.map(resetLabel)].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(period(window.name)).fontWeight(.medium).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 2)
                if !narrow {
                    Text(details).font(.system(size: 9)).foregroundStyle(palette.secondary).lineLimit(1)
                }
                Text(percentage(window)).monospacedDigit().fixedSize()
            }
            bar(window).frame(height: 3)
            if narrow && !details.isEmpty {
                Text(details).font(.system(size: 8)).foregroundStyle(palette.secondary).lineLimit(1)
            }
        }
        .padding(.leading, narrow ? 3 : 21)
        .font(.system(size: narrow ? 9 : 10))
        .accessibilityElement(children: .combine)
        .accessibilityValue(accessibleValue(window))
    }

    private func percentage(_ window: UsageWidgetWindow) -> String {
        (min(100, max(0, window.usedPercent)) / 100).formatted(.percent.precision(.fractionLength(0...1)).locale(language.locale))
    }

    private func bar(_ window: UsageWidgetWindow) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(palette.track)
                Capsule().fill(palette.accent)
                    .frame(width: proxy.size.width * min(100, max(0, window.usedPercent)) / 100)
                    .widgetAccentable()
            }
        }
        .accessibilityHidden(true)
    }

    private func accessibleValue(_ window: UsageWidgetWindow) -> String {
        [language.text("\(percentage(window)) used", "已用 \(percentage(window))"),
         remainingLabel(window), window.resetsAt.map(resetLabel)].compactMap { $0 }.joined(separator: ", ")
    }

    private func remainingLabel(_ window: UsageWidgetWindow) -> String? {
        guard let amount = window.remainingAmount else { return nil }
        let value: String
        if window.unit?.lowercased() == "usd" {
            value = amount.formatted(.currency(code: "USD").locale(language.locale))
        } else {
            let number = amount.formatted(.number.precision(.fractionLength(0...2)).locale(language.locale))
            let unit: String? = switch window.unit?.lowercased() {
            case "credit", "credits": language.text("credits", "积分")
            case "request", "requests": language.text("requests", "次请求")
            case "token", "tokens": language.text("tokens", "Token")
            default: window.unit
            }
            value = [number, unit].compactMap { $0 }.joined(separator: " ")
        }
        return language.text("\(value) left", "剩余 \(value)")
    }

    private func resetLabel(_ date: Date) -> String {
        guard date > entry.date else { return language.text("Reset due", "等待重置") }
        let duration = Duration.seconds(date.timeIntervalSince(entry.date))
        let units: Set<Duration.UnitsFormatStyle.Unit> = duration >= .seconds(86_400) ? [.days, .hours] : [.hours, .minutes]
        let text = duration.formatted(.units(allowed: units, width: .narrow, maximumUnitCount: 2).locale(language.locale))
        return language.text("Resets in \(text)", "\(text)后重置")
    }

    private func period(_ name: String) -> String {
        let labels = [
            "Five-hour limit": language.text("5h", "5 小时"), "Weekly limit": language.text("Weekly", "每周"),
            "Monthly limit": language.text("Monthly", "每月"), "Daily limit": language.text("Daily", "每日"),
            "Monthly membership credits": language.text("Monthly credits", "每月积分"),
            "Plan": language.text("Plan", "套餐"), "Cursor Models": language.text("Grok Build Models", "Grok Build 模型"),
            "Other Models": language.text("Other Models", "其他模型")
        ]
        return name.components(separatedBy: " · ").map { labels[$0] ?? $0 }.joined(separator: " · ")
    }

    private func logo(_ provider: String) -> some View {
        Group {
            if let image = WidgetQuotaLogo.image(for: provider, dark: palette.dark) {
                Image(nsImage: image).resizable().scaledToFit()
                    .saturation(entry.data?.monochromeLogos == true ? 0 : 1)
            } else {
                Image(systemName: "terminal").resizable().scaledToFit()
            }
        }
        .padding(2).frame(width: 16, height: 16)
        .background(palette.track.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
        .accessibilityHidden(true)
    }
}

@MainActor
private enum WidgetQuotaLogo {
    static let cache = NSCache<NSString, NSImage>()

    static func image(for provider: String, dark: Bool) -> NSImage? {
        let key = provider + (dark ? "-dark" : "-light")
        if let image = cache.object(forKey: key as NSString) { return image }
        for name in [key, provider] {
            if let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "ProviderLogos"),
               let image = NSImage(contentsOf: url) {
                cache.setObject(image, forKey: key as NSString)
                return image
            }
        }
        return nil
    }
}
