import ImageIO
import SwiftUI

extension Root {
    var account: some View {
        Group {
            if client.signedIn {
                List {
                    if client.account.isEmpty {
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
                List { signInSection }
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
            AccountIdentity(name: client.account, detail: client.email, url: client.photo, guest: false)
                .privacySensitive()
        }
    }

    private var subscriptionSummarySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                switch client.subscriptionStatus {
                case "active":
                    Label("Подписка активна", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(Color.drugLeaf)
                case "expired":
                    Label("Подписка истекла", systemImage: "clock.badge.exclamationmark")
                default:
                    Label("Статус подписки не подтверждён", systemImage: "person.crop.circle")
                }
                if !client.expiry.isEmpty {
                    LabeledContent("Дата окончания", value: formatISODate(client.expiry))
                        .font(.subheadline)
                }
                if let days = client.daysLeft, days >= 0 {
                    LabeledContent("Дней осталось", value: days.formatted())
                        .font(.subheadline.monospacedDigit())
                }
            }
            .padding(.vertical, 4)
            NavigationLink {
                PlanScreen(client: client)
            } label: {
                SettingsLabel(title: "Управление тарифом", symbol: "creditcard.fill", color: .drugLeaf)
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

private struct AccountIdentity: View {
    let name: String
    let detail: String
    let url: URL?
    let guest: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.displayScale) private var scale
    @State private var thumbnail: CGImage?
    @State private var loadedURL: URL?

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 14))
        layout {
            avatar
                .frame(width: 56, height: 56)
                .clipShape(Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.title3.weight(.semibold))
                if !detail.isEmpty {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .task(id: url) {
            guard loadedURL != url else { return }
            loadedURL = nil
            thumbnail = nil
            guard let url else { return }
            let pixels = Int((56 * scale).rounded(.up))
            guard let image = try? await accountThumbnail(url: url, pixels: pixels),
                  !Task.isCancelled else { return }
            loadedURL = url
            thumbnail = image
        }
    }

    @ViewBuilder private var avatar: some View {
        if guest {
            Image(systemName: "person.crop.circle.fill")
                .resizable()
                .scaledToFit()
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.drugLeaf)
        } else if loadedURL == url, let thumbnail {
            Image(decorative: thumbnail, scale: scale)
                .resizable()
                .scaledToFill()
        } else {
            Circle().fill(Color.drugForest)
                .overlay {
                    Text(String(name.prefix(1)).uppercased())
                        .font(.title.weight(.semibold))
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                        .foregroundStyle(.white)
                }
        }
    }
}

// Decode only the display-sized thumbnail, outside the UI actor. No client headers or cookies.
@concurrent
private func accountThumbnail(url: URL, pixels: Int) async throws -> CGImage? {
    guard url.scheme == "https", url.user == nil, url.password == nil else { return nil }
    let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
    let (data, response) = try await ApiClient.bounded(request, limit: 2 * 1024 * 1024, cookies: false)
    try Task.checkCancellation()
    guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
          let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: pixels
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
}

// MARK: - Pricing and promo codes

private struct PlanScreen: View {
    @ObservedObject var client: Client
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    private enum PaymentStage {
        case idle, requesting, opening, awaitingReturn
    }

    @State private var paymentStage = PaymentStage.idle
    @State private var request: Task<Void, Never>?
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
        // The server might omit the default 30-day offer.
        let selection = Binding<UInt32>(
            get: { client.prices[selectedDuration] != nil ? selectedDuration : durations.first ?? selectedDuration },
            set: { selectedDuration = $0 }
        )
        Form {
            if durations.isEmpty {
                if client.busy {
                    ProgressView("Получаем тарифы…")
                } else {
                    Text("Тарифы недоступны. Обновите профиль или откройте личный кабинет.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    Picker("Тариф", selection: selection) {
                        ForEach(durations, id: \.self) { days in
                            if let price = client.prices[days] {
                                Text(verbatim: "\(planTitle(days)) · \(price.formatted()) ₽").tag(days)
                            }
                        }
                    }
                    .pickerStyle(.inline)
                    .disabled(blocked)
                    .adaptiveSelectionHaptic(trigger: selectedDuration)
                }
                Section {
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
                } footer: {
                    Text("Оплата откроется в браузере. После возвращения проверьте срок подписки в профиле.")
                }
            }

            Link(destination: URL(string: "https://idrug.pw/profile")!) {
                SettingsLabel(title: "Личный кабинет на сайте", symbol: "safari.fill", color: .drugMint)
            }
        }
        .navigationTitle("Управление тарифом")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .onAppear { selectAvailablePlan() }
        .onDisappear { request?.cancel() }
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
                    .labelStyle(.titleAndIcon)
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(.white)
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
            try await client.refresh(token, afterPayment: true)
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
        request = Task {
            defer {
                request = nil
                if paymentStage == .requesting { paymentStage = .idle }
            }
            do {
                let url = try await ApiClient.shared.createPayment(
                    duration: duration,
                    promoCode: appliedPromo,
                    token: owner
                )
                try Task.checkCancellation()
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
                guard !Task.isCancelled else { return }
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
        request = Task {
            defer {
                request = nil
                promoBusy = false
            }
            do {
                let response = try await ApiClient.shared.validatePromo(duration: duration, code: code, token: owner)
                try Task.checkCancellation()
                guard owner == Vault.token, selectedDuration == duration, code == promo else { return }
                quote = response
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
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
                    } else if !client.account.isEmpty {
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

struct ImportedLocations: View {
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
                if let issue = client.vpnIssue {
                    Text(issue)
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
