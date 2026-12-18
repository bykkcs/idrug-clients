import SwiftUI

struct LinkedAccounts: View {
    @ObservedObject var client: Client
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @State private var awaitingTelegram = false

    // A profile request can still be in flight when Telegram returns.
    private var readyToCheck: Bool { phase == .active && !client.busy && !client.loginActive }

    var body: some View {
        Section("Связанные аккаунты") {
            if client.telegram.isEmpty {
                Button("Привязать Telegram") {
                    guard let url = URL(string: "https://t.me/iDrugConnections_bot?start=link") else { return }
                    awaitingTelegram = true
                    openURL(url) { accepted in
                        if !accepted {
                            awaitingTelegram = false
                            client.warning = String(localized: "Не удалось открыть Telegram.")
                        }
                    }
                }
            } else {
                LabeledContent("Telegram") { Text("Привязан") }
            }
            if client.google {
                LabeledContent("Google") { Text("Привязан") }
            } else {
                Button("Привязать Google") { client.linkGoogle() }
            }
        }
        .disabled(client.busy || client.loginActive || client.vpnBusy)
        .onChange(of: readyToCheck) { ready in
            guard ready, awaitingTelegram else { return }
            awaitingTelegram = false
            guard client.signedIn, let token = Vault.token else { return }
            client.run { try await client.refreshLinkedAccounts(token) }
        }
    }
}
