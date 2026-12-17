import SwiftUI

extension Root {
    var account: some View {
        List {
            if client.signedIn {
                profileHeaderSection
                subscriptionOverviewSection
                renewalSection
                accountSupportSection
                Section {
                    Button(role: .destructive) {
                        confirmation = .logout
                    } label: {
                        Label("Выйти из аккаунта", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                }
            } else {
                signInSection
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Профиль")
        .disabled(client.busy)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                supportToolbarButton
                if client.signedIn {
                    Button("Обновить", systemImage: "arrow.clockwise") {
                        client.run {
                            if let jwt = Vault.token {
                                try await client.refresh(jwt)
                            }
                        }
                    }
                }
            }
        }
    }

    private var profileHeaderSection: some View {
        Section {
            VStack(spacing: 10) {
                Group {
                    if let url = client.photo {
                        AsyncImage(url: url) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            Image(systemName: "person.crop.circle.fill")
                                .resizable()
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(Color.drugMint)
                        }
                    } else {
                        ZStack {
                            Circle().fill(Color.drugForest.gradient)
                            Text(String((client.account.isEmpty ? "I" : client.account).prefix(1)).uppercased())
                                .font(.system(size: 34, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white)
                        }
                    }
                }
                .frame(width: 78, height: 78)
                .clipShape(Circle())

                VStack(spacing: 3) {
                    Text(client.account.isEmpty ? "iDrug" : client.account)
                        .font(.title2.weight(.bold))
                    if !client.email.isEmpty {
                        Text(client.email)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                statusBadge
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .listRowBackground(Color.clear)
        }
    }

    @ViewBuilder private var statusBadge: some View {
        let active = client.subscriptionStatus == "active"
        let expired = client.subscriptionStatus == "expired"
        let color: Color = active ? .drugLime : expired ? .orange : .secondary
        let title = active ? "Подписка активна" : expired ? "Подписка истекла" : "Статус подписки"
        HStack(spacing: 5) {
            Image(systemName: active ? "checkmark.seal.fill" : expired ? "clock.badge.exclamationmark" : "person.badge.shield.checkmark")
            Text(title)
            if let days = client.daysLeft, days >= 0 {
                Text("· \(days) дн.").monospacedDigit()
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .liquidGlassCapsule(tint: color)
    }

    @ViewBuilder private var subscriptionOverviewSection: some View {
        Section("Доступ и устройства") {
            if !client.expiry.isEmpty {
                LabeledContent {
                    Text(String(client.expiry.prefix(10))).monospacedDigit()
                } label: {
                    SettingsLabel(title: "Действует до", symbol: "calendar", color: .drugLime)
                }
            }

            Button {
                showDevices = true
            } label: {
                HStack {
                    SettingsLabel(title: "Мои устройства", symbol: "laptopcomputer.and.iphone", color: .drugMint)
                    Spacer()
                    Text(deviceSummary)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)

            if client.library.servers.isEmpty && client.inactive {
                Button {
                    client.run { try await client.restoreSubscription() }
                } label: {
                    SettingsLabel(title: "Загрузить локации на iPhone", symbol: "arrow.down.circle.fill", color: .drugMint)
                }
            }
        }

        if client.google || !client.telegram.isEmpty {
            Section("Способы входа") {
                if client.google {
                    LabeledContent("Google", value: "Подключён")
                }
                if !client.telegram.isEmpty {
                    LabeledContent("Telegram", value: client.telegram)
                }
            }
        }
    }

    private var renewalSection: some View {
        Section("Управление тарифом") {
            if !client.prices.isEmpty {
                Picker("Период", selection: $duration) {
                    ForEach(client.prices.keys.sorted(), id: \.self) { days in
                        Text(days % 30 == 0 ? "\(days / 30) мес." : "\(days) дн.").tag(days)
                    }
                }
                .onChange(of: client.prices, initial: true) {
                    if client.prices[duration] == nil {
                        duration = client.prices.keys.min() ?? 0
                    }
                }
                if let amount = client.prices[duration] {
                    LabeledContent("Стоимость", value: "\(amount) ₽")
                }
            }
            NavigationLink {
                Benefits(client: client, initialDuration: duration)
            } label: {
                SettingsLabel(title: "Продление, промокод и семья", symbol: "creditcard.fill", color: .drugMint)
            }
        }
    }

    private var accountSupportSection: some View {
        Section("Помощь") {
            Button {
                showSupport = true
            } label: {
                SettingsLabel(title: "Написать в поддержку", symbol: "bubble.left.and.bubble.right.fill", color: .drugMint)
            }
        }
    }

    private var signInSection: some View {
        Section {
            VStack(spacing: 16) {
                Image(systemName: "person.crop.circle.badge.checkmark")
                    .font(.system(size: 48))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.drugMint)

                VStack(spacing: 5) {
                    Text("Аккаунт iDrug")
                        .font(.title3.weight(.bold))
                    Text("Войдите, чтобы автоматически синхронизировать Smart-профили, управлять устройствами и семейным доступом.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if client.loginActive {
                    VStack(spacing: 10) {
                        ProgressView("Ожидаем подтверждение входа…")
                        Button("Отменить") {
                            client.cancelLogin()
                        }
                        .glassSecondaryButton()
                    }
                } else {
                    LiquidGlassGroup(spacing: 10) {
                        VStack(spacing: 10) {
                            Button {
                                client.googleLogin()
                            } label: {
                                Label("Войти через Google", systemImage: "person.badge.key.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .glassPrimaryButton()

                            Button {
                                client.login(safari: false)
                            } label: {
                                Label("Войти через браузер", systemImage: "safari")
                                    .frame(maxWidth: .infinity)
                            }
                            .glassSecondaryButton()

                            Button {
                                importing = true
                            } label: {
                                Label("Импортировать ссылку вручную", systemImage: "link.badge.plus")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderless)
                            .padding(.top, 4)
                            .disabled(cannotEditLocations)
                        }
                    }
                }
            }
            .padding(.vertical, 12)
        }
    }

    var deviceSummary: String {
        if let n = client.deviceCount, let total = client.deviceLimit {
            return "\(n) из \(total)"
        }
        return String(client.devices.count)
    }

    var deviceSheet: some View {
        NavigationStack {
            List {
                Section {
                    if client.devices.isEmpty {
                        ContentUnavailableView(
                            "Нет активных устройств",
                            systemImage: "iphone.slash",
                            description: Text("Подключённые устройства появятся здесь после использования подписки.")
                        )
                    } else {
                        ForEach(client.devices, id: \.self) { entry in
                            if let id = entry["id"] {
                                deviceRow(entry, id: id)
                            }
                        }
                    }
                } header: {
                    Text("Занято мест · \(deviceSummary)")
                } footer: {
                    Text("Отвяжите старые устройства, если достигнут лимит подключений.")
                }
            }
            .navigationTitle("Устройства")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { showDevices = false }
                }
            }
            .alert(
                "Устройства",
                isPresented: Binding(
                    get: { client.warning != nil },
                    set: { if !$0 { client.warning = nil } }
                )
            ) {
                Button("ОК", role: .cancel) {}
            } message: {
                Text(client.warning ?? "")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func deviceRow(_ entry: [String: String], id: String) -> some View {
        let name = entry["name"] ?? "Устройство"
        let osName = entry["os"] ?? ""
        let seen = String((entry["seen"] ?? "").prefix(10))
        let detail = [osName, seen].filter { !$0.isEmpty }.joined(separator: " · ")

        return HStack(spacing: 12) {
            Image(systemName: deviceSymbol(for: osName))
                .font(.title3)
                .foregroundStyle(Color.drugMint)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.body)
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button(role: .destructive) {
                showDevices = false
                confirmation = .unlinkDevice(id: id, name: name)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Отвязать \(name)")
        }
        .disabled(client.busy)
    }

    private func deviceSymbol(for osName: String) -> String {
        let lower = osName.lowercased()
        if lower.contains("ios") || lower.contains("iphone") { return "iphone" }
        if lower.contains("ipad") { return "ipad" }
        if lower.contains("mac") { return "laptopcomputer" }
        if lower.contains("win") || lower.contains("linux") { return "desktopcomputer" }
        if lower.contains("android") { return "smartphone" }
        return "display"
    }
}
