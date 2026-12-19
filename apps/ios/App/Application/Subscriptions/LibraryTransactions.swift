import Foundation
@preconcurrency import NetworkExtension

@MainActor final class LibraryRuntime {
    var acceptedDownloads = AcceptedDownloads()
    var libraryLoadTask: Task<Void, Error>?
    var libraryStore = LibraryStore {
        try Vault.profileFiles(create: false)
    }

    var lastAutoRefreshAttempt = [UUID: Date]()

    // Keep successful refresh dates outside the large encrypted document.
    // The preference keys contain random library IDs only.
    var refreshDates = UserDefaults.standard.dictionary(forKey: "subscriptionRefreshDates") as? [String: Date] ?? [:]
}

extension Client {
    // Opening the Keychain and authenticating the library must not block
    // SwiftUI's first frame. Foreground, login and import share a single load.
    func loadLibrary() async throws {
        guard libraryPhase != .ready else { return }
        if let libraryLoadTask = subscriptions.libraryLoadTask { return try await libraryLoadTask.value }
        let currentStore = subscriptions.libraryStore
        let task = Task<Void, Error> { @MainActor in
            defer { self.subscriptions.libraryLoadTask = nil }
            do {
                let (store, restored) = try await ProfileWork.shared.perform {
                    var store = currentStore
                    let state = try store.load(read: Vault.loadDocument, open: { try Vault.profileFiles(create: false) })
                    return (store, state)
                }
                self.subscriptions.libraryStore = store
                self.applyLibrary(restored, replaced: true)
                self.libraryPhase = .ready
                self.restoreIPCFromManager()
                if self.vpnLoaded { self.sync() }
                self.captureFootprint(.libraryReady)
            } catch {
                self.libraryPhase = .unavailable
                throw ApiError.networkError(String(localized: "Не удалось прочитать сохранённые профили"))
            }
        }
        subscriptions.libraryLoadTask = task
        if libraryPhase != .loading { libraryPhase = .loading }
        try await task.value
    }

    func retryLibrary() {
        guard libraryPhase == .unavailable else { return }
        run { try await self.loadLibrary() }
    }

    private func nextGeneration(_ value: LibraryState) throws -> LibraryState {
        guard libraryPhase == .ready else {
            throw ApiError.networkError(String(localized: "Не удалось прочитать сохранённые профили"))
        }
        var next = value
        next.generation = next.servers.isEmpty ? nil : UUID()
        return next
    }

    // Account removal, deletion and first-generation preferences must stay
    // synchronous with the session change. Unchanged pages are shared.
    func commit(_ value: LibraryState) throws {
        let next = try nextGeneration(value)
        let files = try Vault.profileFiles(create: true)
        let pending = try subscriptions.libraryStore.prepare(next, replacing: library, in: files)
        try publish(pending)
    }

    private enum StagedImport: Sendable {
        case unchanged
        case preferences(LibraryState)
        case content(LibraryStore.Pending)
    }

    func commitImport(_ content: SubscriptionContent, destination: ImportDestination, owner: String?) async throws {
        guard libraryPhase == .ready else { throw SubscriptionEditError.stale }
        let previous = library
        let revision = libraryRevision
        let store = subscriptions.libraryStore
        let change = try await ProfileWork.shared.perform { () throws -> StagedImport in
            switch try content.merge(into: previous, destination: destination) {
            case .unchanged: return .unchanged
            case .preferences(let next): return .preferences(next)
            case .replacement(let next):
                return .content(try store.prepare(next, replacing: previous, in: Vault.profileFiles(create: true)))
            }
        }
        do {
            try Task.checkCancellation()
            guard libraryPhase == .ready, canImportProfiles, libraryRevision == revision else {
                throw SubscriptionEditError.stale
            }
            if let owner, try Vault.sessionToken() != owner { throw ApiError.stale }
        } catch {
            if case .content(let pending) = change { pending.abandon() }
            throw error
        }
        switch change {
        case .unchanged: break
        case .preferences(let next): try savePresentation(next)
        case .content(let pending): try publish(pending)
        }
        subscriptions.acceptedDownloads.record(content, for: destination, published: library)
    }

    private func publish(_ pending: LibraryStore.Pending) throws {
        let next = pending.state
        try subscriptions.libraryStore.publish(pending, write: Vault.saveDocument)
        subscriptions.acceptedDownloads = AcceptedDownloads()
        requestIdleReading()
        if next.subscriptions.count < library.subscriptions.count {
            let ids = Set(next.subscriptions.map { $0.id.uuidString })
            subscriptions.refreshDates = subscriptions.refreshDates.filter { ids.contains($0.key) }
            subscriptions.lastAutoRefreshAttempt = subscriptions.lastAutoRefreshAttempt.filter { ids.contains($0.key.uuidString) }
            UserDefaults.standard.set(subscriptions.refreshDates, forKey: "subscriptionRefreshDates")
        }
        applyLibrary(next, replaced: true)
        if next.servers.isEmpty { try? Vault.saveDocument("compiled-geo", nil) }
    }

    func toggleFavorite(_ id: String) {
        guard let index = library.servers.firstIndex(where: { $0.id == id }) else { return }
        saveChoice(favoriteIndex: index)
    }

    func saveChoice(selected: String? = nil, favoriteIndex: Int? = nil) {
        var next = library
        if let selected { next.selected = selected }
        if let favoriteIndex { next.servers[favoriteIndex].favorite.toggle() }
        do {
            try savePresentation(next, favoriteIndex: favoriteIndex)
        } catch {
            warning = String(localized: "Не удалось сохранить профили на устройстве")
        }
    }

    private func savePresentation(_ next: LibraryState, favoriteIndex: Int? = nil) throws {
        guard let choices = LibraryChoices(next) else { return try commit(next) }
        try autoreleasepool {
            try Vault.saveDocument(subscriptions.libraryStore.choicesKey, JSONEncoder().encode(choices))
        }
        applyLibrary(next, replaced: false, favoriteIndex: favoriteIndex)
    }

    func renameSubscription(id: UUID, name: String, generation: UUID?) throws {
        guard canImportProfiles else { throw SubscriptionEditError.stale }
        var next = library
        try next.rename(id, to: name, generation: generation)
        if next.subscriptions != library.subscriptions { try savePresentation(next) }
    }

    func removeSubscription(id: UUID, generation: UUID?) async throws {
        var next = library
        try next.removeCustom(id, generation: generation)
        try await saveRemoval(next)
    }

    func removeManualLocations(_ ids: Set<String>, generation: UUID?) async throws {
        guard generation == library.generation, !ids.isEmpty,
              ids.isSubset(of: Set(library.manualServers.map(\.id))) else { throw SubscriptionEditError.stale }
        var next = library
        next.removeManual(ids)
        try await saveRemoval(next)
    }

    private func saveRemoval(_ next: LibraryState) async throws {
        guard canImportProfiles, canRemoveStoredProfiles else {
            throw ApiError.networkError(String(localized: "Сначала проверьте состояние VPN и отключитесь."))
        }
        // Keep the installed configuration when it belongs to a different list.
        let removesConfigured = vpn.configuredServerID.map { id in
            library.servers.contains { $0.id == id } && !next.servers.contains { $0.id == id }
        } ?? false
        let removesOwner = vpn.configuredSubscriptionID.map { id in
            !next.subscriptions.contains { $0.id == id }
        } ?? false
        var updated = next
        if vpnIssue == nil && (next.servers.isEmpty || removesConfigured || removesOwner) {
            try await purgeSystemVPNProfile(disconnectIfNeeded: false)
            guard next.generation == library.generation, canImportProfiles else { throw SubscriptionEditError.stale }
            // Favorites remain editable while iOS removes the system profile.
            // Avoid copying the server array unless a favorite really changed.
            let favorites = Set(library.servers.lazy.filter(\.favorite).map(\.id))
            for index in updated.servers.indices {
                let favorite = favorites.contains(updated.servers[index].id)
                if updated.servers[index].favorite != favorite { updated.servers[index].favorite = favorite }
            }
        }
        try commit(updated)
        if next.servers.isEmpty {
            traffic.reset()
            sync()
        }
    }
}
