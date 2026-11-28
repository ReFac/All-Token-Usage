import AppKit

let output = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
let dimensions = [16, 32, 128, 256, 512]
for size in dimensions {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSGraphicsContext.current?.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        NSGraphicsContext.current?.cgContext.clear(CGRect(x: 0, y: 0, width: 1024, height: 1024))
        let tile = NSBezierPath(roundedRect: CGRect(x: 72, y: 72, width: 880, height: 880), xRadius: 205, yRadius: 205)
        NSGradient(colors: [NSColor(srgbRed: 0.11, green: 0.22, blue: 0.26, alpha: 1),
                            NSColor(srgbRed: 0.03, green: 0.09, blue: 0.11, alpha: 1)])!
            .draw(in: tile, angle: -55)
        NSColor(srgbRed: 0.52, green: 0.86, blue: 0.74, alpha: 1).setStroke()
        let prompt = NSBezierPath()
        prompt.lineWidth = 60
        prompt.lineCapStyle = .round
        prompt.lineJoinStyle = .round
        prompt.move(to: CGPoint(x: 260, y: 620))
        prompt.line(to: CGPoint(x: 390, y: 493))
        prompt.line(to: CGPoint(x: 260, y: 366))
        prompt.stroke()
        for (x, height) in [(486, 108), (618, 198), (750, 315)] {
            let rectangle = CGRect(x: x, y: 354, width: 66, height: height)
            let alpha = 0.55 + Double(height) / 700
            NSColor(srgbRed: 0.52, green: 0.86, blue: 0.74, alpha: alpha).setFill()
            NSBezierPath(roundedRect: rectangle, xRadius: 27, yRadius: 27).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 1 ? "" : "@2x"
        try bitmap.representation(using: .png, properties: [:])!.write(
            to: output.appending(path: "icon_\(size)x\(size)\(suffix).png")
        )
    }
}
