import SwiftUI

struct LinkedAccounts: View {
    @ObservedObject var client: Client
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @State private var awaitingTelegram = false
    @State private var leftForTelegram = false

    // A profile request can still be in flight when Telegram returns.
    private var readyToCheck: Bool { phase == .active && !client.busy && !client.loginActive && !client.vpnBusy }
    private var returnedFromTelegram: Bool { awaitingTelegram && leftForTelegram && readyToCheck }

    var body: some View {
        Section("Связанные аккаунты") {
            if client.profile.links.telegram {
                linkedService("Telegram")
            } else if awaitingTelegram {
                // Keep a manual check if opening Telegram produces no scene transition.
                Button { checkTelegram() } label: {
                    Label("Проверить привязку Telegram", systemImage: "arrow.clockwise")
                }
            } else {
                Button {
                    guard let url = URL(string: "https://t.me/iDrugConnections_bot?start=link") else { return }
                    leftForTelegram = false
                    awaitingTelegram = true
                    openURL(url) { accepted in
                        if !accepted {
                            awaitingTelegram = false
                            client.warning = String(localized: "Не удалось открыть Telegram.")
                        }
                    }
                } label: {
                    Label("Привязать Telegram", systemImage: "link")
                }
            }
            if client.profile.links.google {
                linkedService("Google")
            } else {
                Button { client.linkGoogle() } label: {
                    Label("Привязать Google", systemImage: "link")
                }
            }
        }
        .disabled(client.busy || client.loginActive || client.vpnBusy)
        .onChange(of: phase) { next in
            if next != .active, awaitingTelegram { leftForTelegram = true }
        }
        .onChange(of: returnedFromTelegram) { returned in
            if returned { checkTelegram() }
        }
    }

    private func linkedService(_ name: String) -> some View {
        LabeledContent {
            Text("Привязан")
        } label: {
            Label {
                Text(verbatim: name)
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color.drugLeaf)
                    .accessibilityHidden(true)
            }
        }
        .labeledContentStyle(AdaptiveValueStyle())
    }

    private func checkTelegram() {
        guard readyToCheck, awaitingTelegram else { return }
        awaitingTelegram = false
        guard !client.profile.links.telegram, client.signedIn, let token = Vault.token else { return }
        client.run { try await client.refreshLinkedAccounts(token) }
    }
}
