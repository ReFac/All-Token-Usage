import AppKit
import SwiftUI
import UsageCore

struct CursorCaptureGuide: View {
    let model: UsageAppModel
    let executablePath: String?
    let installationChecked: Bool

    @State private var copied = false
    @State private var desktopEnabled: Bool?
    @State private var desktopError: String?

    private var language: AppLanguage { model.language }

    var body: some View {
        desktopCapture
        Button(language.text("Import Grok Build usage CSV…", "导入 Grok Build 用量 CSV…")) {
            model.importProvider = .cursor
            model.showImporter = true
        }
        .font(.caption)
        DisclosureGroup(language.text("Record legacy CLI usage", "记录旧版 CLI 用量")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(language.text(
                    "Capture a headless run to record the token counts reported by the legacy CLI.",
                    "捕获一次非交互式运行，记录旧版 CLI 报告的 Token 计数。"
                ))
                if installationChecked && executablePath == nil {
                    Link(language.text("Grok Build installation", "Grok Build 安装说明"),
                         destination: URL(string: "https://docs.grok.com/build/agents-window/help/getting-started/install")!)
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

    private var desktopCapture: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(language.text("Grok Build desktop capture", "Grok Build 桌面端采集"), systemImage: "desktopcomputer")
                Spacer()
                if let desktopEnabled {
                    Button(desktopEnabled ? language.text("Disable", "关闭") : language.text("Enable", "启用")) {
                        changeDesktopCapture(to: !desktopEnabled)
                    }
                    .help(language.text("Change the Grok Build user completion hook", "更改 Grok Build 用户完成钩子"))
                }
            }
            Text(language.text("Records token counters that Grok Build reports for completed desktop turns.",
                               "记录 Grok Build 为已完成的桌面端轮次提供的 Token 计数。"))
                .foregroundStyle(.secondary)
            if let desktopError {
                Text(desktopError).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .font(.caption)
        .task { readDesktopCapture() }
    }

    private func readDesktopCapture() {
        do {
            desktopEnabled = try CursorHooks.isEnabled()
        } catch {
            desktopError = language.text("Couldn't read Grok Build hooks.", "无法读取 Grok Build 钩子设置。") + " " + error.localizedDescription
        }
    }

    private func changeDesktopCapture(to enabled: Bool) {
        desktopError = nil
        do {
            if enabled, let bundled = Bundle.main.resourceURL?.appending(path: "token-usage"),
               FileManager.default.isExecutableFile(atPath: bundled.path) {
                _ = try TerminalInstaller.install(bundled: bundled)
            }
            try CursorHooks.setEnabled(enabled)
            desktopEnabled = try CursorHooks.isEnabled()
            if enabled { model.refreshChecks(for: .cursor, quota: false) }
        } catch {
            desktopError = language.text("Couldn't update Grok Build hooks.", "无法更新 Grok Build 钩子设置。") + " " + error.localizedDescription
        }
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
