import SwiftUI

/// Mixed-protocol groups need reordering. Keep this work off the UI actor.
@concurrent
private func manualLocationList(_ library: LibraryState, catalogue: LocationCatalogue) async -> ManualLocationList {
    ManualLocationList(library, catalogue: catalogue)
}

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
    @State private var snapshot: ManualLocationList?
    @State private var selected = Set<String>()
    @State private var removal: ManualRemoval?

    private var blocked: Bool { client.locationRemovalBlocked }

    var body: some View {
        let revision = client.library.revision
        let current = snapshot?.revision == revision
        let manual = current ? snapshot?.rows ?? [] : []
        Group {
            if !current {
                ProgressView()
            } else if manual.isEmpty {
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
                .bottomControlBar {
                    if !selected.isEmpty {
                        deleteButton(total: manual.count)
                            .padding(.horizontal)
                            .padding(.vertical, 8)
                            .floatingActionStyle()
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
        .task(id: revision) {
            guard !Task.isCancelled, revision == client.library.revision,
                  snapshot?.revision != revision else { return }
            selected.removeAll()
            removal = nil
            let list = await manualLocationList(client.library, catalogue: client.locationCatalogue(favoritesOnly: false))
            guard !Task.isCancelled, list.revision == client.library.revision else { return }
            snapshot = list
        }
    }

    private func deleteButton(total: Int) -> some View {
        Button(role: .destructive) {
            guard !blocked, !selected.isEmpty, snapshot?.revision == client.library.revision else { return }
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
                Text("Все локации, добавленные вручную, будут удалены. Если профиль VPN использует одну из них, он тоже будет удалён. Аккаунт сохранится.")
            } else {
                Text("Выбранные локации будут удалены. Если профиль VPN использует одну из них, он тоже будет удалён. Остальные локации сохранятся.")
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
                Text("Это последняя локация. Если установлен профиль VPN, он тоже будет удалён с iPhone.")
            } else {
                Text("Локация будет удалена с iPhone. Если профиль VPN использует эту локацию, он тоже будет удалён.")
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
