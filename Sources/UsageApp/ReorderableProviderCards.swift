import AppKit
import SwiftUI
import UsageCore

struct ReorderableProviderCards<Card: View>: View {
    let model: UsageAppModel
    let providers: [Provider]
    let minimumCardWidth: CGFloat
    @ViewBuilder let card: (Provider, ProviderCardHandle) -> Card


    var body: some View {
        ReorderableCardGrid(items: providers, layout: { _ in AdaptiveCardColumns(minimumCardWidth: minimumCardWidth) },
                            language: model.language, save: saveOrder, card: card)
    }

    private func saveOrder(_ order: [Provider]) {
        model.modifySettings { $0.applyVisibleProviderOrder(order) }
    }
}

struct ReorderableCardGrid<Item: Hashable & Sendable, Grid: Layout, Card: View>: View {
    let items: [Item]
    let layout: ([Item]) -> Grid
    let language: AppLanguage
    let save: ([Item]) -> Void
    @ViewBuilder let card: (Item, ProviderCardHandle) -> Card

    @Namespace private var gridSpace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var coordinates = CardGridCoordinates()
    @State private var frames: [Item: CGRect] = [:]
    @State private var gridSize: CGSize = .zero
    @State private var drag: CardDrag<Item>?
    @State private var inside = true

    var body: some View {
        let order = inside ? drag?.order ?? items : items
        let grid = layout(order)
        grid {
            ForEach(order, id: \.self) { item in
                let lifted = drag?.item == item
                card(item, handle(for: item))
                    .opacity(lifted ? 0.16 : 1)
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .named(gridSpace))
                    } action: { frames[item] = $0 }
            }
        }
        .coordinateSpace(name: gridSpace)
        .background { CardGridCoordinateAnchor(view: coordinates).allowsHitTesting(false) }
        .onGeometryChange(for: CGSize.self, of: \.size) { gridSize = $0 }
        .overlay(alignment: .topLeading) {
            if let drag {
                card(drag.item, ProviderCardHandle(language: language))
                    .frame(width: drag.initialFrame.width, height: drag.initialFrame.height, alignment: .topLeading)
                    .scaleEffect(reduceMotion ? 1 : 1.025)
                    .shadow(color: .black.opacity(0.35), radius: 14, y: 7)
                    .offset(x: drag.origin.x, y: drag.origin.y)
                    .transaction { $0.animation = nil }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: items) { cancel() }
    }

    private func handle(for item: Item) -> ProviderCardHandle {
        ProviderCardHandle(
            language: language,
            coordinates: coordinates,
            event: items.count < 2 ? nil : { event in
                switch event {
                case .started(let point):
                    drag = CardDrag(item: item, order: items, start: point, frames: frames)
                case .moved(let point, let overWindow):
                    update(at: point, overWindow: overWindow)
                case .ended(let point, let overWindow):
                    update(at: point, overWindow: overWindow)
                    if let drag, inside, drag.order != items {
                        save(drag.order)
                    }
                    cancel()
                case .cancelled:
                    cancel()
                }
            }
        )
    }

    private var reorderAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.17) }

    private func update(at point: CGPoint, overWindow: Bool) {
        guard var updated = drag else { return }
        let inside = overWindow && CGRect(origin: .zero, size: gridSize).contains(point)
        updated.update(at: point, frames: inside ? frames : [:])
        if updated.order != drag?.order || inside != self.inside {
            withAnimation(reorderAnimation) {
                self.inside = inside
                drag = updated
            }
        } else {
            drag = updated
        }
    }

    private func cancel() {
        withAnimation(reorderAnimation) {
            inside = true
            drag = nil
        }
    }
}

struct ProviderCardHandle: View {
    enum Event {
        case started(CGPoint)
        case moved(CGPoint, Bool)
        case ended(CGPoint, Bool)
        case cancelled
    }

    let language: AppLanguage
    fileprivate var coordinates: CardGridCoordinates?
    var event: ((Event) -> Void)?

    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.caption.weight(.medium))
            .foregroundStyle(.tertiary)
            .frame(width: 28, height: 26)
            .overlay {
                if let event, let coordinates {
                    PointerTracker(coordinates: coordinates, event: event)
                        .help(language.text("Drag to reorder", "拖动以排序"))
                }
            }
            .accessibilityHidden(true)
    }

    private struct PointerTracker: NSViewRepresentable {
        let coordinates: CardGridCoordinates
        let event: (Event) -> Void

        func makeNSView(context: Context) -> Grip { Grip() }

        func updateNSView(_ view: Grip, context: Context) {
            view.coordinates = coordinates
            view.event = event
        }
    }

    private final class Grip: NSView {
        weak var coordinates: CardGridCoordinates?
        var event: ((Event) -> Void)?
        private var start: CGPoint?
        private var lifted = false

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            start = gridPoint(for: event)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start, let point = gridPoint(for: event) else { return }
            if !lifted {
                guard hypot(point.x - start.x, point.y - start.y) >= 4 else { return }
                _ = window?.makeFirstResponder(self)
                lifted = true
                self.event?(.started(start))
            }
            self.event?(.moved(point, overWindow(event)))
        }

        override func mouseUp(with event: NSEvent) {
            start = nil
            guard lifted else { return }
            lifted = false
            if let point = gridPoint(for: event) {
                self.event?(.ended(point, overWindow(event)))
            } else {
                self.event?(.cancelled)
            }
        }

        override func keyDown(with event: NSEvent) {
            if start != nil, event.charactersIgnoringModifiers == "\u{1b}" {
                cancelOperation(nil)
            } else {
                super.keyDown(with: event)
            }
        }

        override func cancelOperation(_ sender: Any?) {
            start = nil
            lifted = false
            event?(.cancelled)
        }

        private func gridPoint(for event: NSEvent) -> CGPoint? {
            guard let coordinates, coordinates.window === window else { return nil }
            return coordinates.convert(event.locationInWindow, from: nil)
        }

        private func overWindow(_ event: NSEvent) -> Bool {
            guard let content = window?.contentView else { return false }
            return content.bounds.contains(content.convert(event.locationInWindow, from: nil))
        }
    }
}

fileprivate final class CardGridCoordinates: NSView {
    override var isFlipped: Bool { true }
}

private struct CardGridCoordinateAnchor: NSViewRepresentable {
    let view: CardGridCoordinates

    func makeNSView(context: Context) -> CardGridCoordinates { view }
    func updateNSView(_ view: CardGridCoordinates, context: Context) {}
}
