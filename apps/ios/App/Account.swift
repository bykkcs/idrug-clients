import SwiftUI

extension Root {
    var account: some View {
        List {
            if client.signedIn {
                if client.account.isEmpty && client.busy {
                    ProgressView("Обновляем профиль…")
                } else {
                    profileHeaderSection
                    subscriptionSummarySection
                    PricingPromoSection(client: client)
                    accessAndDevicesSection
                    linkedAccountsSection
                }
                signOutSection
            } else {
                signInSection
            }
            if !client.library.official && !client.library.servers.isEmpty {
                importedSection
            }
        }
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Профиль")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if client.signedIn {
                    if client.busy {
                        ProgressView()
                    } else {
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
    }

    // MARK: - Header

    private var profileHeaderSection: some View {
        Section {
            VStack(spacing: 10) {
                profileAvatar
                    .frame(width: 80, height: 80)
                    .clipShape(Circle())
                    .accessibilityHidden(true)

                VStack(spacing: 3) {
                    Text(client.account.isEmpty ? "iDrug" : client.account)
                        .font(.title2.weight(.bold))
                    if !client.email.isEmpty {
                        Text(client.email)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.center)
                .privacySensitive()
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .listRowBackground(Color.clear)
        }
    }

    @ViewBuilder private var profileAvatar: some View {
        if let url = client.photo {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                case .failure, .empty:
                    avatarMonogram
                @unknown default:
                    avatarMonogram
                }
            }
        } else {
            avatarMonogram
        }
    }

    private var avatarMonogram: some View {
        ZStack {
            Circle().fill(Color.drugForest)
            Text(String((client.account.isEmpty ? "I" : client.account).prefix(1)).uppercased())
                .font(.largeTitle.weight(.semibold))
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .foregroundStyle(.white)
        }
    }

    private var subscriptionSummarySection: some View {
        Section("Подписка iDrug") {
            switch client.subscriptionStatus {
            case "active":
                Label("Подписка активна", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(Color.drugLeaf)
            case "expired":
                Label("Подписка истекла", systemImage: "clock.badge.exclamationmark")
            default:
                if client.account.isEmpty {
                    Label("Не удалось получить данные профиля", systemImage: "exclamationmark.triangle")
                    Button("Повторить") {
                        client.run {
                            guard let jwt = Vault.token else { throw ApiError.loginRequired }
                            try await client.refresh(jwt)
                        }
                    }
                    .disabled(client.busy)
                } else {
                    Label("Статус подписки не подтверждён", systemImage: "person.crop.circle")
                }
            }

            if !client.expiry.isEmpty {
                LabeledContent("Дата окончания", value: formatISODate(client.expiry))
            }
            if let days = client.daysLeft, days >= 0 {
                LabeledContent("Дней осталось", value: days.formatted())
                    .monospacedDigit()
            }

            if client.library.servers.isEmpty && client.inactive {
                Button {
                    client.run { try await client.restoreSubscription() }
                } label: {
                    SettingsLabel(title: "Загрузить локации на iPhone", symbol: "arrow.down.circle.fill", color: .drugMint)
                }
                .disabled(client.locationChangesBlocked)
            }
        }
    }

    // MARK: - Devices, Family & Referrals

    private var accessAndDevicesSection: some View {
        Section("Доступ и бонусы") {
            Button {
                showDevices = true
            } label: {
                LabeledContent {
                    Text(client.accountDeviceSummary).monospacedDigit()
                } label: {
                    SettingsLabel(title: "Мои устройства", symbol: "laptopcomputer.and.iphone", color: .drugMint)
                }
            }

            NavigationLink {
                Benefits(client: client)
            } label: {
                SettingsLabel(title: "Семья и рефералы", symbol: "person.2.fill", color: .drugLeaf)
            }
        }
    }

    @ViewBuilder private var linkedAccountsSection: some View {
        if client.google || !client.telegram.isEmpty {
            Section("Способы входа") {
                if client.google {
                    LabeledContent {
                        ContentBadgePill(String(localized: "Подключён"), symbol: "checkmark", tone: .success)
                    } label: {
                        SettingsLabel(title: "Google", symbol: "person.badge.key.fill", color: .drugMint)
                    }
                }
                if !client.telegram.isEmpty {
                    LabeledContent {
                        ContentBadgePill(String(localized: "Подключён"), symbol: "paperplane.fill", tone: .accent)
                    } label: {
                        SettingsLabel(title: "Telegram", symbol: "paperplane.fill", color: .blue)
                    }
                }
            }
        }
    }

    private var signOutBlocked: Bool {
        client.busy || client.vpnBusy || client.loginActive ||
            (client.library.official && (!client.canToggleVPN || client.vpnIssue != nil))
    }

    private var signOutSection: some View {
        Section {
            Button(role: .destructive) {
                confirmingLogout = true
            } label: {
                Label("Выйти из аккаунта", systemImage: "rectangle.portrait.and.arrow.right")
            }
            .disabled(signOutBlocked)
            .confirmationDialog("Выйти из аккаунта?", isPresented: $confirmingLogout, titleVisibility: .visible) {
                Button("Выйти", role: .destructive) {
                    guard !signOutBlocked else { return }
                    client.run { try await client.logout() }
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                if client.library.official {
                    Text("VPN iDrug отключится. Локации аккаунта будут удалены с этого iPhone. Оплаченный срок сохранится.")
                } else {
                    Text("Импортированные локации останутся на этом iPhone.")
                }
            }
        }
    }

    private var signInSection: some View {
        Section {
            VStack(spacing: 18) {
                Image(systemName: "person.crop.circle.badge.checkmark")
                    .font(.largeTitle)
                    .accessibilityHidden(true)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.drugMint)
                    .padding(.top, 8)

                VStack(spacing: 6) {
                    Text("Аккаунт iDrug")
                        .font(.title2.weight(.bold))
                    Text("Войдите, чтобы синхронизировать Smart-подписку, устройства, семью и бонусы.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if client.loginActive {
                    VStack(spacing: 12) {
                        ProgressView("Ожидаем подтверждение входа…")
                        Button("Отменить") {
                            client.cancelLogin()
                        }
                        .contentSecondaryButton()
                    }
                } else if client.busy {
                    ProgressView("Проверяем данные…")
                } else {
                    Button {
                        client.googleLogin()
                    } label: {
                        Label("Войти через Google", systemImage: "person.badge.key.fill")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .contentPrimaryButton()
                    .disabled(client.busy)
                }
                Link("Политика конфиденциальности", destination: URL(string: "https://idrug.pw/privacy")!)
                    .font(.footnote)
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .listRowBackground(Color.clear)
        }
    }

    private var importedSection: some View {
        Section("На этом iPhone") {
            NavigationLink {
                ImportedLocations(client: client)
            } label: {
                LabeledContent("Импортированные локации", value: client.library.servers.count.formatted())
            }
        }
    }

    var deviceSheet: some View {
        DevicesSheetView(client: client)
    }
}

// MARK: - Pricing and promo codes

private struct PricingPromoSection: View {
    @ObservedObject var client: Client
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    private enum PaymentStage {
        case idle, requesting, opening, awaitingReturn
    }

    @State private var paymentStage = PaymentStage.idle
    @State private var selectedDuration: UInt32 = 30
    @State private var promoCode = ""
    @State private var promoBusy = false
    @State private var quote: PromoQuote?
    @State private var promoError: String?
    @State private var payError: String?

    private var promo: String {
        promoCode.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var currentQuote: PromoQuote? {
        guard let quote, quote.duration == selectedDuration, quote.code == promo else { return nil }
        return quote
    }

    private var blocked: Bool { paymentStage != .idle || promoBusy || client.busy || client.loginActive }
    private var canPay: Bool { !blocked && client.prices[selectedDuration] != nil && (promo.isEmpty || currentQuote != nil) }
    private var readyToRefresh: Bool { phase == .active && !client.busy && !client.loginActive }

    var body: some View {
        let durations = client.prices.keys.sorted()
        Section {
            if durations.isEmpty {
                if client.busy {
                    ProgressView("Получаем тарифы…")
                } else {
                    Text("Тарифы недоступны. Обновите профиль или откройте личный кабинет.")
                        .foregroundStyle(.secondary)
                }
            } else {
                // Prices can arrive after this section appears, without the default 30-day plan.
                let selection = Binding<UInt32>(
                    get: { client.prices[selectedDuration] == nil ? (durations.first ?? selectedDuration) : selectedDuration },
                    set: { selectedDuration = $0 }
                )
                Picker("Тариф", selection: selection) {
                    ForEach(durations, id: \.self) { days in
                        if let price = client.prices[days] {
                            Text("\(planTitle(days)) · \(price.formatted()) ₽").tag(days)
                        }
                    }
                }
                .pickerStyle(.inline)
                .disabled(blocked)
                .adaptiveSelectionHaptic(trigger: selectedDuration)

                TextField("Промокод", text: $promoCode)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .privacySensitive()
                    .disabled(blocked)
                    .submitLabel(.done)
                    .onSubmit { applyPromo() }
                if !promo.isEmpty {
                    if promoBusy {
                        ProgressView("Проверяем промокод…")
                    } else if let quote = currentQuote {
                        LabeledContent("Итого", value: "\(quote.finalPriceRub.formatted()) ₽")
                            .font(.headline.monospacedDigit())
                        if quote.discountRub > 0 {
                            LabeledContent("Скидка", value: "\(quote.discountRub.formatted()) ₽")
                        }
                        if quote.bonusDays > 0 {
                            LabeledContent("Бонусные дни", value: quote.bonusDays.formatted())
                        }
                    } else {
                        Button("Применить промокод") { applyPromo() }
                            .disabled(blocked)
                        if let promoError { failure(promoError) }
                    }
                }

                paymentControl
                if let payError { failure(payError) }
            }

            Link(destination: URL(string: "https://idrug.pw/profile")!) {
                SettingsLabel(title: "Личный кабинет на сайте", symbol: "safari.fill", color: .drugMint)
            }
        } header: {
            Text("Управление тарифом")
        } footer: {
            Text("Оплата откроется в браузере. После возвращения проверьте срок подписки в профиле.")
        }
        .onAppear { selectAvailablePlan() }
        .onChange(of: client.prices) { _ in
            selectAvailablePlan()
            resetQuote()
        }
        .onChange(of: selectedDuration) { _ in resetQuote() }
        .onChange(of: promoCode) { _ in resetQuote() }
        .onChange(of: readyToRefresh) { ready in
            if ready { refreshAfterPayment() }
        }
    }

    @ViewBuilder private var paymentControl: some View {
        switch paymentStage {
        case .requesting, .opening:
            ProgressView("Подготовка оплаты…")
        case .awaitingReturn:
            // A browser can open beside the app without a scene phase change.
            Button("Проверить подписку", systemImage: "arrow.clockwise") {
                refreshAfterPayment()
            }
            .disabled(!readyToRefresh)
        case .idle:
            Button(action: startPayment) {
                Label(ctaTitle, systemImage: "creditcard.fill")
                    .frame(maxWidth: .infinity)
            }
            .contentPrimaryButton()
            .disabled(!canPay)
        }
    }

    private func refreshAfterPayment() {
        guard readyToRefresh, paymentStage == .awaitingReturn || paymentStage == .opening else { return }
        paymentStage = .idle
        client.run {
            guard let token = Vault.token else { throw ApiError.loginRequired }
            try await client.refresh(token)
        }
    }

    private func failure(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.footnote)
            .foregroundStyle(.red)
    }

    private func selectAvailablePlan() {
        if client.prices[selectedDuration] == nil, let first = client.prices.keys.min() {
            selectedDuration = first
        }
    }

    private func resetQuote() {
        quote = nil
        promoError = nil
        payError = nil
    }

    private var ctaTitle: String {
        if let quote = currentQuote {
            return String(localized: "Оплатить \(quote.finalPriceRub.formatted()) ₽")
        }
        if let price = client.prices[selectedDuration] {
            return String(localized: "Оплатить \(price.formatted()) ₽")
        }
        return String(localized: "Оплатить подписку")
    }

    private func startPayment() {
        guard canPay else { return }
        let duration = selectedDuration
        let appliedPromo = currentQuote?.code ?? ""
        let owner = Vault.token
        paymentStage = .requesting
        payError = nil
        Task {
            defer { if paymentStage == .requesting { paymentStage = .idle } }
            do {
                let url = try await ApiClient.shared.createPayment(
                    duration: duration,
                    promoCode: appliedPromo,
                    token: owner
                )
                guard owner == Vault.token, client.signedIn else { return }
                paymentStage = .opening
                openURL(url) { accepted in
                    guard paymentStage == .opening else { return }
                    if accepted {
                        paymentStage = .awaitingReturn
                    } else {
                        paymentStage = .idle
                        payError = String(localized: "Не удалось открыть страницу оплаты.")
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                payError = String(localized: "Не удалось получить ссылку на оплату. Повторите попытку.")
            }
        }
    }

    private func planTitle(_ days: UInt32) -> String {
        switch days {
        case 30: String(localized: "1 мес.")
        case 90: String(localized: "3 мес.")
        case 180: String(localized: "6 мес.")
        case 365: String(localized: "1 год")
        default: String(localized: "\(days.formatted()) дн.")
        }
    }

    private func applyPromo() {
        guard !blocked, !promo.isEmpty, client.prices[selectedDuration] != nil else { return }
        let code = promo
        let duration = selectedDuration
        let owner = Vault.token
        promoBusy = true
        resetQuote()
        Task {
            defer { promoBusy = false }
            do {
                let response = try await ApiClient.shared.validatePromo(duration: duration, code: code, token: owner)
                guard owner == Vault.token, selectedDuration == duration, code == promo else { return }
                quote = response
            } catch is CancellationError {
                return
            } catch {
                promoError = String(localized: "Не удалось применить промокод. Проверьте код и выбранный тариф.")
            }
        }
    }
}

// MARK: - Devices


private extension Client {
    var accountDeviceSummary: String {
        if let n = deviceCount, let total = deviceLimit {
            return String(localized: "\(n.formatted()) из \(total.formatted())")
        }
        return deviceCount?.formatted() ?? (devices.isEmpty ? "—" : devices.count.formatted())
    }
}

private struct DevicesSheetView: View {
    @ObservedObject var client: Client
    @Environment(\.dismiss) private var dismiss

    private struct Device: Identifiable {
        let id: String
        let name: String
        let osName: String
        let seen: String

        init?(_ entry: [String: String]) {
            guard let id = entry["id"], !id.isEmpty else { return nil }
            self.id = id
            name = entry["name"] ?? String(localized: "Устройство")
            osName = entry["os"] ?? ""
            seen = String((entry["seen"] ?? "").prefix(10))
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if client.devices.isEmpty && client.busy {
                        ProgressView("Получаем устройства…")
                    } else if client.devices.isEmpty {
                        EmptyStateView(
                            String(localized: "Нет данных об устройствах"),
                            systemImage: "iphone.slash",
                            description: String(localized: "Обновите список после подключения нового устройства.")
                        )
                    } else {
                        ForEach(client.devices.compactMap(Device.init)) { device in
                            DeviceRow(device: device, busy: client.busy) {
                                unlink(device)
                            }
                        }
                    }
                } header: {
                    Text("Занято мест · \(client.accountDeviceSummary)")
                } footer: {
                    Text("Отвяжите старые устройства, если достигнут лимит подключений.")
                }
            }
            .navigationTitle("Устройства")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if client.busy {
                        ProgressView()
                    } else {
                        Button("Обновить", systemImage: "arrow.clockwise") {
                            client.run {
                                guard let jwt = Vault.token else { throw ApiError.loginRequired }
                                try await client.loadDevices(jwt)
                            }
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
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

    private func unlink(_ device: Device) {
        guard client.devices.contains(where: { $0["id"] == device.id }) else { return }
        client.run {
            guard let jwt = Vault.token else { throw ApiError.loginRequired }
            try await ApiClient.shared.deleteDevice(id: device.id, token: jwt)
            try await client.loadDevices(jwt)
        }
    }

    private struct DeviceRow: View {
        let device: Device
        let busy: Bool
        let unlink: () -> Void
        @State private var confirming = false

        var body: some View {
            let detail = [device.osName, device.seen].filter { !$0.isEmpty }.joined(separator: " · ")
            HStack(spacing: 12) {
                Image(systemName: deviceSymbol)
                    .font(.title3)
                    .foregroundStyle(Color.drugMint)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name).font(.body)
                    if !detail.isEmpty {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .privacySensitive()
                .accessibilityElement(children: .combine)

                Spacer(minLength: 0)

                Button(role: .destructive) {
                    confirming = true
                } label: {
                    Image(systemName: "trash")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(busy)
                .accessibilityLabel("Отвязать \(device.name)")
                .confirmationDialog("Отвязать «\(device.name)»?", isPresented: $confirming, titleVisibility: .visible) {
                    Button("Отвязать устройство", role: .destructive, action: unlink)
                    Button("Отмена", role: .cancel) {}
                } message: {
                    Text("Устройство освободит место в лимите вашей подписки.")
                }
            }
        }

        private var deviceSymbol: String {
            let os = device.osName.lowercased()
            if os.contains("ios") || os.contains("iphone") { return "iphone" }
            if os.contains("ipad") { return "ipad" }
            if os.contains("mac") { return "laptopcomputer" }
            if os.contains("win") || os.contains("linux") { return "desktopcomputer" }
            if os.contains("android") { return "rectangle.portrait" }
            return "display"
        }
    }
}

private struct ImportedLocations: View {
    @ObservedObject var client: Client
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    @State private var confirming = false

    private var blocked: Bool {
        client.locationRemovalBlocked || client.library.official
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
            } header: {
                if client.library.source != nil { Text("Внешняя подписка") }
            } footer: {
                if client.vpnIssue != nil {
                    Text("Проверьте доступ к профилю VPN в настройках.")
                } else if !client.inactive {
                    Text("Для удаления отключите VPN.")
                } else if client.library.source != nil {
                    Text("Отдельные локации могут вернуться при обновлении. Чтобы убрать и ссылку, выберите все локации.")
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
                    Text("Все импортированные локации и ссылка будут удалены. Аккаунт сохранится.")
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
            selected.removeAll()
            confirming = false
        }
        .onChange(of: client.library.servers.map(\.id)) { _ in
            selected.removeAll()
            confirming = false
        }
    }
}
