import Foundation
@preconcurrency import NetworkExtension

extension Client {
    @discardableResult
    func refreshAccount() async -> Bool {
        guard !busy, !loginActive, let jwt = Vault.token else { return false }
        if !signedIn { applyProfile(AccountSnapshot(signedIn: true)) }
        busy = true
        defer { busy = false }
        do {
            try await refresh(jwt)
            return true
        } catch is CancellationError {
            return false
        } catch {
            warning = userMessage(error)
            return false
        }
    }

    func refreshLinkedAccounts(_ jwt: String) async throws {
        let profile = try await ApiClient.shared.getProfile(token: jwt)
        try Task.checkCancellation()
        guard signedIn, Vault.token == jwt else { throw ApiError.stale }
        var next = self.profile
        next.links = AccountLinks(profile)
        applyProfile(next)
    }

    func refresh(_ jwt: String, restore: Bool = false, afterPayment: Bool = false) async throws {
        let previousToken = try Vault.sessionToken()
        guard previousToken == jwt || (previousToken == nil && !signedIn) else { throw ApiError.stale }
        func checkSession() throws {
            try Task.checkCancellation()
            guard try Vault.sessionToken() == previousToken else { throw ApiError.stale }
        }
        let root: [String: Any]
        let activeJWT: String
        do {
            root = try await ApiClient.shared.getProfile(token: jwt)
            activeJWT = jwt
        } catch ApiError.expired {
            try checkSession()
            // An unaccepted login must not revive another Firebase session.
            guard previousToken != nil else { throw ApiError.expired }
            let renewed = try await renewFirebaseSessionToken()
            try checkSession()
            guard let renewed else {
                try clearSessionState()
                throw ApiError.expired
            }
            do {
                root = try await ApiClient.shared.getProfile(token: renewed)
                activeJWT = renewed
            } catch ApiError.expired {
                try checkSession()
                try clearSessionState()
                throw ApiError.expired
            }
        }
        try checkSession()
        let subscription = root["subscription"] as? [String: Any]
        if previousToken == nil {
            try await loadLibrary()
            try checkSession()
            guard AccountResponse.canAdoptList(library.accountSubscription, source: subscription?["subscription_url"] as? String) else {
                throw ApiError.networkError(String(localized: "На iPhone осталась подписка предыдущего аккаунта. Выйдите из него в профиле и повторите вход."))
            }
        }
        if activeJWT != previousToken { try Vault.save("jwt", Data(activeJWT.utf8)) }
        applyProfile(AccountSnapshot(root))

        var partialError: Error?
        do { try await loadDevices(activeJWT) }
        catch is CancellationError { throw CancellationError() }
        catch { partialError = error }

        await restoreTask?.value
        try Task.checkCancellation()
        // Fetching account metadata must not reimport the same bundle on every launch.
        guard try Vault.sessionToken() == activeJWT else { throw ApiError.stale }
        if canImportProfiles,
           restore || library.removedLocally != true,
           let link = subscription?["subscription_url"] as? String, link.hasPrefix("https://") {
            let enabled = UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true
            let accountItem = library.accountSubscription
            let changed = accountItem?.source?.absoluteString != link
            let alreadyImported = library.subscriptions.contains { $0.isCustom && $0.source?.absoluteString == link }
            let due = accountItem.map { subscriptionRefreshDue($0) } ?? true
            if restore || (!alreadyImported && (due || (enabled && (changed || afterPayment)))) {
                if let id = accountItem?.id { subscriptions.lastAutoRefreshAttempt[id] = Date() }
                try await install(SubscriptionInput(link), official: true)
            }
        }
        if let partialError { throw partialError }
    }

    func loadDevices(_ jwt: String) async throws {
        let response = try await ApiClient.shared.getDevices(token: jwt)
        guard Vault.token == jwt else { throw ApiError.stale }
        try Task.checkCancellation()
        applyInventory(DeviceInventory(response))
    }

    private func clearSessionState() throws {
        try Vault.save("jwt", nil)
        clearGoogle()
        applyProfile(AccountSnapshot(signedIn: false))
        applyInventory(DeviceInventory())
    }

    var logoutRemovesVPNProfile: Bool {
        guard let accountID = library.accountSubscription?.id else { return false }
        return vpn.configuredSubscriptionID == accountID
    }

    func logout() async throws {
        if libraryPhase != .ready {
            try await loadLibrary()
            // The confirmation did not mention the recovered profile.
            if library.accountSubscription != nil { throw SubscriptionEditError.stale }
        }
        if library.accountSubscription != nil {
            guard vpnLoaded, restoreTask == nil, !vpnBusy, canRemoveStoredProfiles else {
                throw ApiError.networkError(String(localized: "Дождитесь завершения операции VPN."))
            }
            if logoutRemovesVPNProfile {
                try await purgeSystemVPNProfile(disconnectIfNeeded: true)
            }
            var next = library
            next.removeAccount()
            try commit(next)
        }
        try clearSessionState()
    }
}
