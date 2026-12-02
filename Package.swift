// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "CLIsTokenUsage",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "TokenUsage", targets: ["UsageApp"]),
        .executable(name: "token-usage-native", targets: ["UsageCLI"]),
    ],
    targets: [
        .target(name: "CZstd", exclude: ["LICENSE", "UPSTREAM.md"]),
        .target(name: "WidgetData"),
        .target(name: "UsageCore", dependencies: ["CZstd", "WidgetData"]),
        .executableTarget(name: "UsageApp", dependencies: ["UsageCore", "WidgetData"], resources: [.copy("ProviderLogos"), .copy("AppIcons")]),
        .executableTarget(name: "UsageCLI", dependencies: ["UsageCore"]),
        .testTarget(name: "UsageCoreTests", dependencies: ["UsageCore"]),
        .testTarget(name: "UsageAppTests", dependencies: ["UsageApp", "UsageCore"]),
    ]
)
