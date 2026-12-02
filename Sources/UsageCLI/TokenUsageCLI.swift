import Darwin
import Foundation
import UsageCore

/// Compatibility entry point for macOS Terminal installs. All ordinary commands run in
/// the Rust process; only application replacement needs Launch Services and AppKit.
@main
struct TokenUsageCLI {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let environment = ProcessInfo.processInfo.environment
        do {
            guard let frontend = TerminalInstaller.coreExecutable,
                  frontend.resolvingSymlinksInPath().standardizedFileURL !=
                    URL(filePath: CommandLine.arguments[0]).resolvingSymlinksInPath().standardizedFileURL else {
                throw UsageError.operation("The bundled Rust command is unavailable.")
            }
            guard arguments.first == "updates", arguments.dropFirst().contains("install") else {
                let argv = ([frontend.path] + arguments).map { strdup($0) } + [nil]
                defer { argv.forEach { free($0) } }
                _ = argv.withUnsafeBufferPointer { execv(frontend.path, $0.baseAddress!) }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard arguments.dropFirst().filter({ $0 != "--json" }) == ["install"] else {
                throw UsageError.invalidData("Usage: token-usage updates install [--json]")
            }
            let directory = environment["TOKEN_USAGE_DATA_DIR"].flatMap {
                $0.isEmpty ? nil : URL(filePath: ($0 as NSString).expandingTildeInPath)
            }
            let paths = AppPaths(dataDirectory: directory)
            let language = try await UsageEngine(paths: paths).loadSettings().language
            let app = GitHubUpdates.installedDesktop(in: paths)
            let version = try app.map(GitHubUpdates.desktopVersion) ?? UpdateFeed.version
            let result = try await GitHubUpdates.check(currentVersion: version)
            if let result {
                if let app {
                    try await GitHubUpdates.installDesktop(result, at: app, paths: paths)
                } else {
                    try await GitHubUpdates.installTerminal(result, paths: paths, current: frontend)
                }
            }
            if arguments.contains("--json") {
                struct Output: Encodable {
                    let version: String
                    let url: URL
                    let notes: String?
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
                FileHandle.standardOutput.write(try encoder.encode(result.map {
                    Output(version: $0.version, url: $0.url, notes: $0.notes)
                }))
                FileHandle.standardOutput.write(Data([10]))
            } else if let result {
                print(language.text("Installed version", "已安装版本") + " " + result.version)
            } else {
                print(language.text("You're using the latest version.", "当前已是最新版本。"))
            }
        } catch {
            let message = error.localizedDescription.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            FileHandle.standardError.write(Data((String(message) + "\n").utf8))
            exit(1)
        }
    }
}
