import Foundation
import Testing
@testable import UsageCore

@Test func providerDragFollowsItsGrabPointWhileCardsMakeRoom() throws {
    let initial: [Provider] = [.codex, .claude, .cursor]
    let first = CGRect(x: 0, y: 0, width: 180, height: 60)
    let second = CGRect(x: 192, y: 0, width: 180, height: 100)
    let third = CGRect(x: 0, y: 72, width: 180, height: 90)
    let frames: [Provider: CGRect] = [.codex: first, .claude: second, .cursor: third]
    var drag = try #require(ProviderCardDrag(provider: .codex, order: initial, start: CGPoint(x: 150, y: 15), frames: frames))

    drag.update(at: CGPoint(x: 170, y: 25), frames: frames)
    #expect(drag.origin == CGPoint(x: 20, y: 10))
    #expect(drag.order == initial)

    let target = CGPoint(x: 230, y: 20)
    drag.update(at: target, frames: frames)
    #expect(drag.order == [.claude, .codex, .cursor])
    #expect(drag.origin == CGPoint(x: 80, y: 5))

    let shifted: [Provider: CGRect] = [.claude: first, .cursor: second, .codex: third]
    drag.update(at: target, frames: shifted)
    #expect(drag.order == [.claude, .codex, .cursor])
    drag.update(at: CGPoint(x: 185, y: 20), frames: shifted)
    #expect(drag.order == [.claude, .codex, .cursor])

    drag.update(at: CGPoint(x: 80, y: 86), frames: shifted)
    #expect(drag.order == [.claude, .cursor, .codex])
    drag.update(at: CGPoint(x: 150, y: 15), frames: shifted)
    #expect(drag.order == initial)
    #expect(drag.origin == first.origin)
}

@Test func providerDragRecognizesNewlyMeasuredSlots() throws {
    let first = CGRect(x: 0, y: 0, width: 180, height: 60)
    let second = CGRect(x: 0, y: 72, width: 180, height: 60)
    let start = CGPoint(x: 150, y: 15)
    let order: [Provider] = [.codex, .claude]
    #expect(ProviderCardDrag(provider: .codex, order: order, start: start, frames: [:]) == nil)
    var drag = try #require(ProviderCardDrag(provider: .codex, order: order, start: start, frames: [.codex: first]))

    drag.update(at: CGPoint(x: 120, y: 90), frames: [.codex: first, .claude: second])
    #expect(drag.order == [.claude, .codex])
}
