import CoreGraphics
import SwiftUI

enum AppIconArtwork {
    private static let canvasWidth: CGFloat = 1024
    private static let tileInset: CGFloat = 100
    static let visibleFraction = (canvasWidth - 2 * tileInset) / canvasWidth
    static let menuBarSize = CGSize(width: 18, height: 17)

    static func drawMenuBarMark(in context: CGContext, rect: CGRect) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: rect.width / menuBarSize.width, y: rect.height / menuBarSize.height)

        let ink = CGColor(gray: 0, alpha: 1)
        context.setStrokeColor(ink)
        context.setLineWidth(1.9)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.move(to: CGPoint(x: 1.9, y: 13))
        context.addLine(to: CGPoint(x: 6, y: 8.6))
        context.addLine(to: CGPoint(x: 1.9, y: 4.2))
        context.strokePath()

        context.setFillColor(ink)
        let heights: [CGFloat] = [6.3, 10.55, 14.8]
        for (index, height) in heights.enumerated() {
            let bar = CGRect(x: 7.8 + CGFloat(index) * 3.45, y: 1.1, width: 2.35, height: height)
            context.addPath(CGPath(roundedRect: bar, cornerWidth: bar.width / 2, cornerHeight: bar.width / 2,
                                   transform: nil))
        }
        context.fillPath()
    }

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
