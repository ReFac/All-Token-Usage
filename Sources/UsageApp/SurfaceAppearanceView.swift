import AppKit
import SwiftUI
import UsageCore

extension EnvironmentValues {
    @Entry var usageSurfaceStyle: SurfaceAppearance = .standard
}

private struct SurfaceBackground: ViewModifier {
    let color: Color
    let radius: CGFloat
    @Environment(\.usageSurfaceStyle) var style
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        if style == .glass && !reduceTransparency {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(color, in: shape)
        }
    }
}

extension View {
    func usageSurface(_ color: Color, radius: CGFloat = 12) -> some View {
        modifier(SurfaceBackground(color: color, radius: radius))
    }
}

struct DashboardBackdrop: View {
    @Environment(\.usageSurfaceStyle) var style
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency
    @Environment(\.appPalette) var palette

    var body: some View {
        if style == .glass && !reduceTransparency { WindowMaterial().ignoresSafeArea() }
        else { palette.canvas }
    }

    private struct WindowMaterial: NSViewRepresentable {
        func makeNSView(context: Context) -> NSVisualEffectView {
            let material = NSVisualEffectView()
            material.blendingMode = .behindWindow
            material.material = .underWindowBackground
            material.state = .followsWindowActiveState
            return material
        }

        func updateNSView(_ view: NSVisualEffectView, context: Context) {}
    }
}
