import SwiftUI

/// The source button owns the popover. A refresh must invalidate old consent.
struct RemoveLibraryButton: View {
    @ObservedObject var client: Client
    @State private var confirming = false
    @State private var generation: UUID?

    var body: some View {
        Button(role: .destructive) {
            generation = client.library.generation
            confirming = true
        } label: {
            Label("Удалить", systemImage: "trash")
        }
        .disabled(client.locationRemovalBlocked)
        .accessibilityIdentifier("subscription.remove")
        .confirmationDialog("Удалить подписку и локации?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Удалить с iPhone", role: .destructive) {
                guard !client.locationRemovalBlocked, !client.library.servers.isEmpty,
                      generation == client.library.generation else { return }
                client.run { try await client.removeAllLocations() }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Ссылка, локации и избранное будут удалены с этого iPhone. Аккаунт и оплаченный срок сохранятся.")
        }
        .onChange(of: client.library.generation) { _ in confirming = false }
        .onChange(of: client.library.source) { _ in confirming = false }
        .onChange(of: client.locationRemovalBlocked) { if $0 { confirming = false } }
    }
}
