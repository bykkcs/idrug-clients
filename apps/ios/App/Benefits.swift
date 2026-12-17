import SwiftUI

struct Benefits: View {
    @ObservedObject var client: Client
    @State private var unavailable = false
    @State private var members = [String]()
    @State private var canInvite = false
    @State private var invitation: URL?
    @State private var referral: URL?
    @State private var referralCount = 0
    func update() {
        guard let token = Vault.token else { return }
        client.run {
            let response = try? await ApiClient.shared.getFamily(token: token)
            guard Vault.token == token else { return }
            unavailable = response == nil
            let family = response ?? [:]
            members = (family["members"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            canInvite = family["can_invite"] as? Bool == true
            let referrals = (try? await ApiClient.shared.getReferrals(token: token)) ?? [:]
            guard Vault.token == token else { return }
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
            Section("Продление подписки") {
                Link(destination: URL(string: "https://idrug.pw/pricing")!) {
                    Label("Выбрать тариф и оплатить", systemImage: "creditcard")
                }
                Text("Срок подписки выбирается на сайте iDrug. Проверьте аккаунт перед оплатой.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                if unavailable {
                    Text("Семейный доступ сейчас недоступен. Повторите обновление позже.")
                } else if members.isEmpty {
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
        .navigationTitle("Тариф и семья")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Обновить", systemImage: "arrow.clockwise") { update() }
            }
        }
        .onAppear {
            update()
        }
    }
}
