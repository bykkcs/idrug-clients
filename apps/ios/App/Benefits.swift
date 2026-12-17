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

    @State private var loading = false
    @State private var loadError: String?
    @State private var familyAvailable = true
    @State private var members = [FamilyMember]()
    @State private var canInvite = false
    @State private var isOwner = false
    @State private var invitation: URL?
    @State private var inviteCopied = false

    @State private var referral: URL?
    @State private var referralCopied = false
    @State private var referralCount = 0
    @State private var paidCount = 0
    @State private var balanceRub: Int?
    @State private var totalEarnedRub: Int?
    @State private var commissionPercent: Int?
    @State private var tierName: String?
    @State private var friends = [InvitedFriend]()

    @State private var confirmLeave = false
    @State private var removingMember: FamilyMember?

    private func update() {
        guard let token = Vault.token else { return }
        loading = true
        loadError = nil
        Task {
            defer { loading = false }
            do {
                let family = try await ApiClient.shared.getFamily(token: token)
                guard Vault.token == token else { return }
                familyAvailable = (family["available"] as? Bool) ?? true
                canInvite = family["can_invite"] as? Bool == true
                isOwner = family["is_owner"] as? Bool == true
                members = (family["members"] as? [[String: Any]] ?? []).compactMap { row in
                    let id = row["id"].map { String(describing: $0) }
                        ?? row["user_id"].map { String(describing: $0) }
                        ?? ""
                    guard !id.isEmpty else { return nil }
                    let name = (row["name"] as? String) ?? (row["username"] as? String) ?? "Участник"
                    let role = (row["role"] as? String) ?? ""
                    let isMe = row["is_me"] as? Bool == true
                    return FamilyMember(id: id, name: name, role: role, isMe: isMe)
                }
            } catch {
                familyAvailable = false
                loadError = "Не удалось загрузить семейный доступ."
            }

            if let referrals = try? await ApiClient.shared.getReferrals(token: token), Vault.token == token {
                referralCount = (referrals["referrals_count"] as? NSNumber)?.intValue ?? 0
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
                        name: (row["name"] as? String) ?? (row["username"] as? String) ?? "Друг #\(idx + 1)",
                        status: (row["status"] as? String) ?? "",
                        earned: (row["earned_rub"] as? NSNumber)?.intValue
                    )
                }
            }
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
            // MARK: - Referrals Dashboard (1:1 Android ReferralsSheet)
            Section {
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
                        Text("\(balanceRub) ₽")
                            .font(.system(.largeTitle, design: .rounded).weight(.bold).monospacedDigit())
                            .foregroundStyle(Color.drugLeaf)
                        if let commissionPercent, commissionPercent > 0 {
                            Text("Ваша комиссия: \(commissionPercent)% с оплат приглашённых друзей.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                LabeledContent("Приглашено друзей", value: "\(referralCount)")
                if paidCount > 0 {
                    LabeledContent("Оплатили подписку", value: "\(paidCount)")
                }
                if let totalEarnedRub, totalEarnedRub > 0 {
                    LabeledContent("Всего заработано", value: "\(totalEarnedRub) ₽")
                }

                if let referral {
                    HStack {
                        Text(referral.absoluteString)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .textSelection(.enabled)
                        Spacer()
                        Button {
                            UIPasteboard.general.string = referral.absoluteString
                            referralCopied = true
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(2))
                                referralCopied = false
                            }
                        } label: {
                            Image(systemName: referralCopied ? "checkmark.circle.fill" : "doc.on.doc")
                                .foregroundStyle(referralCopied ? Color.drugLime : Color.drugLeaf)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Скопировать реферальную ссылку")
                    }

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
                                ContentBadgePill("+\(earned) ₽", tone: .success)
                            }
                        }
                    }
                }
            }

            // MARK: - Family Access (1:1 Android FamilySheet — Wires removeFamily & leaveFamily)
            Section {
                if !familyAvailable {
                    Text(loadError ?? "Семейный доступ сейчас недоступен для текущего тарифа.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if members.isEmpty {
                    Text("Участники семейного доступа пока не добавлены.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(members) { member in
                        HStack {
                            Label(member.name, systemImage: member.isMe ? "person.crop.circle.fill" : "person.fill")
                            Spacer()
                            if member.isMe {
                                ContentBadgePill("Вы", tone: .accent)
                            } else if !member.role.isEmpty {
                                Text(member.role)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            if isOwner && !member.isMe {
                                Button(role: .destructive) {
                                    removingMember = member
                                } label: {
                                    Label("Исключить", systemImage: "person.badge.minus")
                                }
                            }
                        }
                    }
                }

                if canInvite {
                    Button {
                        guard let token = Vault.token else { return }
                        client.run {
                            let data = try await ApiClient.shared.inviteFamily(token: token)
                            invitation = secureLink((data["invite"] as? [String: Any])?["join_url"])
                            if invitation == nil { throw ApiError.invalidResponse }
                        }
                    } label: {
                        Label("Создать семейное приглашение", systemImage: "person.badge.plus")
                    }
                }

                if let invitation {
                    HStack {
                        ShareLink(item: invitation) {
                            Label("Поделиться приглашением", systemImage: "square.and.arrow.up")
                        }
                        Spacer()
                        Button {
                            UIPasteboard.general.string = invitation.absoluteString
                            inviteCopied = true
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(2))
                                inviteCopied = false
                            }
                        } label: {
                            Image(systemName: inviteCopied ? "checkmark.circle.fill" : "doc.on.doc")
                                .foregroundStyle(inviteCopied ? Color.drugLime : Color.drugLeaf)
                        }
                        .buttonStyle(.borderless)
                    }
                }

                if familyAvailable && !isOwner && members.contains(where: \.isMe) {
                    Button(role: .destructive) {
                        confirmLeave = true
                    } label: {
                        Label("Выйти из семейной группы", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                }
            } header: {
                Text("Семейный доступ")
            }
        }
        .listStyle(.insetGrouped)
        .softScrollEdge()
        .navigationTitle("Семья и рефералы")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if loading {
                    ProgressView()
                } else {
                    Button("Обновить", systemImage: "arrow.clockwise") { update() }
                }
            }
        }
        .confirmationDialog(
            "Исключить «\(removingMember?.name ?? "")»?",
            isPresented: Binding(
                get: { removingMember != nil },
                set: { if !$0 { removingMember = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let member = removingMember {
                Button("Исключить из семьи", role: .destructive) {
                    guard let token = Vault.token else { return }
                    client.run {
                        try await ApiClient.shared.removeFamily(id: member.id, token: token)
                        update()
                    }
                }
            }
            Button("Отмена", role: .cancel) {}
        }
        .confirmationDialog(
            "Выйти из семейного доступа?",
            isPresented: $confirmLeave,
            titleVisibility: .visible
        ) {
            Button("Выйти из группы", role: .destructive) {
                guard let token = Vault.token else { return }
                client.run {
                    try await ApiClient.shared.leaveFamily(token: token)
                    update()
                }
            }
            Button("Отмена", role: .cancel) {}
        }
        .onAppear { update() }
    }
}
