import SwiftUI

extension Root {
    var account: some View {
        List {
            if client.signedIn {
                profileHeaderSection
                subscriptionSummarySection
                PricingPromoSection(client: client)
                accessAndDevicesSection
                linkedAccountsSection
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
            if !client.library.official && !client.library.servers.isEmpty {
                importedSection
            }
        }
        .listStyle(.insetGrouped)
        .softScrollEdge()
        .scrollTabBarVisibility($tabBarHidden)
        .navigationTitle("Профиль")
        .toolbar(tabBarHidden ? .hidden : .visible, for: .tabBar)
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

                VStack(spacing: 3) {
                    Text(client.account.isEmpty ? "iDrug" : client.account)
                        .font(.title2.weight(.bold))
                    if !client.email.isEmpty {
                        Text(client.email)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                profileStatusPill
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
            Circle().fill(Color.drugForest.gradient)
            Text(String((client.account.isEmpty ? "I" : client.account).prefix(1)).uppercased())
                .font(.system(size: 34, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
        }
    }

    @ViewBuilder private var profileStatusPill: some View {
        let active = client.subscriptionStatus == "active"
        let expired = client.subscriptionStatus == "expired"
        let tone: StatusTone = active ? .success : expired ? .warning : .neutral
        let title = active ? "Подписка активна" : expired ? "Подписка истекла" : "Без подписки"
        let symbol = active ? "checkmark.seal.fill" : expired ? "clock.badge.exclamationmark" : "person.badge.shield.checkmark"
        ContentBadgePill(title, symbol: symbol, tone: tone)
    }

    // MARK: - Subscription Summary Card (1:1 Android SubscriptionSummary)

    private var subscriptionSummarySection: some View {
        let active = client.subscriptionStatus == "active"
        return Section {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: active ? "checkmark.shield.fill" : "shield.slash")
                    .font(.title2)
                    .foregroundStyle(active ? Color.drugLime : Color.orange)
                    .frame(width: 44, height: 44)
                    .background((active ? Color.drugLime : Color.orange).opacity(0.14), in: Circle())
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(active ? "Защита активна" : "Требуется продление")
                        .font(.headline)
                    if !client.expiry.isEmpty {
                        Text("До \(formatISODate(client.expiry))")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Выберите тариф ниже")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                if let days = client.daysLeft, days >= 0 {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text("\(days)")
                            .font(.title.weight(.bold).monospacedDigit())
                            .foregroundStyle(active ? Color.drugLeaf : Color.orange)
                        Text("дн.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 4)

            if client.library.servers.isEmpty && client.inactive {
                Button {
                    client.run { try await client.restoreSubscription() }
                } label: {
                    SettingsLabel(title: "Загрузить локации на iPhone", symbol: "arrow.down.circle.fill", color: .drugMint)
                }
            }
        }
    }

    // MARK: - Devices, Family & Referrals

    private var accessAndDevicesSection: some View {
        Section("Доступ и бонусы") {
            Button {
                showDevices = true
            } label: {
                HStack {
                    SettingsLabel(title: "Мои устройства", symbol: "laptopcomputer.and.iphone", color: .drugMint)
                    Spacer()
                    Text(deviceSummary)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)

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
                        ContentBadgePill("Подключён", symbol: "checkmark", tone: .success)
                    } label: {
                        SettingsLabel(title: "Google", symbol: "person.badge.key.fill", color: .drugMint)
                    }
                }
                if !client.telegram.isEmpty {
                    LabeledContent {
                        ContentBadgePill(client.telegram, symbol: "paperplane.fill", tone: .accent)
                    } label: {
                        SettingsLabel(title: "Telegram", symbol: "paperplane.fill", color: .blue)
                    }
                }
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

    // MARK: - Logged Out Hero (Google Sign-In Only, Clean Liquid Glass CTA)

    private var signInSection: some View {
        Section {
            VStack(spacing: 18) {
                Image(systemName: "person.crop.circle.badge.checkmark")
                    .font(.system(size: 56))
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
                        .glassSecondaryButton()
                    }
                } else {
                    Button {
                        client.googleLogin()
                    } label: {
                        Label("Войти через Google", systemImage: "person.badge.key.fill")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .glassPrimaryButton()
                    .disabled(client.busy)
                }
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
                LabeledContent("Импортированные локации", value: String(client.library.servers.count))
            }
        }
    }

    var deviceSummary: String {
        if let n = client.deviceCount, let total = client.deviceLimit {
            return "\(n) из \(total)"
        }
        return String(client.devices.count)
    }

    var deviceSheet: some View {
        DevicesSheetView(client: client, deviceSummary: deviceSummary)
    }
}

// MARK: - Pricing & Promo Code Section (1:1 Android PaymentSection)

private struct PricingPromoSection: View {
    @ObservedObject var client: Client
    @Environment(\.openURL) private var openURL
    @State private var selectedDuration: UInt32 = 30
    @State private var promoCode = ""
    @State private var promoBusy = false
    @State private var payBusy = false
    @State private var quote: PromoQuote?
    @State private var promoError: String?
    @State private var payError: String?

    private var sortedPlans: [(days: UInt32, price: Int)] {
        client.prices.keys.sorted().compactMap { d in
            client.prices[d].map { (d, $0) }
        }
    }

    private var currentPrice: Int? {
        client.prices[selectedDuration] ?? sortedPlans.first?.price
    }

    var body: some View {
        Section {
            if !sortedPlans.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(sortedPlans, id: \.days) { plan in
                            let chosen = selectedDuration == plan.days
                            Button {
                                selectedDuration = plan.days
                                quote = nil
                                promoError = nil
                            } label: {
                                VStack(spacing: 3) {
                                    Text(planTitle(plan.days))
                                        .font(.subheadline.weight(.semibold))
                                    Text("\(plan.price) ₽")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(chosen ? Color.white.opacity(0.9) : Color.secondary)
                                }
                                .foregroundStyle(chosen ? Color.white : Color.primary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(
                                    chosen ? AnyShapeStyle(Color.drugForest.gradient) : AnyShapeStyle(Color(uiColor: .tertiarySystemFill)),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                            .sensoryFeedback(.selection, trigger: selectedDuration)
                        }
                    }
                    .padding(.vertical, 2)
                }

                HStack(spacing: 8) {
                    TextField("Промокод", text: $promoCode)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Button {
                        applyPromo()
                    } label: {
                        if promoBusy {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Применить")
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                    .contentSecondaryButton()
                    .disabled(promoBusy || promoCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let quote, quote.duration == selectedDuration {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            if let original = currentPrice, original > Int(quote.finalPriceRub) {
                                Text("\(original) ₽")
                                    .font(.subheadline.monospacedDigit())
                                    .strikethrough()
                                    .foregroundStyle(.secondary)
                            }
                            Text("Итого: \(quote.finalPriceRub) ₽")
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(Color.drugLeaf)
                        }
                        HStack(spacing: 8) {
                            if quote.discountRub > 0 {
                                ContentBadgePill("−\(quote.discountRub) ₽", tone: .success)
                            }
                            if quote.bonusDays > 0 {
                                ContentBadgePill("+\(quote.bonusDays) дн.", symbol: "gift.fill", tone: .accent)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                } else if let promoError {
                    Text(promoError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            Button {
                startPayment()
            } label: {
                HStack {
                    SettingsLabel(
                        title: payBusy ? "Подготовка оплаты…" : ctaTitle,
                        symbol: "creditcard.fill",
                        color: .drugLeaf
                    )
                    Spacer()
                    if payBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.up.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(payBusy || sortedPlans.isEmpty)

            if let payError {
                Text(payError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            Link(destination: URL(string: "https://idrug.pw/profile")!) {
                HStack {
                    SettingsLabel(
                        title: "Личный кабинет на сайте",
                        symbol: "safari.fill",
                        color: .drugMint
                    )
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Управление тарифом")
        }
        .onAppear {
            if client.prices[selectedDuration] == nil, let first = sortedPlans.first?.days {
                selectedDuration = first
            }
        }
    }

    private var ctaTitle: String {
        if let quote, quote.duration == selectedDuration {
            return "Оплатить \(quote.finalPriceRub) ₽"
        }
        if let price = currentPrice {
            return "Продлить за \(price) ₽"
        }
        return "Оплатить подписку"
    }

    private func startPayment() {
        guard !payBusy else { return }
        let duration = client.prices[selectedDuration] != nil ? selectedDuration : (sortedPlans.first?.days ?? 30)
        let appliedPromo = (quote?.duration == duration ? quote?.code : nil)
            ?? promoCode.trimmingCharacters(in: .whitespacesAndNewlines)
        payBusy = true
        payError = nil
        Task {
            defer { payBusy = false }
            do {
                let url = try await ApiClient.shared.createPayment(
                    duration: duration,
                    promoCode: appliedPromo,
                    token: Vault.token
                )
                openURL(url)
            } catch is CancellationError {
                return
            } catch {
                payError = error.localizedDescription
            }
        }
    }

    private func planTitle(_ days: UInt32) -> String {
        switch days {
        case 30: "1 мес."
        case 90: "3 мес."
        case 180: "6 мес."
        case 365: "1 год"
        default: "\(days) дн."
        }
    }

    private func applyPromo() {
        let code = promoCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        promoBusy = true
        promoError = nil
        Task {
            defer { promoBusy = false }
            do {
                quote = try await ApiClient.shared.validatePromo(duration: selectedDuration, code: code, token: Vault.token)
            } catch {
                quote = nil
                promoError = error.localizedDescription
            }
        }
    }
}

// MARK: - Dedicated Devices Sheet (Eliminates Sheet + ConfirmationDialog Collision)

private struct DevicesSheetView: View {
    @ObservedObject var client: Client
    let deviceSummary: String
    @Environment(\.dismiss) private var dismiss
    @State private var pendingUnlink: (id: String, name: String)?

    var body: some View {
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
            .confirmationDialog(
                "Отвязать «\(pendingUnlink?.name ?? "")»?",
                isPresented: Binding(
                    get: { pendingUnlink != nil },
                    set: { if !$0 { pendingUnlink = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let target = pendingUnlink {
                    Button("Отвязать устройство", role: .destructive) {
                        client.run {
                            guard let jwt = Vault.token else { throw ApiError.loginRequired }
                            try await ApiClient.shared.deleteDevice(id: target.id, token: jwt)
                            try await client.loadDevices(jwt)
                        }
                    }
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Устройство освободит место в лимите вашей подписки.")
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
                pendingUnlink = (id, name)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(client.busy)
            .accessibilityLabel("Отвязать \(name)")
        }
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

private struct ImportedLocations: View {
    @ObservedObject var client: Client
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    @State private var confirming = false

    private var blocked: Bool {
        client.busy || client.vpnBusy || client.loginActive || !client.inactive || client.library.official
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
                            Text(server.title).foregroundStyle(.primary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(selected.contains(server.id) ? .isSelected : [])
                }
            } header: {
                if let host = client.library.source?.host { Text("Обновление с " + host) }
            } footer: {
                if !client.inactive {
                    Text("Для удаления отключите VPN.")
                } else if client.library.source != nil {
                    Text("Отдельные локации могут вернуться при обновлении. Чтобы убрать и ссылку, выберите все локации.")
                }
            }
            Button("Удалить выбранные (\(selected.count))", systemImage: "trash", role: .destructive) {
                confirming = true
            }
            .disabled(selected.isEmpty || blocked)
        }
        .navigationTitle("Импортированные")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !client.library.servers.isEmpty {
                Button(selected.count == client.library.servers.count ? "Снять выбор" : "Выбрать все") {
                    selected = selected.count == client.library.servers.count ? [] : Set(client.library.servers.map(\.id))
                }
            }
        }
        .onChange(of: client.library.servers.map(\.id)) { _, _ in
            selected.removeAll()
            confirming = false
        }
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
            Text(selected.count == client.library.servers.count
                 ? "Все импортированные локации и ссылка будут удалены. Аккаунт сохранится."
                 : "Будут удалены только выбранные локации. Остальные останутся на устройстве.")
        }
    }
}
