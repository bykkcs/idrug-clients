import SwiftUI
import UIKit

struct Benefits: View {
    @ObservedObject var client: Client

    private struct FamilyMember: Identifiable {
        let id: String
        let name: String
        let role: String
        let isMe: Bool
    }

    private struct InvitedFriend: Identifiable {
        let id: String
        let name: String
        let status: String
        let earned: Int?
    }

    @State private var loading = true
    @State private var refreshID = 0
    @State private var referralsUnavailable = false
    @State private var loadError: String?
    @State private var familyAvailable = true
    @State private var members = [FamilyMember]()
    @State private var canInvite = false
    @State private var isOwner = false
    @State private var invitation: URL?

    @State private var referral: URL?
    @State private var referralCount: Int?
    @State private var paidCount = 0
    @State private var balanceRub: Int?
    @State private var totalEarnedRub: Int?
    @State private var commissionPercent: Int?
    @State private var tierName: String?
    @State private var friends = [InvitedFriend]()

    @State private var confirmLeave = false

    private func update() async {
        loading = true
        loadError = nil
        guard let token = Vault.token else {
            loading = false
            referralsUnavailable = true
            familyAvailable = false
            loadError = String(localized: "Войдите в аккаунт повторно.")
            return
        }
        defer { if !Task.isCancelled { loading = false } }
        do {
            let family = try await ApiClient.shared.getFamily(token: token)
            guard !Task.isCancelled, Vault.token == token else { return }
            familyAvailable = (family["available"] as? Bool) ?? true
            canInvite = family["can_invite"] as? Bool == true
            if !canInvite { invitation = nil }
            isOwner = family["is_owner"] as? Bool == true
            members = (family["members"] as? [[String: Any]] ?? []).compactMap { row in
                let id = row["id"].map { String(describing: $0) }
                    ?? row["user_id"].map { String(describing: $0) }
                    ?? ""
                guard !id.isEmpty else { return nil }
                let name = (row["name"] as? String) ?? (row["username"] as? String) ?? String(localized: "Участник")
                let role = (row["role"] as? String) ?? ""
                let isMe = row["is_me"] as? Bool == true
                return FamilyMember(id: id, name: name, role: role, isMe: isMe)
            }
        } catch {
            guard !Task.isCancelled, Vault.token == token else { return }
            familyAvailable = false
            canInvite = false
            loadError = String(localized: "Не удалось загрузить семейный доступ.")
        }

        if let referrals = try? await ApiClient.shared.getReferrals(token: token), Vault.token == token {
            guard !Task.isCancelled else { return }
            referralsUnavailable = false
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
            referral = secureLink(referrals["url"])
            let rawFriends = (referrals["referrals"] as? [[String: Any]])
                ?? (referrals["friends"] as? [[String: Any]])
                ?? []
            friends = rawFriends.enumerated().map { idx, row in
                InvitedFriend(
                    id: row["id"].map { String(describing: $0) } ?? "\(idx)",
                    name: (row["name"] as? String) ?? (row["username"] as? String) ?? String(localized: "Друг #\((idx + 1).formatted())"),
                    status: (row["status"] as? String) ?? "",
                    earned: (row["earned_rub"] as? NSNumber)?.intValue
                )
            }
        } else if !Task.isCancelled, Vault.token == token {
            referralsUnavailable = true
        }
    }

    private func secureLink(_ value: Any?) -> URL? {
        guard let text = value as? String,
              let url = URL(string: text),
              url.scheme == "https",
              url.host != nil else { return nil }
        return url
    }

    var body: some View {
        List {
            Section {
                if referralsUnavailable {
                    Label("Не удалось обновить данные о приглашениях.", systemImage: "exclamationmark.triangle")
                    Button("Повторить") { refreshID += 1 }
                        .disabled(loading)
                }
                if let balanceRub {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Реферальный баланс")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if let tierName, !tierName.isEmpty {
                                ContentBadgePill(tierName, symbol: "star.fill", tone: .accent)
                            }
                        }
                        Text("\(balanceRub.formatted()) ₽")
                            .font(.system(.largeTitle, design: .rounded).weight(.bold).monospacedDigit())
                            .foregroundStyle(Color.drugLeaf)
                        if let commissionPercent, commissionPercent > 0 {
                            let rate = (Double(commissionPercent) / 100).formatted(.percent)
                            Text("Ваша комиссия — \(rate) от платежей приглашённых друзей.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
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

                if let referral {
                    CopyLinkButton(url: referral, title: "Скопировать реферальную ссылку")
                    ShareLink(item: referral) {
                        Label("Поделиться приглашением", systemImage: "gift.fill")
                    }
                }
            } header: {
                Text("Реферальная программа")
            }

            if !friends.isEmpty {
                Section("Приглашённые друзья") {
                    ForEach(friends) { friend in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(friend.name).font(.body)
                                if !friend.status.isEmpty {
                                    Text(friend.status).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if let earned = friend.earned, earned > 0 {
                                ContentBadgePill("+\(earned.formatted()) ₽", tone: .success)
                            }
                        }
                    }
                }
            }

            Section("Семейный доступ") {
                if let loadError {
                    Label(loadError, systemImage: "exclamationmark.triangle")
                    Button("Повторить") { refreshID += 1 }
                        .disabled(loading)
                } else if !familyAvailable {
                    Text("Семейный доступ сейчас недоступен для текущего тарифа.")
                        .foregroundStyle(.secondary)
                } else if loading && members.isEmpty {
                    ProgressView("Получаем список участников…")
                } else if members.isEmpty {
                    Text("Участники семейного доступа пока не добавлены.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(members) { member in
                        MemberRow(member: member, canRemove: isOwner && !member.isMe) {
                            remove(member)
                        }
                        .disabled(loading || client.busy)
                    }
                }

                if familyAvailable && canInvite {
                    Button("Создать семейное приглашение", systemImage: "person.badge.plus") {
                        invite()
                    }
                    .disabled(client.busy || loading)
                    if let invitation {
                        ShareLink(item: invitation) {
                            Label("Поделиться приглашением", systemImage: "square.and.arrow.up")
                        }
                        CopyLinkButton(url: invitation, title: "Скопировать приглашение")
                    }
                }

                if familyAvailable && !isOwner && members.contains(where: \.isMe) {
                    Button(role: .destructive) {
                        confirmLeave = true
                    } label: {
                        Label("Выйти из семейной группы", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    .disabled(client.busy || loading)
                    .confirmationDialog("Выйти из семейного доступа?", isPresented: $confirmLeave, titleVisibility: .visible) {
                        Button("Выйти из группы", role: .destructive) { leave() }
                        Button("Отмена", role: .cancel) {}
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Семья и рефералы")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if loading || client.busy {
                    ProgressView().accessibilityLabel("Обновление")
                } else {
                    Button("Обновить", systemImage: "arrow.clockwise") { refreshID += 1 }
                }
            }
        }
        .task(id: refreshID) { await update() }
    }

    private func invite() {
        guard let token = Vault.token, canInvite else { return }
        client.run {
            let data = try await ApiClient.shared.inviteFamily(token: token)
            guard Vault.token == token else { throw ApiError.stale }
            invitation = secureLink((data["invite"] as? [String: Any])?["join_url"])
            if invitation == nil { throw ApiError.invalidResponse }
        }
    }

    private func remove(_ member: FamilyMember) {
        guard isOwner, !member.isMe, let token = Vault.token else { return }
        client.run {
            try await ApiClient.shared.removeFamily(id: member.id, token: token)
            refreshID += 1
        }
    }

    private func leave() {
        guard !isOwner, let token = Vault.token else { return }
        client.run {
            try await ApiClient.shared.leaveFamily(token: token)
            refreshID += 1
        }
    }

    private struct MemberRow: View {
        let member: FamilyMember
        let canRemove: Bool
        let remove: () -> Void
        @State private var confirming = false

        var body: some View {
            LabeledContent {
                if member.isMe {
                    Text("Вы")
                } else if !member.role.isEmpty {
                    Text(member.role)
                }
            } label: {
                Label(member.name, systemImage: member.isMe ? "person.crop.circle.fill" : "person.fill")
            }
            .privacySensitive()
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if canRemove {
                    Button("Исключить", systemImage: "person.badge.minus", role: .destructive) {
                        confirming = true
                    }
                }
            }
            .confirmationDialog("Исключить «\(member.name)»?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Исключить из семьи", role: .destructive, action: remove)
                Button("Отмена", role: .cancel) {}
            }
        }
    }
}

private struct CopyLinkButton: View {
    let url: URL
    let title: LocalizedStringKey
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = url.absoluteString
            copied = true
        } label: {
            if copied {
                Label("Скопировано", systemImage: "checkmark.circle.fill")
            } else {
                Label(title, systemImage: "doc.on.doc")
            }
        }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
        }
    }
}
