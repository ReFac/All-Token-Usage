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

struct UsageSyncStatus: View {
    let model: UsageAppModel
    var body: some View {
        HStack(spacing: 5) {
            if model.isSyncing {
                ProgressView().controlSize(.small)
                Text(model.language.text("Syncing…", "正在同步…"))
            } else if model.syncFailed {
                Label(model.language.text("Sync failed", "同步失败"), systemImage: "exclamationmark.circle")
            } else if let date = model.lastSyncedAt {
                Image(systemName: "checkmark.circle")
                Text(model.language.text("Updated", "已刷新"))
                    .help(date.formatted(date: .abbreviated, time: .standard))
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }
}
