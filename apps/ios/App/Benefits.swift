import SwiftUI

struct Benefits: View {
    @ObservedObject var client: Client
    var initialDuration: UInt32 = 0
    @State private var members = [String]()
    @State private var canInvite = false
    @State private var invitation: URL?
    @State private var referral: URL?
    @State private var referralCount = 0
    @State private var promo = ""
    @State private var duration: UInt32 = 0
    @State private var quote: PromoQuote?
    @State private var payment: URL?

    func update() {
        guard let token = Vault.token else { return }
        client.run {
            let family = try await ApiClient.shared.getFamily(token: token)
            members = (family["members"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            canInvite = family["can_invite"] as? Bool == true
            let referrals = try await ApiClient.shared.getReferrals(token: token)
            referralCount = referrals["referrals_count"] as? Int ?? 0
            referral = secureLink(referrals["url"])
        }
    }

    func secureLink(_ value: Any?) -> URL? {
        guard let text = value as? String,
              let url = URL(string: text),
              url.scheme == "https",
              url.host != nil else { return nil }
        return url
    }

    var body: some View {
        Form {
            if !client.prices.isEmpty {
                Section {
                    Picker("Период", selection: $duration) {
                        Text("Выберите период").tag(UInt32(0))
                        ForEach(client.prices.keys.sorted(), id: \.self) { days in
                            let label = days % 30 == 0 ? "\(days / 30) мес." : "\(days) дн."
                            Text("\(label) · \(client.prices[days] ?? 0) ₽").tag(days)
                        }
                    }

                    HStack {
                        TextField("Промокод", text: $promo)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.characters)
                        if !promo.isEmpty {
                            Button("Применить") {
                                client.run {
                                    quote = try await ApiClient.shared.validatePromo(
                                        duration: duration,
                                        code: promo,
                                        token: Vault.token
                                    )
                                }
                            }
                            .disabled(duration == 0)
                        }
                    }

                    if let quote {
                        LabeledContent("К оплате со скидкой", value: "\(quote.finalPriceRub) ₽")
                        if quote.bonusDays > 0 {
                            LabeledContent("Бонусные дни", value: "+\(quote.bonusDays) дн.")
                        }
                    }

                    if let payment {
                        Link(destination: payment) {
                            Label("Перейти к оплате в браузере", systemImage: "safari")
                                .fontWeight(.semibold)
                        }
                        Text(payment.host ?? "")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button {
                            client.run {
                                payment = try await ApiClient.shared.createPayment(
                                    duration: duration,
                                    promoCode: promo,
                                    token: Vault.token
                                )
                            }
                        } label: {
                            Label("Сформировать ссылку на оплату", systemImage: "creditcard")
                        }
                        .disabled(duration == 0 || (!promo.isEmpty && quote == nil))
                    }
                } header: {
                    Text("Продление подписки")
                }
            }

            Section {
                if members.isEmpty {
                    Text("Участники семейного доступа пока не добавлены.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(members.indices, id: \.self) { i in
                        Label(members[i], systemImage: "person.fill")
                    }
                }
                if canInvite {
                    Button("Создать семейное приглашение", systemImage: "person.badge.plus") {
                        guard let token = Vault.token else { return }
                        client.run {
                            let data = try await ApiClient.shared.inviteFamily(token: token)
                            invitation = secureLink((data["invite"] as? [String: Any])?["join_url"])
                            if invitation == nil { throw ApiError.invalidResponse }
                        }
                    }
                }
                if let invitation {
                    ShareLink(item: invitation) {
                        Label("Поделиться приглашением", systemImage: "square.and.arrow.up")
                    }
                }
            } header: {
                Text("Семейный доступ")
            }

            if let referral {
                Section("Реферальная программа") {
                    LabeledContent("Приглашено друзей", value: String(referralCount))
                    ShareLink(item: referral) {
                        Label("Поделиться реферальной ссылкой", systemImage: "gift")
                    }
                }
            }
        }
        .onChange(of: duration) { quote = nil; payment = nil }
        .onChange(of: promo) { quote = nil; payment = nil }
        .navigationTitle("Тариф и семья")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Обновить", systemImage: "arrow.clockwise") { update() }
            }
        }
        .disabled(client.busy)
        .onAppear {
            if duration == 0 { duration = initialDuration }
            update()
        }
    }
}
