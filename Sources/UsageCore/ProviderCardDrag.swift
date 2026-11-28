import Foundation

public struct ProviderCardDrag: Sendable {
    public let provider: Provider
    public let initialFrame: CGRect
    public private(set) var order: [Provider]

    private let grabOffset: CGSize
    private var pointer: CGPoint
    private var slots: [CGRect?]

    public var origin: CGPoint {
        CGPoint(x: pointer.x - grabOffset.width, y: pointer.y - grabOffset.height)
    }

    public init?(provider: Provider, order: [Provider], start: CGPoint, frames: [Provider: CGRect]) {
        guard order.contains(provider), let frame = Self.usableFrame(frames[provider]) else { return nil }
        self.provider = provider
        self.order = order
        initialFrame = frame
        grabOffset = CGSize(width: start.x - frame.minX, height: start.y - frame.minY)
        pointer = start
        slots = order.map { Self.usableFrame(frames[$0]) }
    }

    public mutating func update(at point: CGPoint, frames: [Provider: CGRect]) {
        pointer = point
        // Keep measured slot boundaries fixed during the drag so that the same
        // pointer position still targets the same slot while cards shift.
        for index in slots.indices where slots[index] == nil {
            slots[index] = Self.usableFrame(frames[order[index]])
        }
        guard let target = slots.firstIndex(where: { $0?.contains(point) == true }),
              let previous = order.firstIndex(of: provider), target != previous else { return }
        order.remove(at: previous)
        order.insert(provider, at: target)
    }

    private static func usableFrame(_ frame: CGRect?) -> CGRect? {
        guard let frame, !frame.isEmpty, !frame.isInfinite else { return nil }
        return frame
    }
}
