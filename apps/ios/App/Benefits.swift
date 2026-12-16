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
            let family = try await ApiClient.shared.getFamily(token:token)
            members = (family["members"] as? [[String:Any]] ?? []).compactMap { $0["name"] as? String }
            canInvite = family["can_invite"] as? Bool == true
            let referrals = try await ApiClient.shared.getReferrals(token:token)
            referralCount = referrals["referrals_count"] as? Int ?? 0
            referral = secureLink(referrals["url"])
        }
    }
    func secureLink(_ value: Any?) -> URL? {
        guard let text = value as? String, let url = URL(string:text), url.scheme == "https", url.host != nil else { return nil }
        return url
    }
    var body: some View {
        Form {
            Section("Семья") {
                ForEach(members.indices,id:\.self) { i in Text(members[i]) }
                if canInvite {
                    Button("Создать приглашение") {
                        guard let token = Vault.token else { return }
                        client.run {
                            let data = try await ApiClient.shared.inviteFamily(token:token)
                            invitation = secureLink((data["invite"] as? [String:Any])?["join_url"])
                            if invitation == nil { throw ApiError.invalidResponse }
                        }
                    }
                }
                if let invitation { ShareLink("Поделиться приглашением",item:invitation) }
            }
            if let referral {
                Section("Реферальная программа") {
                    LabeledContent("Приглашено",value:String(referralCount))
                    ShareLink("Поделиться ссылкой",item:referral)
                }
            }
            if !client.prices.isEmpty {
                Section("Продление") {
                    Picker("Срок",selection:$duration) {
                        Text("Выберите срок").tag(UInt32(0))
                        ForEach(client.prices.keys.sorted(),id:\.self) { days in
                            Text("\(days) дн. · \(client.prices[days] ?? 0) ₽").tag(days)
                        }
                    }
                    TextField("Промокод",text:$promo).autocorrectionDisabled()
                    if !promo.isEmpty {
                        Button("Проверить код") {
                            client.run { quote = try await ApiClient.shared.validatePromo(duration:duration,code:promo,token:Vault.token) }
                        }.disabled(duration == 0)
                    }
                    if let quote { LabeledContent("С учётом скидки",value:"\(quote.finalPriceRub) ₽") }
                    if let payment {
                        Link("Открыть страницу оплаты",destination:payment)
                        Text(payment.host ?? "").font(.caption)
                    } else {
                        Button("Получить ссылку на оплату") {
                            client.run { payment = try await ApiClient.shared.createPayment(duration:duration,promoCode:promo,token:Vault.token) }
                        }.disabled(duration == 0 || (!promo.isEmpty && quote == nil))
                    }
                }
            }
        }
        .onChange(of:duration) { quote = nil; payment = nil }
        .onChange(of:promo) { quote = nil; payment = nil }
        .navigationTitle("Подписка")
        .toolbar { Button("Обновить") { update() } }
        .disabled(client.busy)
        .onAppear { duration = initialDuration; update() }
    }
}
