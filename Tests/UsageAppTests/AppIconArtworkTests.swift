import AppKit
import Testing
import UsageCore
@testable import UsageApp

@Test @MainActor func appIconStylesUseTheSameDockSilhouette() throws {
    for style in AppIconStyle.allCases {
        let image = try #require(AppIconAsset.image(for: style))
        let tile = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let bitmap = NSBitmapImageRep(cgImage: tile)
        #expect(tile.width == 1024 && tile.height == 1024)
        #expect(bitmap.colorAt(x: 99, y: 512)?.alphaComponent == 0)
        #expect((bitmap.colorAt(x: 100, y: 512)?.alphaComponent ?? 0) > 0.9)
        #expect((bitmap.colorAt(x: 923, y: 512)?.alphaComponent ?? 0) > 0.9)
        #expect(bitmap.colorAt(x: 924, y: 512)?.alphaComponent == 0)
        #expect(bitmap.colorAt(x: 164, y: 142)?.alphaComponent == 0)
        #expect((bitmap.colorAt(x: 172, y: 142)?.alphaComponent ?? 0) > 0.9)
    }
}
