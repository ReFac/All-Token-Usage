import Foundation

public enum UsageSurface: String, CaseIterable, Identifiable, Codable, Sendable {
    case app, menu, widgets
    public var id: Self { self }
}

public enum SurfaceAppearance: String, CaseIterable, Identifiable, Codable, Sendable {
    case standard, glass
    public var id: Self { self }
}

public extension AppSettings {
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
