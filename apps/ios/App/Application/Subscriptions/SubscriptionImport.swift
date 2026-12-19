import Foundation
@preconcurrency import NetworkExtension

extension Client {
    func restoreSubscription() async throws {
        guard let jwt = Vault.token, inactive, library.accountSubscription == nil else { throw ApiError.invalidInput }
        try await refresh(jwt, restore: true)
        if library.accountSubscription == nil {
            throw ApiError.networkError(String(localized: "В аккаунте нет доступной ссылки подписки."))
        }
    }

    func install(_ input: SubscriptionInput, official: Bool = false, partnerHWID: Bool = false,
                 replacing id: UUID? = nil, generation: UUID? = nil) async throws {
        try Task.checkCancellation()
        let owner = try official ? Vault.sessionToken() : nil
        if official && (!signedIn || owner == nil) { throw ApiError.expired }
        await restoreTask?.value
        try Task.checkCancellation()
        try await loadLibrary()
        try Task.checkCancellation()
        guard canImportProfiles else { throw ApiError.networkError(String(localized: "Для обновления подписки отключите VPN.")) }
        if let owner {
            guard signedIn, try Vault.sessionToken() == owner else { throw ApiError.stale }
        }
        let destination = try ImportDestination(library: library, url: input.url, official: official,
                                                partnerHWID: partnerHWID, replacing: id, expected: generation)
        refreshingID = destination.item?.id
        defer { refreshingID = nil }
        defer { requestIdleReading() }
        measurements.memoryPoints[.importParsed] = nil
        measurements.memoryPoints[.importSaved] = nil
        captureFootprint(.importStart)
        let content = try await fetchContent(input, destination: destination, partnerHWID: partnerHWID)
        captureFootprint(.importParsed)
        guard !content.profiles.isExpiryNotice else {
            throw ApiError.networkError(String(localized: "Подписка закончилась. Продлите её в профиле и обновите подписку. Сохранённые локации не изменены."))
        }
        await restoreTask?.value
        try Task.checkCancellation()
        guard canImportProfiles else { throw SubscriptionEditError.stale }
        if let owner, try Vault.sessionToken() != owner { throw ApiError.stale }
        try await commitImport(content, destination: destination, owner: owner)
        if let id = destination.item?.id { saveRefreshDate(for: id) }
        captureFootprint(.importSaved)
        record("Импорт · сохранено=\(content.profiles.count) · пропущено=\(content.rejected)")
        if content.rejected > 0 {
            warning = String(localized: "Пропущено неподдерживаемых профилей · \(content.rejected.formatted())")
        }
    }

    // Drop the HTTP body and temporary rule dictionaries before staging pages.
    private func fetchContent(_ input: SubscriptionInput, destination: ImportDestination,
                              partnerHWID: Bool) async throws -> SubscriptionContent {
        let data: Data
        let usage: Usage?
        let notice: String?
        let title: String?
        if let url = input.url {
            (data, usage, notice, title) = try await ApiClient.shared.fetchSubscriptionBytes(url: url, partnerHWID: partnerHWID)
        } else {
            (data, usage, notice, title) = (Data(input.text.utf8), nil, nil, nil)
        }
        let accepted = subscriptions.acceptedDownloads
        let snapshot = library
        return try await ProfileWork.shared.perform {
            try accepted.decode(data, for: destination, in: snapshot, usage: usage, notice: notice, title: title)
        }
    }
}
