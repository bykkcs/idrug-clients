import AuthenticationServices
@preconcurrency import NetworkExtension
import SwiftUI

/// The app owns one client. Only data consumed by views is published.
/// Network resources, file transactions and diagnostics live in separate owners.
@MainActor final class Client: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    let vpn = TunnelRuntime()
    let measurements = DiagnosticState()
    let subscriptions = LibraryRuntime()
    let traffic = SessionTraffic()
    private(set) lazy var log = ClientLog()

    @Published var warning: String?
    @Published var busy = false
    @Published var loginActive = false
    @Published var safariURL: URL?
    var loginFlow: Loopback?
    var auth: ASWebAuthenticationSession?
    @Published private(set) var profile = AccountSnapshot(signedIn: Vault.token != nil)
    @Published private(set) var inventory = DeviceInventory()

    var signedIn: Bool { profile.signedIn }

    func applyProfile(_ next: AccountSnapshot) {
        if profile != next { profile = next }
    }

    func applyInventory(_ next: DeviceInventory) {
        if inventory != next { inventory = next }
    }

    enum LibraryPhase { case loading, ready, unavailable }
    @Published var libraryPhase = LibraryPhase.loading
    @Published private(set) var library = LibraryState()
    @Published var refreshingID: UUID?
    private var locationIndex = LocationCatalogCache()
    private var selection: Int?
    private(set) var libraryRevision: UInt64 = 0
    private(set) var librarySummary = LibrarySummary()

    var current: Server? {
        guard let selection, library.servers.indices.contains(selection),
              library.servers[selection].id == library.selected else { return nil }
        return library.servers[selection]
    }

    func locationCatalogue(favoritesOnly: Bool) -> LocationCatalogue {
        locationIndex.snapshot(library.servers, favoritesOnly: favoritesOnly)
    }

    func releasePresentationCache() {
        locationIndex = LocationCatalogCache()
        subscriptions.libraryStore.dropReadWindow()
    }

    func applyLibrary(_ next: LibraryState, replaced: Bool, favoriteIndex: Int? = nil) {
        if replaced {
            releasePresentationCache()
            librarySummary = LibrarySummary(next)
        } else if let favoriteIndex {
            locationIndex.updateFavorite(at: favoriteIndex, in: next.servers)
        }
        if replaced || next.selected != library.selected {
            selection = next.servers.firstIndex { $0.id == next.selected }
        }
        libraryRevision &+= 1
        library = next
    }

    @Published var geoBusy = false
    @Published var geoDate = UserDefaults.standard.object(forKey: "geo.v2.checked") as? Date
    @Published var geoFailure: String?
    var lastGeoAttempt = Date.distantPast

    @Published var vpnError: String?
    @Published var vpnBusy = false
    @Published var restoreTask: Task<Void, Never>?
    @Published var vpnLoaded = false
    @Published var vpnIssue: String?
    @Published private(set) var connection = Connection()
    struct Connection: Equatable {
        var status = NEVPNStatus.invalid
        var serverID: String?
        var started: Date?
    }
    var status: NEVPNStatus { connection.status }
    var activeServerID: String? { connection.serverID }
    var started: Date? { connection.started }
    var manager: NETunnelProviderManager? {
        get { vpn.manager }
        set { vpn.manager = newValue }
    }

    func present(_ next: Connection) {
        guard connection != next else { return }
        if next.started != started || next.status.phase.inactive { traffic.reset() }
        connection = next
    }

    override init() {
        super.init()
        captureFootprint(.startup)
        NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: .NEVPNStatusDidChange, object: nil)
    }

    @objc private nonisolated func changed(_ notification: Notification) {
        Task { @MainActor in self.sync() }
    }

    func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy, !loginActive else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await action() }
            catch is CancellationError { return }
            catch { warning = userMessage(error) }
        }
    }
}
