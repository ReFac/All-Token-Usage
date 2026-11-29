import AppKit

@main
enum MakeIcon {
    static func main() throws {
        let output = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let sourceURL = URL(filePath: "Sources/UsageApp/AppIcons/icon-light.png")
        let data = try Data(contentsOf: sourceURL)
        guard let source = NSBitmapImageRep(data: data)?.cgImage else {
            throw CocoaError(.fileReadCorruptFile)
        }

        for size in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                guard let image = AppIconArtwork.render(source, pixels: size * scale),
                      let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                let suffix = scale == 1 ? "" : "@2x"
                try png.write(to: output.appending(path: "icon_\(size)x\(size)\(suffix).png"))
            }
        }
    }
}
