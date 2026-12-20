import SwiftUI

extension Root {
    var account: some View {
        Group {
            if client.signedIn {
                List {
                    if client.profile.name.isEmpty {
                        accountLoadState
                    } else {
                        profileHeaderSection
                        subscriptionSummarySection
                        accessAndDevicesSection
                        LinkedAccounts(client: client)
                    }
                    signOutSection
                }
                .refreshable { await client.refreshAccount() }
            } else {
                List {
                    signInSection
                    if client.library.accountSubscription != nil { signOutSection }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Профиль")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { showSupport = true } label: {
                    Label("Поддержка", systemImage: "bubble.left.and.bubble.right")
                }
                .accessibilityHint("Открывает чат с поддержкой")
                .accessibilityIdentifier("tab.support")
                NavigationLink {
                    SettingsScreen(client: client)
                } label: {
                    Label("Настройки", systemImage: "gearshape")
                }
                .accessibilityIdentifier("profile.settings")
            }
        }
    }

    private var accountLoadState: some View {
        Section {
            if client.busy || !client.vpnLoaded {
                ProgressView("Обновляем профиль…")
            } else {
                Label("Не удалось получить данные профиля", systemImage: "exclamationmark.triangle")
                Button("Повторить") {
                    Task { await client.refreshAccount() }
                }
            }
        }
    }

    private var profileHeaderSection: some View {
        Section {
            AccountIdentity(name: client.profile.name, detail: client.profile.links.email, url: client.profile.photo, guest: false)
                .privacySensitive()
        }
    }

    private var subscriptionSummarySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                switch client.profile.subscriptionStatus {
                case "active":
                    Label("Подписка активна", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(Color.drugLeaf)
                case "expired":
                    Label("Подписка истекла", systemImage: "clock.badge.exclamationmark")
                default:
                    Label("Статус подписки не подтверждён", systemImage: "person.crop.circle")
                }
                if !client.profile.expiry.isEmpty {
                    LabeledContent("Дата окончания", value: formatISODate(client.profile.expiry))
                        .font(.subheadline)
                }
                if let days = client.profile.daysLeft, days >= 0 {
                    LabeledContent("Дней осталось", value: days.formatted())
                        .font(.subheadline.monospacedDigit())
                }
            }
            .labeledContentStyle(AdaptiveValueStyle())
            .font(.headline)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)
            NavigationLink {
                PlanScreen(client: client)
            } label: {
                SettingsLabel(title: "Управление тарифом", symbol: "creditcard.fill", color: .drugLeaf)
            }
        }
    }

    // MARK: - Devices & Referrals

    private var accessAndDevicesSection: some View {
        Section("Доступ и бонусы") {
            AccountDeviceButton(summary: client.accountDeviceSummary) { showDevices = true }

            NavigationLink {
                ReferralProgram()
            } label: {
                SettingsLabel(title: "Реферальная программа", symbol: "gift.fill", color: .drugLeaf)
            }
        }
    }

    private var signOutBlocked: Bool {
        client.busy || client.vpnBusy || client.loginActive ||
            (client.library.accountSubscription != nil && (!client.canToggleVPN || !client.canRemoveStoredProfiles))
    }

    private var signOutSection: some View {
        Section {
            Button(role: .destructive) {
                confirmingLogout = true
            } label: {
                if client.signedIn {
                    Label("Выйти из аккаунта", systemImage: "rectangle.portrait.and.arrow.right")
                } else {
                    Label("Завершить прежний сеанс", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
            .disabled(signOutBlocked)
            .confirmationDialog("Выйти из аккаунта?", isPresented: $confirmingLogout, titleVisibility: .visible) {
                Button("Выйти", role: .destructive) {
                    guard !signOutBlocked else { return }
                    client.run { try await client.logout() }
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                if client.logoutRemovesVPNProfile {
                    Text("VPN iDrug отключится. Локации аккаунта будут удалены с этого iPhone. Оплаченный срок сохранится.")
                } else if client.library.accountSubscription != nil {
                    Text("Локации аккаунта будут удалены. Ваши подписки и импортированные локации останутся на этом iPhone.")
                } else {
                    Text("Импортированные локации останутся на этом iPhone.")
                }
            }
        } footer: {
            if !client.signedIn {
                Text("На этом iPhone остались локации прежнего аккаунта. Перед входом в другой аккаунт завершите прежний сеанс.")
            }
        }
    }

    private var signInSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 16) {
                AccountIdentity(
                    name: String(localized: "Аккаунт iDrug"),
                    detail: String(localized: "Управляйте подпиской и устройствами."),
                    url: nil, guest: true
                )
                if client.loginActive {
                    ProgressView("Ожидаем подтверждение входа…")
                    Button("Отменить") { client.cancelLogin() }
                        .contentSecondaryButton()
                } else if client.busy {
                    ProgressView("Проверяем данные…")
                } else {
                    Button { client.googleLogin() } label: {
                        Text("Войти через Google")
                            .font(.headline)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                    }
                    .contentPrimaryButton()
                }
            }
            .padding(.vertical, 8)
        }
    }

    var deviceSheet: some View {
        DevicesSheetView(client: client)
    }
}

struct AccountDeviceButton: View {
    let summary: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            IconValueRow(title: Text("Мои устройства"), value: Text(verbatim: summary),
                         symbol: "laptopcomputer.and.iphone", color: .drugMint)
                .monospacedDigit()
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("profile.devices")
    }
}
