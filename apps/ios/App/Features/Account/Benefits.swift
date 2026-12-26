import SwiftUI
import UIKit

struct ReferralProgram: View {
    private struct InvitedFriend: Identifiable {
        let id: String
        let name: String
        let status: String
        let earned: Int?
    }

    @State private var loading = true
    @State private var refreshID = 0
    @State private var loadError: LocalizedStringKey?
    @State private var referral: URL?
    @State private var referralCount: Int?
    @State private var paidCount = 0
    @State private var balanceRub: Int?
    @State private var totalEarnedRub: Int?
    @State private var commissionPercent: Int?
    @State private var tierName: String?
    @State private var friends = [InvitedFriend]()

    private func update() async {
        loading = true
        loadError = nil
        defer { if !Task.isCancelled { loading = false } }
        guard let token = Vault.token else {
            loadError = "Войдите в аккаунт повторно."
            return
        }
        do {
            let referrals = try await ApiClient.shared.getReferrals(token: token)
            guard !Task.isCancelled, Vault.token == token else { return }
            guard !referrals.isEmpty else { throw ApiError.invalidResponse }
            referralCount = (referrals["referrals_count"] as? NSNumber)?.intValue
            paidCount = (referrals["paid_referrals_count"] as? NSNumber)?.intValue
                ?? (referrals["paid_count"] as? NSNumber)?.intValue ?? 0
            balanceRub = (referrals["balance_rub"] as? NSNumber)?.intValue
                ?? (referrals["balance"] as? NSNumber)?.intValue
            totalEarnedRub = (referrals["total_earned_rub"] as? NSNumber)?.intValue
                ?? (referrals["earned_rub"] as? NSNumber)?.intValue
            commissionPercent = (referrals["commission_percent"] as? NSNumber)?.intValue
                ?? (referrals["percent"] as? NSNumber)?.intValue
            tierName = (referrals["tier_name"] as? String) ?? (referrals["tier"] as? String)
            referral = (referrals["url"] as? String).flatMap(AccountResponse.webURL)
            let rawFriends = (referrals["referrals"] as? [[String: Any]])
                ?? (referrals["friends"] as? [[String: Any]])
                ?? []
            // A missing ID must not collide with a real numeric ID in the same list.
            var occurrences: [String: Int] = [:]
            friends = rawFriends.enumerated().map { idx, row in
                let key = (row["id"] as? String) ?? (row["id"] as? NSNumber)?.stringValue ?? ""
                let occurrence = occurrences[key, default: 0]
                occurrences[key] = occurrence + 1
                return InvitedFriend(
                    id: "\(occurrence):\(key)",
                    name: (row["name"] as? String) ?? (row["username"] as? String) ?? String(localized: "Друг #\((idx + 1).formatted())"),
                    status: (row["status"] as? String) ?? "",
                    earned: (row["earned_rub"] as? NSNumber)?.intValue
                )
            }
        } catch {
            guard !Task.isCancelled, Vault.token == token else { return }
            loadError = "Не удалось обновить данные о приглашениях."
        }
    }

    private var balanceTitle: some View {
        Text("Реферальный баланс")
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    var body: some View {
        List {
            Section {
                if let loadError {
                    Label(loadError, systemImage: "exclamationmark.triangle")
                }
                if let balanceRub {
                    VStack(alignment: .leading, spacing: 8) {
                        if let tierName, !tierName.isEmpty {
                            LabeledContent {
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Image(systemName: "star.fill").accessibilityHidden(true)
                                    Text(verbatim: tierName)
                                }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.drugMint)
                            } label: {
                                balanceTitle
                            }
                        } else {
                            balanceTitle
                        }
                        Text("\(balanceRub.formatted()) ₽")
                            .font(.system(.largeTitle, design: .rounded).weight(.bold).monospacedDigit())
                            .foregroundStyle(Color.drugLeaf)
                            .fixedSize(horizontal: false, vertical: true)
                            .privacySensitive()
                        if let commissionPercent, commissionPercent > 0 {
                            let rate = (Double(commissionPercent) / 100).formatted(.percent)
                            Text("Ваша комиссия — \(rate) от платежей приглашённых друзей.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                }

                if let referralCount {
                    LabeledContent("Приглашено друзей", value: referralCount.formatted())
                } else if loading {
                    ProgressView("Получаем данные…")
                }
                if paidCount > 0 {
                    LabeledContent("Оплатили подписку", value: paidCount.formatted())
                }
                if let totalEarnedRub, totalEarnedRub > 0 {
                    LabeledContent("Всего заработано", value: "\(totalEarnedRub.formatted()) ₽")
                }
            }

            if let referral {
                Section {
                    CopyLinkButton(url: referral)
                    ShareLink(item: referral) {
                        Label("Поделиться приглашением", systemImage: "gift.fill")
                    }
                }
            }

            if !friends.isEmpty {
                Section("Приглашённые друзья") {
                    ForEach(friends) { friend in
                        LabeledContent {
                            if let earned = friend.earned, earned > 0 {
                                Text(verbatim: "+\(earned.formatted()) ₽")
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(Color.drugLeaf)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(friend.name)
                                if !friend.status.isEmpty {
                                    Text(friend.status).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .privacySensitive()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .labeledContentStyle(AdaptiveValueStyle())
        .navigationTitle("Реферальная программа")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if loading {
                    ProgressView().accessibilityLabel("Обновление")
                } else {
                    Button { refreshID += 1 } label: {
                        Label(loadError != nil ? "Повторить" : "Обновить", systemImage: "arrow.clockwise")
                    }
                }
            }
        }
        .task(id: refreshID) { await update() }
    }
}

private struct CopyLinkButton: View {
    let url: URL
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = url.absoluteString
            copied = true
        } label: {
            if copied {
                Label("Скопировано", systemImage: "checkmark.circle.fill")
            } else {
                Label("Скопировать реферальную ссылку", systemImage: "doc.on.doc")
            }
        }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
        }
        .onChange(of: url) { _ in copied = false }
    }
}
