import SwiftUI
import UniformTypeIdentifiers
import UsageCore

enum HistoryProjectSort: String, CaseIterable, Codable, Identifiable {
    case recent, alphabetical, custom
    var id: Self { self }

    func title(_ language: AppLanguage) -> String {
        switch self {
        case .recent: language.text("Recently used", "最近使用")
        case .alphabetical: language.text("Alphabetical", "按字母排序")
        case .custom: language.text("Custom order", "自定义")
        }
    }
}

struct HistoryProjectFolder: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var projects: [HistoryProjectKey] = []
    var isCollapsed = false
}

struct HistoryOrganization: Codable, Equatable {
    var sort: HistoryProjectSort = .recent
    var order: [HistoryProjectKey] = []
    var folders: [HistoryProjectFolder] = []

    func sorted(_ projects: [HistoryProjectGroup], language: AppLanguage) -> [HistoryProjectGroup] {
        switch sort {
        case .recent: return projects
        case .alphabetical:
            return projects.sorted { first, second in
                let a = first.id.title(language)
                let b = second.id.title(language)
                let comparison = a.localizedStandardCompare(b)
                if comparison != .orderedSame { return comparison == .orderedAscending }
                return first.id.stableID < second.id.stableID
            }
        case .custom:
            let rank = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
            return projects.enumerated().sorted {
                let first = rank[$0.element.id] ?? Int.max
                let second = rank[$1.element.id] ?? Int.max
                return first == second ? $0.offset < $1.offset : first < second
            }.map(\.element)
        }
    }

    func folder(containing project: HistoryProjectKey) -> UUID? {
        folders.first { $0.projects.contains(project) }?.id
    }

    mutating func assign(_ project: HistoryProjectKey, to folderID: UUID?) {
        if let folderID, !folders.contains(where: { $0.id == folderID }) { return }
        for i in folders.indices {
            if folders[i].id == folderID {
                if !folders[i].projects.contains(project) { folders[i].projects.append(project) }
            } else {
                folders[i].projects.removeAll { $0 == project }
            }
        }
    }

    mutating func group(_ source: HistoryProjectKey, with target: HistoryProjectKey, name: String) {
        guard source != target else { return }
        if let folderID = folder(containing: target) {
            assign(source, to: folderID)
        } else {
            assign(source, to: nil)
            folders.append(HistoryProjectFolder(name: name, projects: [target, source]))
        }
    }

    mutating func move(_ source: HistoryProjectKey, beside target: HistoryProjectKey, after: Bool, visibleOrder: [HistoryProjectKey]) {
        guard source != target else { return }
        assign(source, to: folder(containing: target))
        var known = Set(order)
        order.append(contentsOf: visibleOrder.filter { known.insert($0).inserted })
        order.removeAll { $0 == source }
        if let index = order.firstIndex(of: target) {
            order.insert(source, at: index + (after ? 1 : 0))
        }
        sort = .custom
    }
}

extension HistoryProjectKey: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "io.github.clis-token-usage.history-project", conformingTo: .data))
    }
}

struct HistoryFolderDraft: Identifiable {
    var id: UUID
    var name: String
}

struct HistoryFolderEditor: View {
    let language: AppLanguage
    let draft: HistoryFolderDraft
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    var body: some View {
        let title = language.text("Project group name", "项目分组名称")
        let selected = name.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            TextField(title, text: $name).labelsHidden()
            HStack {
                Spacer()
                Button(language.text("Cancel", "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(language.text("Save", "保存")) {
                    save(String(selected.prefix(100)))
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(selected.isEmpty)
            }
        }
        .padding(22).frame(width: 330)
        .onAppear { name = draft.name }
    }
}
