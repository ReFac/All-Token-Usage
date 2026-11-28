import AppKit
import SwiftUI
import UsageCore

struct AccountRenameButton: View {
    let model: UsageAppModel
    let provider: Provider
    let profileID: String?
    let name: String

    var body: some View {
        let language = model.language
        Button {
            model.renameAccount(provider: provider, profileID: profileID, name: name)
        } label: {
            HStack(spacing: 5) {
                Text(name).lineLimit(1)
                Image(systemName: "pencil").font(.caption2)
                    .foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain)
        .help(language.text("Rename account", "重命名账户"))
        .accessibilityLabel(language.text("Rename \(name)", "重命名 \(name)"))
        .accountRenameMenu(model: model, provider: provider, profileID: profileID, name: name, enabled: true)
    }
}

extension View {
    @ViewBuilder
    func accountRenameMenu(
        model: UsageAppModel, provider: Provider, profileID: String?, name: String, enabled: Bool
    ) -> some View {
        if enabled {
            contextMenu {
                Button(model.language.text("Rename account", "重命名账户"), systemImage: "pencil") {
                    model.renameAccount(provider: provider, profileID: profileID, name: name)
                }
            }
        } else {
            self
        }
    }
}

extension UsageAppModel {
    func renameAccount(provider: Provider, profileID: String?, name: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Dismiss the triggering menu before AppKit opens the editor.
            await Task.yield()
            guard snapshot.showsAccountNames(for: provider),
                  snapshot.accountIdentity(for: provider, profileID: profileID) != nil else { return }
            editAccountName(provider: provider, profileID: profileID, name: name)
        }
    }

    private func editAccountName(provider: Provider, profileID: String?, name: String) {
        let alert = NSAlert()
        alert.messageText = language.text("Rename \(name)", "重命名 \(name)")
        alert.informativeText = language.text(
            "The name is used wherever this account appears. Leave it blank to restore the original name.",
            "此名称会用于所有显示该账户的地方。留空可恢复原名。"
        )
        let save = alert.addButton(withTitle: language.text("Save", "保存"))
        save.keyEquivalent = "\r"
        alert.addButton(withTitle: language.text("Cancel", "取消")).keyEquivalent = "\u{1b}"

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 23))
        field.stringValue = settings.quotaAccountAlias(for: provider, profileID: profileID) ?? name
        field.setAccessibilityLabel(language.text("Account name", "账户名称"))
        alert.accessoryView = field
        alert.layout()
        alert.window.initialFirstResponder = field
        alert.window.makeFirstResponder(field)
        field.selectText(nil)
        NSApp.activate()

        while alert.runModal() == .alertFirstButtonReturn {
            guard snapshot.showsAccountNames(for: provider),
                  snapshot.accountIdentity(for: provider, profileID: profileID) != nil else { return }
            do {
                var draft = settings
                try draft.setQuotaAccountAlias(field.stringValue, for: provider, profileID: profileID)
                modifySettings {
                    $0.codexAccountAliases = draft.codexAccountAliases
                    $0.quotaAccountAliases = draft.quotaAccountAliases
                }
                return
            } catch {
                alert.informativeText = language.text(
                    "Enter an account name of up to 80 characters.",
                    "请输入不超过 80 个字符的账户名称。"
                )
                alert.window.makeFirstResponder(field)
                field.selectText(nil)
            }
        }
    }
}
