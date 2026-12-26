import SwiftUI

/// Alerts belong to the persistent menu control, never to its transient items.
struct SubscriptionMenu: View {
    let client: Client
    let subscription: SubscriptionDisplay
    @Binding var importSource: SubscriptionImportSource?
    @State private var generation: UUID?
    @State private var draft = ""
    @State private var renaming = false
    @State private var removing = false

    private var blocked: Bool {
        !subscription.isCustom || importSource != nil || subscription.blocked
    }

    private var trimmedName: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var validName: Bool {
        let name = trimmedName
        return name.utf8.count <= 512 && (1...80).contains(name.count) && !name.contains("://")
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    var body: some View {
        Menu {
            Button {
                guard !blocked, !client.locationChangesBlocked, client.library.generation == subscription.generation else { return }
                generation = client.library.generation
                draft = subscription.cardTitle
                renaming = true
            } label: {
                Label("Переименовать", systemImage: "pencil")
            }
            .accessibilityIdentifier(subscription.identifier("subscription.rename"))

            Button {
                guard !blocked, !client.locationChangesBlocked, client.library.generation == subscription.generation else { return }
                importSource = .changeURL(subscription.id, client.library.generation)
            } label: {
                Label("Изменить URL", systemImage: "link")
            }
            .accessibilityIdentifier(subscription.identifier("subscription.changeURL"))

            Divider()
            Button(role: .destructive) {
                guard !blocked, !client.locationRemovalBlocked, client.library.generation == subscription.generation else { return }
                generation = client.library.generation
                removing = true
            } label: {
                Label("Удалить подписку", systemImage: "trash")
            }
            .disabled(subscription.removalBlocked)
            .accessibilityIdentifier(subscription.identifier("subscription.remove"))
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .buttonStyle(.borderless)
        .tint(.drugLeaf)
        .disabled(blocked)
        .accessibilityLabel("Действия для \(subscription.cardTitle)")
        .accessibilityIdentifier(subscription.identifier("subscription.menu"))
        .alert("Переименовать", isPresented: $renaming) {
            TextField("Название", text: $draft)
            Button("Сохранить") {
                guard !blocked, validName, generation == client.library.generation else { return }
                let name = trimmedName
                client.run { [client, id = subscription.id, generation] in
                    try client.renameSubscription(id: id, name: name, generation: generation)
                }
            }
            .disabled(!validName)
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Введите от 1 до 80 символов.")
        }
        .confirmationDialog("Удалить «\(subscription.cardTitle)»?", isPresented: $removing, titleVisibility: .visible) {
            Button("Удалить с iPhone", role: .destructive) {
                guard !blocked, !client.locationRemovalBlocked, generation == client.library.generation else { return }
                client.run { [client, id = subscription.id, generation] in
                    try await client.removeSubscription(id: id, generation: generation)
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("С iPhone будут удалены эта подписка и её локации. Если профиль VPN связан с подпиской, он тоже будет удалён. Другие подписки сохранятся.")
        }
        .onChange(of: subscription.generation) { _ in cancelDialogs() }
        .onChange(of: subscription.id) { _ in cancelDialogs() }
        .onChange(of: blocked) { if $0 { cancelDialogs() } }
        .onChange(of: subscription.removalBlocked) { if $0 { removing = false } }
    }

    private func cancelDialogs() {
        renaming = false
        removing = false
        draft = ""
    }
}
