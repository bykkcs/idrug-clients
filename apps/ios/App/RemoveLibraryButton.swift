import SwiftUI

/// The source button owns the popover. A refresh must invalidate old consent.
struct RemoveLibraryButton: View {
    @ObservedObject var client: Client
    @State private var confirming = false
    @State private var ids = [String]()

    var body: some View {
        Button(role: .destructive) {
            ids = client.library.servers.map(\.id)
            confirming = true
        } label: {
            Label("Удалить подписку и все локации", systemImage: "trash")
        }
        .disabled(client.locationRemovalBlocked)
        .confirmationDialog("Удалить подписку и локации?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Удалить с iPhone", role: .destructive) {
                guard !client.locationRemovalBlocked, !ids.isEmpty,
                      ids == client.library.servers.map(\.id) else { return }
                client.run { try await client.removeAllLocations() }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Ссылка, локации и избранное будут удалены с этого iPhone. Аккаунт и оплаченный срок сохранятся.")
        }
        .onChange(of: client.library.source) { _ in confirming = false }
        .onChange(of: client.locationRemovalBlocked) { if $0 { confirming = false } }
    }
}
