import AppKit
import Testing
import UsageCore
@testable import UsageApp

@Test @MainActor func menuBarLogoIsATemplateWithTransparentSpacing() throws {
    let image = AppIconAsset.menuBarImage
    #expect(image.isTemplate)
    #expect(image.size == NSSize(width: 18, height: 17))

    let mark = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    let bitmap = NSBitmapImageRep(cgImage: mark)
    let middle = bitmap.pixelsHigh / 2
    #expect(bitmap.colorAt(x: 0, y: 0)?.alphaComponent == 0)
    #expect((bitmap.colorAt(x: bitmap.pixelsWide * 6 / 18, y: middle)?.alphaComponent ?? 0) > 0.5)
    #expect(bitmap.colorAt(x: bitmap.pixelsWide * 9 / 18, y: middle)?.alphaComponent == 0)
    #expect((bitmap.colorAt(x: bitmap.pixelsWide * 16 / 18, y: middle)?.alphaComponent ?? 0) > 0.9)
}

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
