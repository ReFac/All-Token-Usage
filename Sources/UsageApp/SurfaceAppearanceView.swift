import AppKit
import SwiftUI
import UsageCore

extension EnvironmentValues {
    @Entry var usageSurfaceStyle: SurfaceAppearance = .standard
}

private struct SurfaceColorScheme: ViewModifier {
    let theme: DisplayTheme
    @State private var systemScheme = Self.scheme(for: NSApplication.shared.effectiveAppearance)

    func body(content: Content) -> some View {
        let scheme: ColorScheme = theme.prefersDark.map { $0 ? .dark : .light } ?? systemScheme
        content
            .environment(\.colorScheme, scheme)
            .preferredColorScheme(scheme)
            .onReceive(NSApplication.shared.publisher(for: \.effectiveAppearance, options: [.initial, .new])) {
                let updated = Self.scheme(for: $0)
                if updated != systemScheme { systemScheme = updated }
            }
    }

    private static func scheme(for appearance: NSAppearance) -> ColorScheme {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }
}

private struct SurfaceBackground: ViewModifier {
    let color: Color
    let radius: CGFloat
    @Environment(\.usageSurfaceStyle) var style
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        if style.isGlass && !reduceTransparency {
            content.glassEffect(style == .clearGlass ? .clear : .regular, in: shape)
        } else {
            content.background(color, in: shape)
        }
    }
}

extension View {
    func surfaceColorScheme(_ theme: DisplayTheme) -> some View {
        modifier(SurfaceColorScheme(theme: theme))
    }

    func usageSurface(_ color: Color, radius: CGFloat = 12) -> some View {
        modifier(SurfaceBackground(color: color, radius: radius))
    }
}

struct DashboardBackdrop: View {
    @Environment(\.usageSurfaceStyle) var style
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency
    @Environment(\.appPalette) var palette

    var body: some View {
        if style.isGlass && !reduceTransparency { WindowMaterial(clear: style == .clearGlass).ignoresSafeArea() }
        else { palette.canvas }
    }

    private struct WindowMaterial: NSViewRepresentable {
        let clear: Bool

        func makeNSView(context: Context) -> NSVisualEffectView {
            let material = NSVisualEffectView()
            material.blendingMode = .behindWindow
            material.state = .followsWindowActiveState
            return material
        }

        func updateNSView(_ view: NSVisualEffectView, context: Context) {
            view.material = clear ? .popover : .underWindowBackground
            view.alphaValue = clear ? 0.55 : 1
        }
    }
}
