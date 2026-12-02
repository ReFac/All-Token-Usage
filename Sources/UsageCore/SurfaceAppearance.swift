import Foundation

public enum UsageSurface: String, CaseIterable, Identifiable, Codable, Sendable {
    case app, menu, sidebar, widgets
    public var id: Self { self }
}

public enum SurfaceAppearance: String, CaseIterable, Identifiable, Codable, Sendable {
    case standard, glass, clearGlass
    public var id: Self { self }
    public var isGlass: Bool { self != .standard }
}

public extension AppSettings {
    func theme(for surface: UsageSurface) -> DisplayTheme {
        let selected: DisplayTheme?
        switch surface {
        case .app: selected = theme
        case .menu: selected = menuTheme ?? theme
        case .sidebar: selected = sidebarTheme ?? theme
        case .widgets: selected = widgetTheme ?? theme
        }
        return selected == .glass ? .system : selected ?? .system
    }

    mutating func setTheme(_ newTheme: DisplayTheme, for surface: UsageSurface) {
        guard newTheme != .glass else { return }
        switch surface {
        case .app:
            menuTheme = theme(for: .menu)
            sidebarTheme = theme(for: .sidebar)
            widgetTheme = theme(for: .widgets)
            if theme == .glass {
                for surface in UsageSurface.allCases where appearanceOverride(for: surface) == nil {
                    setAppearance(.glass, for: surface)
                }
            }
            theme = newTheme
        case .menu: menuTheme = newTheme
        case .sidebar: sidebarTheme = newTheme
        case .widgets: widgetTheme = newTheme
        }
    }

    func appearance(for surface: UsageSurface) -> SurfaceAppearance {
        appearanceOverride(for: surface) ?? (theme == .glass ? .glass : .standard)
    }

    func appearanceOverride(for surface: UsageSurface) -> SurfaceAppearance? {
        surfaceAppearance?[surface.rawValue]
    }

    mutating func setAppearance(_ appearance: SurfaceAppearance?, for surface: UsageSurface) {
        var values = surfaceAppearance ?? [:]
        values[surface.rawValue] = appearance
        surfaceAppearance = values.isEmpty ? nil : values
    }
}
