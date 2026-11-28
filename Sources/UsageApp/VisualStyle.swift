import AppKit
import SwiftUI
import UsageCore

struct AppPalette {
    let colorScheme: ColorScheme

    var isDark: Bool { colorScheme == .dark }
    var canvas: Color { isDark ? Color(rgb: 0x1F1F1F) : Color(nsColor: .windowBackgroundColor) }
    var sidebar: Color { isDark ? Color(rgb: 0x181818) : .clear }
    var panel: Color { isDark ? Color(rgb: 0x252525) : Color(nsColor: .controlBackgroundColor) }
    var border: Color { isDark ? Color(rgb: 0x363636) : Color.primary.opacity(0.10) }
    var accent: Color { isDark ? Color(rgb: 0x3794FF) : .accentColor }
    var logoBackground: Color { isDark ? Color(rgb: 0x2F2F2F) : Color.primary.opacity(0.05) }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(
            red: Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255
        )
    }
}

extension EnvironmentValues {
    @Entry var providerLogoStyle: ProviderLogoStyle = .official

    var appPalette: AppPalette { AppPalette(colorScheme: colorScheme) }
}

struct ProviderMark: View {
    @Environment(\.providerLogoStyle) private var style
    @Environment(\.appPalette) private var palette

    let provider: Provider
    var size: CGFloat = 25

    var body: some View {
        Group {
            if let image = ProviderLogoAssets.image(for: provider, dark: palette.isDark) {
                Image(nsImage: image).resizable().scaledToFit()
                    .saturation(style == .monochrome ? 0 : 1)
                    .frame(width: size * 0.74, height: size * 0.74)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .background(palette.logoBackground, in: RoundedRectangle(cornerRadius: size * 0.24))
        .accessibilityHidden(true)
    }

    private var symbol: String {
        switch provider {
        case .codex: "terminal"
        case .claude: "asterisk"
        case .grok: "bolt"
        case .cursor: "cursorarrow"
        case .antigravity: "sparkles"
        case .opencode: "chevron.left.forwardslash.chevron.right"
        case .zcode: "z.square"
        case .kimi: "moon"
        case .devin: "point.3.connected.trianglepath.dotted"
        case .minimax: "waveform.path"
        }
    }
}

@MainActor
private enum ProviderLogoAssets {
    static func image(for provider: Provider, dark: Bool) -> NSImage? {
        let name = provider.rawValue
        return images[name + (dark ? "-dark" : "-light")] ?? images[name]
    }

    private static let images: [String: NSImage] = {
        let variants = ["", "-light", "-dark"]
        let names = Provider.allCases.flatMap { provider in variants.map { provider.rawValue + $0 } }
        return Dictionary(uniqueKeysWithValues: names.compactMap { name in
            guard let url = Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "ProviderLogos"),
                  let image = NSImage(contentsOf: url) else { return nil }
            return (name, image)
        })
    }()
}

extension MenuBarMeasure {
    func fraction(for quota: QuotaWindow) -> Double {
        let used = min(100, max(0, quota.usedPercent)) / 100
        return self == .used ? used : 1 - used
    }
}

func quotaColor(_ quota: QuotaWindow, provider: Provider) -> Color {
    if quota.usedPercent >= 90 { return .red }
    if quota.usedPercent >= 75 { return .orange }
    return providerColor(provider)
}
