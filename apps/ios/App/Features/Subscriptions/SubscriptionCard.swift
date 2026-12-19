import SwiftUI

extension StoredSubscription {
    var cardTitle: String {
        if official { return String(localized: "Подписка iDrug") }
        for value in [name, providerTitle] {
            if let value, !value.isEmpty, !value.contains("://") { return value }
        }
        if let host = source?.host, !host.isEmpty { return host }
        return String(localized: "Внешняя подписка")
    }
}

/// Snapshot taken by the already observed VPN screen. Cards and menu actions
/// do not subscribe to every change in Client or retain a routing archive.
struct SubscriptionDisplay: Identifiable {
    let id: UUID
    let generation: UUID?
    let cardTitle: String
    let isCustom: Bool
    let usage: Usage?
    let subscriptionNotice: String?
    let accountExpiry: String?
    let refreshing: Bool
    let blocked: Bool
    let removalBlocked: Bool

    @MainActor init(_ item: StoredSubscription, client: Client) {
        id = item.id
        generation = client.library.generation
        cardTitle = item.cardTitle
        isCustom = item.isCustom
        usage = item.usage
        subscriptionNotice = item.subscriptionNotice
        accountExpiry = item.official && !client.profile.expiry.isEmpty ? client.profile.expiry : nil
        refreshing = client.refreshingID == item.id
        blocked = client.locationChangesBlocked || (item.official ? !client.signedIn : item.source == nil)
        removalBlocked = client.locationRemovalBlocked
    }

    func identifier(_ action: String) -> String { "\(action).\(id.uuidString)" }
}

/// The provider's message stays in the encrypted library. Never display the
/// subscription URL or interpret arbitrary header text as links or Markdown.
struct SubscriptionCard: View {
    let client: Client
    let subscription: SubscriptionDisplay
    @Binding var importSource: SubscriptionImportSource?
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var subscriptionExpanded = false

    private func usageText(_ used: Int64, total: Int64?) -> String {
        let transferred = Usage.displayBytes(used)
        if let total {
            return String(localized: "\(transferred) из \(Usage.displayBytes(total))")
        }
        return String(localized: "\(transferred) · без лимита")
    }

    private var expirationText: String? {
        if let date = subscription.usage?.until {
            return date.formatted(.dateTime.day().month(.abbreviated).year())
        }
        if let expiry = subscription.accountExpiry { return subscriptionDate(expiry) }
        return nil
    }

    var body: some View {
        Section {
            if subscription.isCustom { customHeader }
            if let notice = subscription.subscriptionNotice, !notice.isEmpty {
                DisclosureGroup(isExpanded: $subscriptionExpanded) {
                    Text(verbatim: notice)
                        .font(.callout)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .privacySensitive()
                        .accessibilityIdentifier(subscription.identifier("subscription.notice"))
                } label: {
                    subscriptionSummary
                }
                .accessibilityIdentifier(subscription.identifier("subscription.details"))
            } else if !subscription.isCustom || hasMetrics {
                subscriptionSummary
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(subscription.identifier("subscription.details"))
            }
        }
        .onChange(of: subscription.id) { _ in subscriptionExpanded = false }
    }

    private var hasMetrics: Bool {
        subscription.usage?.used != nil || subscription.usage?.total != nil ||
            subscription.usage?.until != nil || subscription.accountExpiry != nil
    }

    private var customHeader: some View {
        let layout = typeSize < .xxLarge
            ? AnyLayout(HStackLayout(spacing: 8))
            : AnyLayout(VStackLayout(alignment: .trailing, spacing: 0))
        return layout {
            Text(verbatim: subscription.cardTitle)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .privacySensitive()
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 4) {
                SubscriptionRefreshButton(client: client, subscription: subscription)
                SubscriptionMenu(client: client, subscription: subscription, importSource: $importSource)
            }
            .fixedSize()
            .disabled(importSource != nil)
        }
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 8))
    }

    private var subscriptionSummary: some View {
        let usage = subscription.usage
        let expires = expirationText
        return VStack(alignment: .leading, spacing: 6) {
            if !subscription.isCustom {
                Text(verbatim: subscription.cardTitle)
                    .font(.body.weight(.medium))
            }
            if hasMetrics {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        subscriptionMetrics(usage: usage, expires: expires)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) {
                        subscriptionMetrics(usage: usage, expires: expires)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            } else if subscription.isCustom {
                Text("Сообщение провайдера")
                    .font(.subheadline)
            }
            if let used = usage?.used, let total = usage?.total, total > 0 {
                ProgressView(value: Double(min(used, total)), total: Double(total))
                    .tint(Color.drugLeaf)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private func subscriptionMetrics(usage: Usage?, expires: String?) -> some View {
        if let used = usage?.used {
            Text(usageText(used, total: usage?.total))
        } else if let total = usage?.total {
            Text("Лимит \(Usage.displayBytes(total))")
        }
        if let expires {
            Text("До \(expires)")
        }
    }
}

struct SubscriptionRefreshButton: View {
    let client: Client
    let subscription: SubscriptionDisplay

    var body: some View {
        let refreshing = subscription.refreshing
        Button {
            guard !client.locationChangesBlocked else { return }
            client.run { try await client.reload(id: subscription.id) }
        } label: {
            Group {
                if refreshing {
                    ProgressView()
                } else {
                    Image(systemName: "arrow.clockwise").font(.title3)
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .tint(.drugLeaf)
        .disabled(refreshing || subscription.blocked)
        .accessibilityLabel(refreshing ? Text("Обновление…") : Text("Обновить подписку"))
        .accessibilityValue(Text(verbatim: subscription.cardTitle))
        .accessibilityIdentifier(subscription.identifier("subscription.refresh"))
    }
}

func subscriptionDate(_ raw: String) -> String {
    let prefix = String(raw.prefix(10))
    let format = Date.ISO8601FormatStyle().year().month().day()
    guard let date = try? format.parse(prefix) else { return prefix }
    var display = Date.FormatStyle.dateTime.day().month(.abbreviated).year()
    display.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
    return date.formatted(display)
}

extension Root {
    func formatISODate(_ raw: String) -> String { subscriptionDate(raw) }
}
