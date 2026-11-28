import SwiftUI
import UsageCore

struct AccountNamesView: View {
    let model: UsageAppModel
    let provider: Provider
    var excluding: Set<String> = []
    var matchingAccountIDs: Set<String>?

    var body: some View {
        if model.snapshot.showsAccountNames(for: provider) {
            let people = (model.snapshot.accountIdentities[provider] ?? []).filter {
                !excluding.contains($0.id) && matchingAccountIDs?.contains($0.id) != false
            }
            if !people.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(people) { account in
                        let name = account.name(settings: model.settings, language: model.language)
                        HStack(spacing: 6) {
                            Image(systemName: "person.crop.circle").foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            AccountRenameButton(model: model, provider: provider, profileID: account.profileID, name: name)
                            if account.isSelected {
                                Text(model.language.text("Current", "当前")).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .font(.caption)
            }
        }
    }
}
