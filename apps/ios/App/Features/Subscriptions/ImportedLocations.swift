import SwiftUI

/// Keep the action bound to the list the user actually saw. A refresh may
/// reuse server IDs between opening the dialog and tapping Delete.
struct ManualRemoval {
    let ids: Set<String>
    let generation: UUID?

    @MainActor func confirm(in client: Client) {
        guard !client.locationRemovalBlocked, !ids.isEmpty, client.library.generation == generation else { return }
        client.run { try await client.removeManualLocations(ids, generation: generation) }
    }
}

/// Only independently imported locations expose inspection and batch removal.
struct ImportedLocations: View {
    @ObservedObject var client: Client
    @State private var selected = Set<String>()
    @State private var removal: ManualRemoval?

    private var blocked: Bool { client.locationRemovalBlocked }

    var body: some View {
        let manual = client.library.manualServers
        Group {
            if manual.isEmpty {
                ScrollView {
                    EmptyStateView(String(localized: "Нет импортированных локаций"), systemImage: "globe")
                }
            } else {
                List(selection: $selected) {
                    Section {
                        ForEach(manual) { server in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: server.title)
                                Text(verbatim: server.protocolSummary)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .accessibilityElement(children: .combine)
                            .privacySensitive()
                            .tag(server.id)
                        }
                    } header: {
                        if blocked, let issue = client.vpnIssue {
                            Text(issue).textCase(nil)
                        } else if !client.inactive {
                            Text("Для удаления отключите VPN.").textCase(nil)
                        }
                    }
                }
                .environment(\.editMode, .constant(.active))
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if !selected.isEmpty {
                        deleteButton(total: manual.count)
                            .padding(.horizontal)
                            .padding(.vertical, 8)
                            .background(.bar)
                    }
                }
            }
        }
        .navigationTitle("Импортированные")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !manual.isEmpty {
                Button(selected.count == manual.count ? String(localized: "Снять выбор") : String(localized: "Выбрать все")) {
                    selected = selected.count == manual.count ? [] : Set(manual.map(\.id))
                }
            }
        }
        .onChange(of: blocked) { if $0 { removal = nil } }
        .onChange(of: client.library.revision) { _ in
            selected.removeAll()
            removal = nil
        }
    }

    private func deleteButton(total: Int) -> some View {
        Button(role: .destructive) {
            guard !blocked, !selected.isEmpty else { return }
            removal = ManualRemoval(ids: selected, generation: client.library.generation)
        } label: {
            Label("Удалить выбранные (\(selected.count.formatted()))", systemImage: "trash")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .disabled(blocked)
        .confirmationDialog("Удалить с iPhone?", isPresented: Binding(
            get: { removal != nil },
            set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible, presenting: removal) { request in
            Button("Удалить", role: .destructive) { request.confirm(in: client) }
            Button("Отмена", role: .cancel) {}
        } message: { request in
            if request.ids.count == total {
                Text("Все импортированные локации будут удалены с этого iPhone. Аккаунт сохранится.")
            } else {
                Text("Будут удалены только выбранные локации. Остальные останутся на устройстве.")
            }
        }
    }
}

struct ServerRemoval: ViewModifier {
    let client: Client
    let id: String
    let title: String
    let manual: Bool
    @Binding var removal: ManualRemoval?

    @ViewBuilder func body(content: Content) -> some View {
        if !manual {
            content
        } else {
            manualLocation(content)
        }
    }

    private func manualLocation(_ content: Content) -> some View {
        content.confirmationDialog(
            "Удалить «\(title)»?",
            isPresented: Binding(
                get: { removal?.ids.contains(id) == true },
                set: { if !$0 && removal?.ids.contains(id) == true { removal = nil } }
            ),
            titleVisibility: .visible, presenting: removal
        ) { request in
            Button("Удалить", role: .destructive) { request.confirm(in: client) }
            Button("Отмена", role: .cancel) {}
        } message: { _ in
            if client.library.servers.count == 1 {
                Text("Это последняя локация. Профиль VPN также будет удалён с iPhone.")
            } else {
                Text("Локация будет удалена с iPhone.")
            }
        }
    }
}

struct ServerInspectorSheet: View {
    let server: Server
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            ServerDetails(server: server)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Готово") { dismiss() }
                    }
                }
        }
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

private struct ServerDetails: View {
    let server: Server

    var body: some View {
        List {
            Section {
                LabeledContent("Название", value: server.title)
                LabeledContent("Протокол", value: server.family)
                if let transport = server.transport {
                    LabeledContent("Транспорт", value: transport)
                }
                LabeledContent("Раздел", value: server.locationKind.inSmartSection ? "Smart" : String(localized: "Обычные"))
                LabeledContent("Режим", value: server.isSmart ? String(localized: "Smart-маршрутизация") : String(localized: "Прямой туннель"))
                LabeledContent("Размер профиля", value: String(localized: "\(max(1, server.configSize / 1024).formatted()) КиБ"))
            } header: {
                Text("Основное")
            } footer: {
                Text("Секретные ключи, UUID и пароли скрыты из предпросмотра для безопасности.")
            }
        }
        .labeledContentStyle(AdaptiveValueStyle())
        .privacySensitive()
        .navigationTitle("Параметры профиля")
        .navigationBarTitleDisplayMode(.inline)
    }
}
