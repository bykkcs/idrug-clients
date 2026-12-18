import SwiftUI

/// The provider's message stays in the encrypted library. Never display the
/// subscription URL or interpret arbitrary header text as links or Markdown.
struct SubscriptionCard: View {
    @ObservedObject var client: Client
    @State private var subscriptionExpanded = false

    private func usageText(_ used: Int64, total: Int64?) -> String {
        let transferred = Usage.displayBytes(used)
        if let total {
            return String(localized: "\(transferred) из \(Usage.displayBytes(total))")
        }
        return String(localized: "\(transferred) · без лимита")
    }

    private var expirationText: String? {
        if let date = client.library.usage?.until {
            return date.formatted(.dateTime.day().month(.abbreviated).year())
        }
        if client.library.official, !client.expiry.isEmpty { return subscriptionDate(client.expiry) }
        return nil
    }

    var body: some View {
        Section {
            DisclosureGroup(isExpanded: $subscriptionExpanded) {
                if let notice = client.library.subscriptionNotice {
                    Text(verbatim: notice)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .privacySensitive()
                        .accessibilityIdentifier("subscription.notice")
                }
                if client.library.source != nil { SubscriptionRefreshButton(client: client) }
                RemoveLibraryButton(client: client)
            } label: {
                subscriptionSummary
            }
            .accessibilityIdentifier("subscription.details")
            .onChange(of: client.library.source) { _ in subscriptionExpanded = false }
        } footer: {
            if subscriptionExpanded && !client.inactive {
                Text("Для изменения подписки отключите VPN.")
            }
        }
    }

    private var subscriptionSummary: some View {
        let usage = client.library.usage
        let expires = expirationText
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(client.library.usesIDrugRules ? String(localized: "Подписка iDrug") : String(localized: "Внешняя подписка"))
                    .font(.body.weight(.medium))
                if client.busy && !subscriptionExpanded { ProgressView() }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    subscriptionMetrics(usage: usage, expires: expires)
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 3) {
                    subscriptionMetrics(usage: usage, expires: expires)
                }
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(.secondary)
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
        } else {
            Text("Данные о трафике появятся после обновления")
        }
        if let expires {
            Text("До \(expires)")
        }
    }
}

private struct SubscriptionRefreshButton: View {
    @ObservedObject var client: Client

    var body: some View {
        Button {
            client.run { try await client.reload() }
        } label: {
            if client.busy {
                ProgressView("Обновление…")
            } else {
                Label("Обновить", systemImage: "arrow.clockwise")
            }
        }
        .disabled(client.locationChangesBlocked || client.library.source == nil)
        .accessibilityIdentifier("subscription.refresh")
    }
}

private func subscriptionDate(_ raw: String) -> String {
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
