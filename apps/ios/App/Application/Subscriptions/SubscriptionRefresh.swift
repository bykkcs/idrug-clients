import UIKit

extension Client {
    func saveRefreshDate(for id: UUID) {
        subscriptions.refreshDates[id.uuidString] = Date()
        UserDefaults.standard.set(subscriptions.refreshDates, forKey: "subscriptionRefreshDates")
    }

    func subscriptionRefreshDue(_ item: StoredSubscription) -> Bool {
        let prefs = UserDefaults.standard
        return SubscriptionRefreshPolicy.isDue(
            now: Date(), lastRefresh: subscriptions.refreshDates[item.id.uuidString],
            lastAttempt: subscriptions.lastAutoRefreshAttempt[item.id] ?? .distantPast, hours: prefs.object(forKey: "hours") as? Int ?? 6,
            enabled: prefs.object(forKey: "autoUpdate") as? Bool ?? true,
            deferForPower: ProcessInfo.processInfo.isLowPowerModeEnabled && (prefs.object(forKey: "deferLow") as? Bool ?? true)
        )
    }

    func nextSubscriptionCheck(hours: Int) -> Duration {
        let now = Date()
        let next = library.subscriptions.compactMap { item -> TimeInterval? in
            guard item.source != nil, !item.official || signedIn else { return nil }
            return SubscriptionRefreshPolicy.checkDelay(
                now: now, lastRefresh: subscriptions.refreshDates[item.id.uuidString],
                lastAttempt: subscriptions.lastAutoRefreshAttempt[item.id] ?? .distantPast, hours: hours
            )
        }.min()
        return .seconds(next ?? 86400)
    }

    func autoRefresh() async {
        guard !locationChangesBlocked else { return }
        let due = library.subscriptions.filter { $0.source != nil && (!$0.official || signedIn) && subscriptionRefreshDue($0) }.map(\.id)
        guard !due.isEmpty else { return }
        busy = true
        defer { busy = false }
        for id in due {
            guard canImportProfiles, !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
            subscriptions.lastAutoRefreshAttempt[id] = Date()
            do { try await self.reload(id: id) }
            catch is CancellationError { return }
            catch ApiError.stale { return }
            catch { self.record("Автообновление: \(self.userMessage(error))") }
        }
    }

    func reload(id: UUID) async throws {
        guard let item = library.subscriptions.first(where: { $0.id == id }) else { throw SubscriptionEditError.stale }
        guard !item.official || signedIn else { throw ApiError.expired }
        if let url = item.source {
            try await install(SubscriptionInput(url.absoluteString), official: item.official,
                              partnerHWID: item.partnerHWID == true, replacing: item.id,
                              generation: library.generation)
        } else if item.official, let jwt = Vault.token {
            try await refresh(jwt, restore: true)
        }
    }
}
