import SwiftUI

/// Only independently imported locations expose inspection and batch removal.
struct ImportedLocations: View {
    @ObservedObject var client: Client
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    @State private var confirming = false

    private var blocked: Bool {
        client.locationRemovalBlocked || client.library.isSubscription
    }

    var body: some View {
        List {
            Section {
                ForEach(client.library.servers) { server in
                    Button {
                        if !selected.insert(server.id).inserted { selected.remove(server.id) }
                    } label: {
                        HStack {
                            Image(systemName: selected.contains(server.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected.contains(server.id) ? Color.drugLeaf : Color.secondary)
                                .accessibilityHidden(true)
                            Text(server.title).foregroundStyle(.primary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(selected.contains(server.id) ? .isSelected : [])
                }
            } footer: {
                if let issue = client.vpnIssue {
                    Text(issue)
                } else if !client.inactive {
                    Text("Для удаления отключите VPN.")
                }
            }
            Button("Удалить выбранные (\(selected.count.formatted()))", systemImage: "trash", role: .destructive) {
                confirming = true
            }
            .disabled(selected.isEmpty || blocked)
            .confirmationDialog("Удалить с iPhone?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Удалить", role: .destructive) {
                    guard !blocked, !selected.isEmpty else { return }
                    let ids = selected
                    if Set(client.library.servers.map(\.id)) == ids {
                        client.run {
                            try await client.removeAllLocations()
                            dismiss()
                        }
                    } else {
                        client.edit { lib in
                            lib.servers.removeAll { ids.contains($0.id) }
                            if ids.contains(lib.selected) { lib.selected = lib.servers.first?.id ?? "" }
                        }
                    }
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                if selected.count == client.library.servers.count {
                    Text("Все импортированные локации будут удалены с этого iPhone. Аккаунт сохранится.")
                } else {
                    Text("Будут удалены только выбранные локации. Остальные останутся на устройстве.")
                }
            }
        }
        .navigationTitle("Импортированные")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !client.library.servers.isEmpty {
                Button(selected.count == client.library.servers.count ? String(localized: "Снять выбор") : String(localized: "Выбрать все")) {
                    selected = selected.count == client.library.servers.count ? [] : Set(client.library.servers.map(\.id))
                }
            }
        }
        .onChange(of: blocked) { if $0 { confirming = false } }
        .onChange(of: client.library.source) { _ in
            if client.library.isSubscription { dismiss() }
            selected.removeAll()
            confirming = false
        }
        .onChange(of: client.library.revision) { _ in
            selected.removeAll()
            confirming = false
        }
    }
}

struct ServerRemoval: ViewModifier {
    let client: Client
    let id: String
    let title: String
    @Binding var deletionID: String?

    @ViewBuilder func body(content: Content) -> some View {
        if client.library.isSubscription {
            content
        } else {
            manualLocation(content)
        }
    }

    private func manualLocation(_ content: Content) -> some View {
        content.confirmationDialog(
            "Удалить «\(title)»?",
            isPresented: Binding(
                get: { deletionID == id },
                set: { if !$0 && deletionID == id { deletionID = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Удалить", role: .destructive) {
                guard !client.library.isSubscription, !client.locationRemovalBlocked, client.library.servers.contains(where: { $0.id == id }) else { return }
                if client.library.servers.count == 1 {
                    client.run { try await client.removeAllLocations() }
                } else {
                    client.edit { lib in
                        lib.servers.removeAll { $0.id == id }
                        if lib.selected == id { lib.selected = lib.servers.first?.id ?? "" }
                    }
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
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

    var body: some View {
        NavigationStack {
            ServerDetails(server: server)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Готово") { dismiss() }
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

private struct ServerDetails: View {
    let server: Server

    var body: some View {
        List {
            Section("Основное") {
                LabeledContent("Название", value: server.title)
                LabeledContent("Протокол", value: server.family)
                if let transport = server.transport {
                    LabeledContent("Транспорт", value: transport)
                }
                LabeledContent("Раздел", value: server.locationKind.inSmartSection ? "Smart" : String(localized: "Обычные"))
                LabeledContent("Режим", value: server.isSmart ? String(localized: "Smart-маршрутизация") : String(localized: "Прямой туннель"))
                LabeledContent("Размер профиля", value: String(localized: "\(max(1, server.configSize / 1024).formatted()) КиБ"))
            }
            Section {
                Text("Секретные ключи, UUID и пароли скрыты из предпросмотра для безопасности.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .privacySensitive()
        .navigationTitle("Параметры профиля")
        .navigationBarTitleDisplayMode(.inline)
    }
}
