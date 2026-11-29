import AppKit

let output = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
let sourceURL = URL(filePath: "Sources/UsageApp/AppIcons/icon-dark.png")
guard let data = try? Data(contentsOf: sourceURL),
      let sourceRep = NSBitmapImageRep(data: data),
      let sourceImage = sourceRep.cgImage else {
    fatalError("Missing Sources/UsageApp/AppIcons/icon-dark.png")
}

let dimensions = [16, 32, 128, 256, 512]
for size in dimensions {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext
        context.interpolationQuality = .high
        context.clear(CGRect(x: 0, y: 0, width: pixels, height: pixels))
        context.draw(sourceImage, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        let suffix = scale == 1 ? "" : "@2x"
        try bitmap.representation(using: .png, properties: [:])!.write(
            to: output.appending(path: "icon_\(size)x\(size)\(suffix).png")
        )
    }
}
