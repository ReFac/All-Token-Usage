import CoreGraphics
import SwiftUI

enum AppIconArtwork {
    private static let canvasWidth: CGFloat = 1024
    private static let tileInset: CGFloat = 100
    static let visibleFraction = (canvasWidth - 2 * tileInset) / canvasWidth

    static func render(_ source: CGImage, pixels: Int = 1024) -> CGImage? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }

        let canvas = CGRect(x: 0, y: 0, width: canvasWidth, height: canvasWidth)
        let scale = CGFloat(pixels) / canvas.width
        context.scaleBy(x: scale, y: scale)

        // Match the visible 824-point tile and continuous curve of macOS Dock icons.
        let tile = canvas.insetBy(dx: tileInset, dy: tileInset)
        let outline = RoundedRectangle(cornerRadius: 185, style: .continuous).path(in: tile)
        context.addPath(outline.cgPath)
        context.clip()

        // Extend the original artwork slightly beyond the mask to fill its tighter corners.
        context.interpolationQuality = .high
        context.draw(source, in: canvas.insetBy(dx: 22, dy: 22))
        return context.makeImage()
    }
}
