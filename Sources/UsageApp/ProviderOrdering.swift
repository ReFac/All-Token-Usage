import SwiftUI
import UsageCore

private let providerDragPrefix = "clis-token-usage/provider/"

@MainActor
func moveProvider(_ provider: Provider, to target: Provider, model: UsageAppModel) {
    guard provider != target else { return }
    model.modifySettings { settings in
        var order = settings.orderedProviders
        guard let from = order.firstIndex(of: provider), let to = order.firstIndex(of: target) else { return }
        order.remove(at: from)
        order.insert(provider, at: to)
        settings.providerOrder = order
    }
}

struct ProviderMoveActions: View {
    let provider: Provider
    let peers: [Provider]
    let model: UsageAppModel
    var preserveHidden = false

    var body: some View {
        let index = peers.firstIndex(of: provider)
        Button(model.language.text("Move earlier", "向前移动"), systemImage: "arrow.up") {
            if let index, index > 0 { move(from: index, to: index - 1) }
        }
        .disabled(index == nil || index == peers.startIndex)
        Button(model.language.text("Move later", "向后移动"), systemImage: "arrow.down") {
            if let index, index + 1 < peers.count { move(from: index, to: index + 1) }
        }
        .disabled(index == nil || index == peers.indices.last)
    }

    private func move(from: Int, to: Int) {
        if preserveHidden {
            var order = peers
            order.swapAt(from, to)
            model.modifySettings { $0.applyVisibleProviderOrder(order) }
        } else {
            moveProvider(provider, to: peers[to], model: model)
        }
    }
}

private struct ProviderDropTarget: ViewModifier {
    let provider: Provider
    let peers: [Provider]
    let model: UsageAppModel
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .dropDestination(for: String.self) { items, _ in
                guard let item = items.first, item.hasPrefix(providerDragPrefix),
                      let dragged = Provider(rawValue: String(item.dropFirst(providerDragPrefix.count))), dragged != provider,
                      peers.contains(dragged) else { return false }
                moveProvider(dragged, to: provider, model: model)
                return true
            } isTargeted: { targeted = $0 }
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.tint.opacity(targeted ? 0.8 : 0), lineWidth: 2)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    func providerOrderTarget(_ provider: Provider, peers: [Provider], model: UsageAppModel) -> some View {
        modifier(ProviderDropTarget(provider: provider, peers: peers, model: model))
    }

    func providerOrderGrip(_ provider: Provider, language: AppLanguage) -> some View {
        Image(systemName: "line.3.horizontal")
            .font(.caption.weight(.medium)).foregroundStyle(.tertiary)
            .padding(4)
            .contentShape(Rectangle())
            .draggable(providerDragPrefix + provider.rawValue)
            .help(language.text("Drag to reorder this source", "拖动以重新排序此数据源"))
            .accessibilityHidden(true)
    }
}

struct ProviderOrderPicker: View {
    let model: UsageAppModel
    let providers: [Provider]
    @Binding var selection: Provider?
    @State private var opened = false

    private var l: AppLanguage { model.language }

    var body: some View {
        Button {
            opened.toggle()
        } label: {
            HStack(spacing: 5) {
                Text(selection?.name ?? l.text("All CLIs", "所有 CLI")).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2)
            }
        }
        .accessibilityLabel(l.text("CLI", "CLI"))
        .accessibilityValue(selection?.name ?? l.text("All CLIs", "所有 CLI"))
        .popover(isPresented: $opened, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                choice(nil)
                if !providers.isEmpty { Divider() }
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(providers) { provider in
                            HStack(spacing: 6) {
                                choice(provider)
                                providerOrderGrip(provider, language: l)
                            }
                            .contextMenu { ProviderMoveActions(provider: provider, peers: providers, model: model) }
                            .providerOrderTarget(provider, peers: providers, model: model)
                        }
                    }
                }
                .frame(maxHeight: 310)
            }
            .padding(8)
            .frame(width: 228)
        }
    }

    private func choice(_ provider: Provider?) -> some View {
        Button {
            selection = provider
            opened = false
        } label: {
            HStack(spacing: 8) {
                if let provider { ProviderMark(provider: provider, size: 18) }
                Text(provider?.name ?? l.text("All CLIs", "所有 CLI")).lineLimit(1)
                Spacer(minLength: 0)
                if selection == provider { Image(systemName: "checkmark").font(.caption.weight(.medium)) }
            }
            .padding(6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection == provider ? .isSelected : [])
    }
}
