import SwiftUI

struct PlanScreen: View {
    @ObservedObject var client: Client
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    private enum PaymentStage {
        case idle, requesting, opening, awaitingReturn
    }

    @State private var paymentStage = PaymentStage.idle
    @State private var leftForPayment = false
    @State private var request: Task<Void, Never>?
    @State private var selectedDuration: UInt32 = 30
    @FocusState private var promoFocused: Bool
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
    private var canPay: Bool { !blocked && client.profile.prices[selectedDuration] != nil && (promo.isEmpty || currentQuote != nil) }
    private var readyToRefresh: Bool { phase == .active && !client.busy && !client.loginActive }
    private var returnedFromPayment: Bool { leftForPayment && paymentStage == .awaitingReturn && readyToRefresh }

    var body: some View {
        let durations = client.profile.prices.keys.sorted()
        // The server might omit the default 30-day offer.
        let selection = Binding<UInt32>(
            get: { client.profile.prices[selectedDuration] != nil ? selectedDuration : durations.first ?? selectedDuration },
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
                Section("Тариф") {
                    Picker("Тариф", selection: selection) {
                        ForEach(durations, id: \.self) { days in
                            if let price = client.profile.prices[days] {
                                Text(verbatim: "\(planTitle(days)) · \(price.formatted()) ₽")
                                    .fixedSize(horizontal: false, vertical: true)
                                    .tag(days)
                            }
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    .disabled(blocked)
                    .adaptiveSelectionHaptic(trigger: selectedDuration)
                }
                Section {
                    TextField("Промокод", text: $promoCode)
                        .focused($promoFocused)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .privacySensitive()
                        .disabled(blocked)
                        .submitLabel(.done)
                        .onSubmit {
                            promoFocused = false
                            applyPromo()
                        }
                    if !promo.isEmpty {
                        if promoBusy {
                            ProgressView("Проверяем промокод…")
                        } else if let quote = currentQuote {
                            LabeledContent("Итого", value: "\(quote.finalPriceRub.formatted()) ₽")
                                .labeledContentStyle(AdaptiveValueStyle())
                                .font(.headline.monospacedDigit())
                            if quote.discountRub > 0 {
                                LabeledContent("Скидка", value: "\(quote.discountRub.formatted()) ₽")
                                    .labeledContentStyle(AdaptiveValueStyle())
                            }
                            if quote.bonusDays > 0 {
                                LabeledContent("Бонусные дни", value: quote.bonusDays.formatted())
                                    .labeledContentStyle(AdaptiveValueStyle())
                            }
                        } else {
                            Button("Применить промокод") {
                                promoFocused = false
                                applyPromo()
                            }
                            .disabled(blocked)
                            if let promoError { failure(promoError) }
                        }
                    }
                }
                Section {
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
        .onChange(of: client.profile.prices) { _ in
            selectAvailablePlan()
            resetQuote()
        }
        .onChange(of: selectedDuration) { _ in resetQuote() }
        .onChange(of: promoCode) { _ in resetQuote() }
        .onChange(of: phase) { next in
            if next != .active, paymentStage == .opening || paymentStage == .awaitingReturn {
                leftForPayment = true
            }
        }
        .onChange(of: returnedFromPayment) { returned in
            if returned { refreshAfterPayment() }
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
            .fixedSize(horizontal: false, vertical: true)
            .disabled(!readyToRefresh)
        case .idle:
            Button(action: startPayment) {
                Label(ctaTitle, systemImage: "creditcard.fill")
                    .labelStyle(.titleAndIcon)
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(.white)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
            }
            .contentPrimaryButton()
            .disabled(!canPay)
        }
    }

    private func refreshAfterPayment() {
        guard readyToRefresh, paymentStage == .awaitingReturn else { return }
        // Finishing an unrelated background refresh is not a browser return.
        // On a failed check keep the retry button instead of creating another payment.
        leftForPayment = false
        client.run {
            guard let token = Vault.token else { throw ApiError.loginRequired }
            try await client.refresh(token, afterPayment: true)
            paymentStage = .idle
        }
    }

    private func failure(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.footnote)
            .foregroundStyle(.red)
    }

    private func selectAvailablePlan() {
        if client.profile.prices[selectedDuration] == nil, let first = client.profile.prices.keys.min() {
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
        if let price = client.profile.prices[selectedDuration] {
            return String(localized: "Оплатить \(price.formatted()) ₽")
        }
        return String(localized: "Оплатить подписку")
    }

    private func startPayment() {
        guard canPay, let price = client.profile.prices[selectedDuration] else { return }
        let duration = selectedDuration
        let appliedPromo = currentQuote?.code ?? ""
        guard client.signedIn, let owner = Vault.token, !owner.isEmpty else {
            payError = String(localized: "Войдите в аккаунт повторно.")
            return
        }
        promoFocused = false
        paymentStage = .requesting
        leftForPayment = false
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
                guard client.profile.prices[duration] == price, duration == selectedDuration,
                      appliedPromo == (currentQuote?.code ?? "") else { throw ApiError.stale }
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
        guard !blocked, !promo.isEmpty, let price = client.profile.prices[selectedDuration] else { return }
        let code = promo
        let duration = selectedDuration
        guard client.signedIn, let owner = Vault.token, !owner.isEmpty else {
            promoError = String(localized: "Войдите в аккаунт повторно.")
            return
        }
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
                guard owner == Vault.token, selectedDuration == duration, code == promo,
                      client.profile.prices[duration] == price else { return }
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
