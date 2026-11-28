import AppKit
import SwiftUI
import UsageCore

struct CursorCaptureGuide: View {
    let model: UsageAppModel
    let executablePath: String?
    let installationChecked: Bool

    @State private var copied = false

    private var language: AppLanguage { model.language }

    var body: some View {
        DisclosureGroup(language.text("Record Cursor CLI usage", "记录 Cursor CLI 用量")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(language.text(
                    "Capture a headless run to record the token counts reported by Cursor.",
                    "捕获一次非交互式运行，记录 Cursor 报告的 Token 计数。"
                ))
                if installationChecked && executablePath == nil {
                    Link(language.text("Cursor CLI installation", "Cursor CLI 安装说明"),
                         destination: URL(string: "https://cursor.com/docs/cli/installation")!)
                }
                HStack {
                    Button(copied ? language.text("Copied", "已复制") : language.text("Copy command", "复制命令")) {
                        let clipboard = NSPasteboard.general
                        clipboard.clearContents()
                        copied = clipboard.setString(captureCommand, forType: .string)
                    }
                    Button(language.text("Import capture…", "导入捕获文件…")) {
                        model.importProvider = .cursor
                        model.showImporter = true
                    }
                }
            }
            .padding(.top, 6)
        }
        .font(.caption)
    }

    private var captureCommand: String {
        let executable = executablePath.map(shellQuote) ?? "agent"
        let bundled = Bundle.main.resourceURL?.appending(path: "token-usage")
        let terminal = bundled.flatMap { FileManager.default.isExecutableFile(atPath: $0.path) ? shellQuote($0.path) : nil }
            ?? "token-usage"
        let prompt = shellQuote(language.text("Summarize this repository", "概述这个仓库"))
        return "\(executable) -p --mode ask --output-format stream-json \(prompt) | \(terminal) capture cursor"
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
