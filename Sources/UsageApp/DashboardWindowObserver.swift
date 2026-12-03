import AppKit
import SwiftUI

/// A minimized or closed dashboard should release its reports. An unfocused window
/// can still be visible and must continue to update.
struct DashboardWindowObserver: NSViewRepresentable {
    let changed: (Bool) -> Void
    let attached: (NSWindow) -> Void

    static func useActiveSpace(_ window: NSWindow) {
        var behavior = window.collectionBehavior
        behavior.remove(.canJoinAllSpaces)
        behavior.insert(.moveToActiveSpace)
        if behavior != window.collectionBehavior { window.collectionBehavior = behavior }
    }

    func makeNSView(context: Context) -> VisibilityView {
        let view = VisibilityView()
        view.changed = changed
        view.attached = attached
        return view
    }

    func updateNSView(_ view: VisibilityView, context: Context) {
        view.changed = changed
        view.attached = attached
    }

    final class VisibilityView: NSView {
        var changed: ((Bool) -> Void)?
        var attached: ((NSWindow) -> Void)?
        private var generation = 0
        private var last: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                DashboardWindowObserver.useActiveSpace(window)
                attached?(window)
                for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                             NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification] {
                    center.addObserver(self, selector: #selector(windowChanged), name: name, object: window)
                }
                for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                    center.addObserver(self, selector: #selector(windowChanged), name: name, object: NSApp)
                }
            }
            publish()
        }

        @objc private func windowChanged(_ note: Notification) {
            publish(closing: note.name == NSWindow.willCloseNotification)
        }

        private func publish(closing: Bool = false) {
            generation += 1
            let expected = generation
            Task { @MainActor [weak self] in
                guard let self, generation == expected else { return }
                let visible = !closing && !NSApp.isHidden && window?.isVisible == true && window?.isMiniaturized == false
                guard visible != last else { return }
                last = visible
                changed?(visible)
            }
        }
    }
}
