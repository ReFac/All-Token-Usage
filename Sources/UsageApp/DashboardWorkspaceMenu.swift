import SwiftUI
import UsageCore

struct DashboardWorkspaceMenu: View {
    let model: UsageAppModel
    let current: DashboardWorkspace
    let apply: (DashboardWorkspace, Bool) -> Void
    let clearProject: () -> Void

    @State private var editing: DashboardWorkspace?
    @State private var deleting = false

    private var l: AppLanguage { model.language }
    private var workspaces: [DashboardWorkspace] { model.interface.workspaces ?? [] }
    private var active: DashboardWorkspace? { workspaces.first { $0.id == model.interface.activeWorkspaceID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Menu {
                ForEach(workspaces) { workspace in
                    Button {
                        apply(workspace, false)
                    } label: {
                        if active?.id == workspace.id { Label(workspace.name, systemImage: "checkmark") }
                        else { Text(workspace.name) }
                    }
                }
                if !workspaces.isEmpty { Divider() }
                Button(l.text("Save current view…", "保存当前视图…")) { editing = current }
                if let active {
                    Button(l.text("Update workspace…", "更新工作区…")) {
                        editing = DashboardWorkspace(id: active.id, name: active.name, filters: current.filters,
                                                     provider: current.provider, project: current.project)
                    }
                    Button(l.text("Delete workspace…", "删除工作区…"), role: .destructive) { deleting = true }
                }
                if model.interface.workspaceProject != nil {
                    Button(l.text("Clear project filter", "清除项目筛选"), action: clearProject)
                }
            } label: {
                Label(active?.name ?? l.text("Workspaces", "工作区"), systemImage: "square.on.square")
                    .lineLimit(1)
            }
            .help(l.text("Save and switch dashboard filters", "保存和切换仪表板筛选"))
            if let project = model.interface.workspaceProject {
                Text(project.filterTitle(l))
                    .lineLimit(1).font(.caption).foregroundStyle(.secondary)
                    .help(project.filterTitle(l))
            }
        }
        .sheet(item: $editing) { draft in
            WorkspaceEditor(draft: draft, projects: projectChoices(for: draft), language: l) { workspace in
                apply(workspace, true)
            }
        }
        .confirmationDialog(l.text("Delete this workspace?", "删除此工作区？"), isPresented: $deleting, titleVisibility: .visible) {
            Button(l.text("Delete", "删除"), role: .destructive) {
                guard let active else { return }
                var selection = model.interface
                selection.workspaces?.removeAll { $0.id == active.id }
                selection.activeWorkspaceID = nil
                model.interface = selection
            }
        }
    }

    private func projectChoices(for draft: DashboardWorkspace) -> [HistoryProjectKey] {
        var projects = Set(model.snapshot.records.lazy.filter { row in
            row.project != nil && draft.filters.origin.includes(row.origin)
                && (draft.provider == nil || draft.provider == row.provider)
        }.map { HistoryProjectKey(path: $0.project, origin: $0.origin) })
        projects.formUnion(model.snapshot.conversationInventory.lazy.filter { row in
            row.project != nil && draft.filters.origin.includes(row.origin)
                && (draft.provider == nil || draft.provider == row.provider)
        }.map { HistoryProjectKey(path: $0.project, origin: $0.origin) })
        if let project = draft.project { projects.insert(project) }
        return projects.sorted { $0.filterTitle(l).localizedStandardCompare($1.filterTitle(l)) == .orderedAscending }
    }
}

private struct WorkspaceEditor: View {
    @State var draft: DashboardWorkspace
    let projects: [HistoryProjectKey]
    let language: AppLanguage
    let save: (DashboardWorkspace) -> Void
    @Environment(\.dismiss) private var dismiss

    private var name: String { draft.name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(language.text("Save workspace", "保存工作区")).font(.headline)
            TextField(language.text("Workspace name", "工作区名称"), text: $draft.name)
            Picker(language.text("Project", "项目"), selection: $draft.project) {
                Text(language.text("All projects", "所有项目")).tag(HistoryProjectKey?.none)
                ForEach(projects, id: \.self) { project in
                    Text(project.filterTitle(language)).tag(Optional(project))
                }
            }
            HStack {
                Spacer()
                Button(language.text("Cancel", "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(language.text("Save", "保存")) {
                    draft.name = name
                    save(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || name.count > 80)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
